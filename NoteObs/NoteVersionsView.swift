import SwiftUI

struct VersionNotice: View {
    @ObservedObject var viewModel: NotesViewModel

    var body: some View {
        if viewModel.versionSession != nil,
           let index = viewModel.conflicts[viewModel.selectedIndex] != nil
                ? viewModel.selectedIndex : viewModel.conflicts.keys.min() {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(viewModel.conflicts[index]?.missing == true
                     ? "Файл заметки \(index + 1) отсутствует"
                     : "Заметка \(index + 1) изменена вне NoteObs")
                Spacer()
                Button("Сравнить") {
                    viewModel.select(index: index)
                    NotificationCenter.default.post(name: .openNoteVersions, object: nil)
                }
            }
            .font(.callout)
            .padding(.horizontal, 12)
        }
    }
}

struct NoteVersionsView: View {
    @ObservedObject var model: NotesViewModel
    let index: Int
    let session: UUID
    let close: () -> Void
    @State private var versions: [NoteVersion] = []
    @State private var selectedID = ""
    @State private var loading = true
    @State private var busy = false
    @State private var message: String?

    private var selected: NoteVersion? { versions.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if session != model.versionSession {
                Text("Папка закрыта. Откройте историю заново.")
            } else if let conflict = model.conflicts[index] {
                Label("Две версии заметки", systemImage: "exclamationmark.triangle")
                    .font(.title2.bold())
                Text("Запись этой заметки приостановлена. Можно скопировать нужный текст и продолжить правки в NoteObs. Вторая версия останется в истории после выбора.")
                    .foregroundStyle(.secondary)
                comparison(title: conflict.missing ? "Файл отсутствует" : "Файл в папке", text: conflict.disk)
                HStack {
                    Button("Решить позже", action: close).keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(conflict.missing ? "Принять удаление" : "Оставить файл") {
                        busy = true
                        Task {
                            if await model.keepFile(conflict, index: index) {
                                close()
                            } else {
                                message = model.historyFailures.contains(index) ? "Не удалось сохранить черновик в истории."
                                    : "Не удалось подтвердить версию. Проверьте текст и повторите выбор."
                            }
                            busy = false
                        }
                    }
                    .controlIdentifier("conflict.keepFile")
                    Button("Оставить мою версию") {
                        if model.keepLocal(conflict, index: index) { close() }
                    }
                    .controlIdentifier("conflict.keepLocal")
                }
                .disabled(busy)
            } else {
                Text("История версий").font(.title2.bold())
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let selected {
                    Picker("Версия", selection: $selectedID) {
                        ForEach(versions) { version in
                            Text(title(version)).tag(version.id)
                        }
                    }
                    comparison(title: "Сохранённая версия", text: selected.text)
                } else if message == nil {
                    Text("Здесь появятся предыдущие версии после изменения заметки.")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                HStack {
                    Button("Закрыть", action: close).keyboardShortcut(.cancelAction)
                    Spacer()
                    if let selected {
                        if !model.canRestore(index: index, session: session) {
                            Text("Ожидание сохранения…").foregroundStyle(.secondary)
                        }
                        Button("Восстановить") {
                            if model.restore(selected, index: index, session: session) { close() }
                        }
                        .controlIdentifier("history.restore")
                        .disabled(!model.canRestore(index: index, session: session)
                                  || selected.text.utf8.elementsEqual(model.slots[index].text.utf8))
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.red) }
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 800, minHeight: 340, idealHeight: 490, alignment: .topLeading)
        .onChange(of: model.versionSession) { _ in close() }
        .task(id: model.historyRevision[index]) {
            guard model.conflicts[index] == nil else { return }
            do {
                let items = try await model.versions(index: index, session: session)
                guard !Task.isCancelled else { return }
                versions = items
                if selected == nil { selectedID = items.first?.id ?? "" }
                message = nil
            } catch {
                guard !Task.isCancelled else { return }
                message = "Не удалось прочитать историю версий."
            }
            loading = false
        }
    }

    private func title(_ version: NoteVersion) -> String {
        let preview = version.text.isEmpty ? "Пустая заметка"
            : String(version.text.prefix(40)).replacingOccurrences(of: "\n", with: " ")
        return version.date.formatted(date: .numeric, time: .standard) + "  ·  " + preview
    }

    private func comparison(title: String, text: String) -> some View {
        HStack(spacing: 12) {
            column("Сейчас в NoteObs", model.slots[index].text)
            column(title, text)
        }
    }

    private func column(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            VersionText(text: text)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Keep long notes selectable, with independent scroll positions and no Markdown rendering.
struct VersionText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.font = .systemFont(ofSize: 14)
            view.textContainerInset = NSSize(width: 6, height: 10)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView,
              !view.string.utf8.elementsEqual(text.utf8) else { return }
        view.string = text
        view.scrollToBeginningOfDocument(nil)
    }
}
