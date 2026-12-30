import Foundation

/// A coordinator belongs to one open folder. Closing it invalidates every pending generation,
/// including writes already in the provider's queue that cancellation cannot stop.
@MainActor
final class SaveCoordinator {
    let store: NotesFileStore
    let history: NoteHistory
    private let stallTimeout: UInt64
    private let debounce: UInt64 = 400_000_000
    private let retryDelays: [UInt64] = [1, 2, 5, 10, 15].map { $0 * 1_000_000_000 }
    var onArchiveFailure: ((Int) -> Void)?
    var onConflict: ((Int, NoteConflict) -> Void)?
    var onConfirmed: ((Int, String) -> Void)?
    var onFailureState: ((Set<Int>) -> Void)?
    var onFolderError: ((Int, NotesFileStoreError) -> Void)?

    private struct Pending {
        let baseline: WriteBaseline
        let text: String
        let generation: Int
        let attempt: Int
        let task: Task<Void, Never>
        var watchdog: Task<Void, Never>?

        func cancel() {
            task.cancel()
            watchdog?.cancel()
        }
    }

    private var generation = 0
    private var pending: [Int: Pending] = [:]
    private var failing: Set<Int> = [] {
        didSet {
            if oldValue != failing { onFailureState?(failing) }
        }
    }

    init(store: NotesFileStore, history: NoteHistory, stallTimeout: UInt64) {
        self.store = store
        self.history = history
        self.stallTimeout = stallTimeout
    }

    func isPending(_ index: Int) -> Bool { pending[index] != nil }

    func enqueue(_ text: String, index: Int, expected: String, immediately: Bool) {
        let baseline = pending[index]?.baseline ?? WriteBaseline(text: expected, history: history)
        let attempt = pending[index]?.attempt ?? 0
        let delay = attempt > 0 ? backoff(attempt) : (immediately ? 0 : debounce)
        schedule(text, index: index, baseline: baseline, delay: delay, attempt: attempt)
    }

    private func backoff(_ attempt: Int) -> UInt64 {
        retryDelays[min(attempt - 1, retryDelays.count - 1)]
    }

    private func schedule(_ text: String, index: Int, baseline: WriteBaseline, delay: UInt64, attempt: Int) {
        pending[index]?.cancel()
        generation += 1
        let id = generation
        let task = Task { [weak self, store] in
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                try Task.checkCancellation()
                guard self?.pending[index]?.generation == id else { return }
                self?.startWatchdog(index: index, id: id)
                try await store.save(text: text, index: index, baseline: baseline)
                guard let self, self.pending[index]?.generation == id else { return }
                self.pending.removeValue(forKey: index)?.watchdog?.cancel()
                self.failing.remove(index)
                self.onConfirmed?(index, text)
            } catch let conflict as NoteConflict {
                guard let self, self.pending[index]?.generation == id else { return }
                self.pending.removeValue(forKey: index)?.watchdog?.cancel()
                self.failing.remove(index)
                self.onConflict?(index, conflict)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pending[index]?.generation == id else { return }
                self.pending[index]?.watchdog?.cancel()
                let failure = error as? NotesFileStoreError ?? .writeFailed
                if failure.isFatal || failure == .slotUnreadable {
                    self.onFolderError?(index, failure)
                    return
                }
                if error is NoteHistory.ArchiveError { self.onArchiveFailure?(index) }
                self.failing.insert(index)
                self.schedule(text, index: index, baseline: baseline, delay: self.backoff(attempt + 1), attempt: attempt + 1)
            }
        }
        pending[index] = Pending(baseline: baseline, text: text, generation: id, attempt: attempt, task: task)
    }

    /// Only actual writes need a timer. Most keystrokes cancel their debounce before this point.
    private func startWatchdog(index: Int, id: Int) {
        pending[index]?.watchdog = Task { [weak self, stallTimeout] in
            guard (try? await Task.sleep(nanoseconds: stallTimeout)) != nil,
                  let self, self.pending[index]?.generation == id else { return }
            self.failing.insert(index)
        }
    }

    func flushDebounces() {
        for (index, save) in pending where save.attempt == 0 && save.watchdog == nil {
            schedule(save.text, index: index, baseline: save.baseline, delay: 0, attempt: 0)
        }
    }

    func waitForCurrentWrites() async {
        for task in pending.values.map(\.task) { await task.value }
    }

    func cancelAll() {
        for save in pending.values { save.cancel() }
        pending.removeAll()
        failing.removeAll()
    }

    func flushBeforeExit(timeout: TimeInterval) {
        let baselines = pending.mapValues(\.baseline)
        let texts = pending.mapValues(\.text)
        cancelAll()
        guard !texts.isEmpty else { return }
        let written = store.saveBeforeExit(texts, baselines: baselines, timeout: timeout)
        failing = Set(texts.keys).subtracting(written)
        for index in written {
            if let text = texts[index] { onConfirmed?(index, text) }
        }
    }
}
