import SwiftUI

struct ArchiveReviewView: View {
    @ObservedObject var model: NotesViewModel
    let archive: NoteArchive
    let session: UUID
    let close: () -> Void

    @State private var focused = 0
    @State private var alternatives = Set<Int>()
    @State private var choices: [Int: NotesViewModel.Replacement] = [:]

    private func incoming(_ entry: NoteArchive.Entry) -> String {
        if alternatives.contains(entry.id), let conflict = entry.conflict { return conflict }
        return entry.text
    }

    private func replacement(_ entry: NoteArchive.Entry) -> NotesViewModel.Replacement? {
        let original = model.slots[entry.id].text
        let text = incoming(entry)
        guard model.canRestore(index: entry.id, session: session),
              !original.utf8.elementsEqual(text.utf8) else { return nil }
        return .init(original: original, text: text)
    }

    private func status(_ entry: NoteArchive.Entry) -> String {
        if let choice = choices[entry.id], !model.canRestore([entry.id: choice], session: session) {
            return "Проверьте заново"
        }
        if !model.canRestore(index: entry.id, session: session) {
            return model.saveState(for: entry.id).rawValue
        }
        if replacement(entry) == nil { return "Совпадает" }
        return incoming(entry).isEmpty ? "Очистит заметку" : "Есть отличия"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Восстановление из ZIP").font(.title2.bold())
            Text("Отметьте заметки для замены. Предыдущий текст останется в истории версий.")
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 6) {
                    ForEach(archive.entries) { entry in row(entry) }
                }
                .frame(width: 198)
                Divider()
                comparison(archive.entries[focused])
            }
            Divider()
            footer
        }
        .padding(18)
        .frame(minWidth: 790, idealWidth: 930, minHeight: 510, idealHeight: 570)
        .onChange(of: model.versionSession) { _ in close() }
    }

    private func row(_ entry: NoteArchive.Entry) -> some View {
        let index = entry.id
        let replacement = replacement(entry)
        let selected = choices[index] != nil
        return HStack(spacing: 8) {
            Toggle("Заметка \(index + 1)", isOn: Binding(
                get: { selected },
                set: { checked in
                    focused = index
                    choices[index] = checked ? replacement : nil
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .controlIdentifier("archive.select.\(index + 1)")
            .disabled(!selected && replacement == nil)
            Button {
                focused = index
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(Color(model.slots[index].color)).frame(width: 9, height: 9)
                        Text("Заметка \(index + 1)").font(.headline)
                        if entry.conflict != nil {
                            Image(systemName: "doc.on.doc").help("В архиве две версии")
                        }
                    }
                    Text(status(entry)).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(7)
        .background(focused == index ? Color.accentColor.opacity(0.13) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7))
    }

    private func comparison(_ entry: NoteArchive.Entry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Заметка \(entry.id + 1)").font(.headline)
                Spacer()
                if entry.conflict != nil {
                    Picker("Версия из ZIP", selection: Binding(
                        get: { alternatives.contains(entry.id) },
                        set: { useAlternative in
                            choices[entry.id] = nil
                            if useAlternative { alternatives.insert(entry.id) }
                            else { alternatives.remove(entry.id) }
                        }
                    )) {
                        Text("Из редактора").tag(false)
                        Text("Из папки").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 246)
                    .help("Выберите версию и заново отметьте заметку для восстановления")
                }
            }
            HStack(spacing: 10) {
                column("Сейчас в NoteObs", model.slots[entry.id].text)
                column("В архиве", incoming(entry))
            }
        }
    }

    private func column(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).foregroundStyle(.secondary)
            VersionText(text: text)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                .overlay { if text.isEmpty { Text("Пустая заметка").foregroundStyle(.secondary) } }
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        let ready = model.canRestore(choices, session: session)
        let emptyCount = choices.values.filter { $0.text.isEmpty }.count
        return HStack {
            if choices.isEmpty {
                Button("Выбрать непустые") {
                    for entry in archive.entries {
                        if let choice = replacement(entry), !choice.text.isEmpty { choices[entry.id] = choice }
                    }
                }
            } else {
                Button("Снять выбор") { choices.removeAll() }
                if !ready {
                    Text("Текст изменился. Проверьте выбор заново.").foregroundStyle(.orange)
                } else if emptyCount > 0 {
                    Text("Будет очищено заметок — \(emptyCount)").foregroundStyle(.orange)
                }
            }
            Spacer()
            Button("Отмена", action: close).keyboardShortcut(.cancelAction)
            Button("Восстановить (\(choices.count))") {
                if model.restore(choices, session: session) { close() }
            }
            .buttonStyle(.borderedProminent)
            .controlIdentifier("archive.restore")
            .disabled(!ready)
        }
    }
}
