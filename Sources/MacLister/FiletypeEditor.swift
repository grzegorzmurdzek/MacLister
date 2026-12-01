import SwiftUI
import AppKit

/// Small helpers of the filetype editor (kept apart from the views so that the self-test can reach them).
enum FiletypeEditing {
    /// "md, txt  .PNG *.jpg" → ["md", "txt", "png", "jpg"]; "*" stays.
    static func parseExtensions(_ text: String) -> [String] {
        text.split(whereSeparator: { ",; \n".contains($0) })
            .map { piece -> String in
                var name = piece.trimmingCharacters(in: .whitespaces).lowercased()
                if name.hasPrefix("*.") { name.removeFirst(2) }
                while name.hasPrefix(".") { name.removeFirst() }
                return name
            }
            .filter { !$0.isEmpty }
    }

    /// What the list shows for a rule.
    static func title(of rule: FiletypeRule) -> String {
        if let name = rule.name, !name.isEmpty { return name }
        let list = rule.extensions.prefix(4).joined(separator: ", ")
        if list.isEmpty { return tr("New Filetype") }
        return rule.extensions.count > 4 ? list + "…" : list
    }

    /// The copy made by Duplicate: the same, with " copy" added to the name (or to the extensions when it has none).
    static func duplicate(of rule: FiletypeRule) -> FiletypeRule {
        var copy = rule
        copy.name = tr("%@ copy", title(of: rule))
        return copy
    }

    /// A line the editor shows about how a filetype relates to the others (priority).
    struct Note: Equatable {
        var text: String
        var warning: Bool
    }

    /// What the order of the list means for the filetype at `index`: another filetype that fits the same extensions and
    /// has a double-click wins or loses against it; menu entries of both are shown.
    static func notes(for index: Int, in rules: [FiletypeRule]) -> [Note] {
        guard rules.indices.contains(index) else { return [] }
        let me = rules[index]
        let mine = Set(me.extensions.map { $0.lowercased() })
        func hasMenu(_ rule: FiletypeRule) -> Bool { rule.menu?.contains { $0.action != .separator } == true }
        var notes: [Note] = []
        for (position, other) in rules.enumerated() where position != index {
            let theirs = Set(other.extensions.map { $0.lowercased() })
            let shared = mine.intersection(theirs)
            let list = shared.sorted().map { $0 == "*" ? tr("every file") : $0 }.joined(separator: ", ")
            let name = title(of: other)
            let above = position < index
            if me.action != nil, other.action != nil {
                if above, theirs.contains("*") {
                    notes.append(Note(text: tr("“%@” above fits every file and has a double-click: this filetype's double-click is never used.", name), warning: true))
                } else if above, !shared.isEmpty {
                    notes.append(Note(text: tr("“%@” above also fits %@ and has a double-click: it wins, so this filetype's double-click is not used for them.", name, list), warning: true))
                } else if !above, !shared.isEmpty {
                    notes.append(Note(text: tr("This filetype's double-click wins over “%@” below for %@.", name, list), warning: false))
                }
            }
            if !shared.isEmpty, hasMenu(me), hasMenu(other) {
                notes.append(Note(text: tr("Context-menu entries of “%@” are shown as well for %@.", name, list), warning: false))
            }
            if above, !shared.isEmpty, me.dragAndDrop != nil, other.dragAndDrop != nil {
                notes.append(Note(text: tr("“%@” above also fits %@ and overrides Drag & Drop: it wins for those files.", name, list), warning: true))
            }
        }
        return notes
    }

    /// The codes of a shell command with a short explanation (see FiletypeCommand).
    static let codes: [(code: String, help: String)] = [
        ("{f}", tr("the full path of the file (one command for each file)")),
        ("{F}", tr("the full paths of all selected files")),
        ("{o}", tr("the name of the file (one command for each file)")),
        ("{O}", tr("the names of all selected files")),
        ("{f-}", tr("the full path without the extension")),
        ("{d}", tr("the folder of the destination lister")),
        ("{s}", tr("the folder of this lister")),
        ("{df}", tr("the full path of a file selected in the destination lister")),
        ("{dF}", tr("the full paths of the files selected in the destination lister")),
    ]

    /// An application as it is stored: the bundle identifier when it has one, else the path.
    static func applicationSpec(for url: URL) -> String {
        Bundle(url: url)?.bundleIdentifier ?? url.path
    }
}

/// The Filetypes tab of the Settings window: edits filetypes.json (what a double-click does, what ⌥ + double-click
/// does, and the context-menu entries of every type). Every change is saved at once, as in the other tabs.
struct FiletypeEditorView: View {
    @State private var rules: [FiletypeRule]
    @State private var selection: Int?
    @State private var confirmReset = false

    init(initial: [FiletypeRule]? = nil, selection: Int? = 0) {
        _rules = State(initialValue: initial ?? FiletypeStore.shared.currentRules())
        _selection = State(initialValue: selection)
    }

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                list.frame(minWidth: 170, idealWidth: 190, maxWidth: 240)
                detail.frame(minWidth: 380)
            }
            Divider()
            HStack {
                Button("Reset to Defaults…") { confirmReset = true }
                Button("Open filetypes.json") { FiletypeStore.openInEditor() }
                Spacer()
                Text("Changes are saved at once.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
        }
        .frame(minWidth: 560, idealWidth: 700, maxWidth: .infinity, minHeight: 460, idealHeight: 500, maxHeight: .infinity)
        .onChange(of: rules) { FiletypeStore.shared.save($0) }
        .onAppear {
            // the file may have been edited by hand since this tab was made
            let current = FiletypeStore.shared.currentRules()
            if current != rules { rules = current; selection = rules.isEmpty ? nil : min(selection ?? 0, rules.count - 1) }
        }
        .confirmationDialog("Reset the filetypes to the defaults?", isPresented: $confirmReset) {
            Button("Reset Filetypes", role: .destructive) {
                rules = FiletypeStore.defaults
                selection = rules.isEmpty ? nil : 0
            }
        } message: {
            Text("Your own filetypes are replaced by the standard ones.")
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(Array(rules.enumerated()), id: \.offset) { index, rule in
                    HStack(spacing: 8) {
                        Image(systemName: rule.menu?.isEmpty == false ? "contextualmenu.and.cursorarrow" : "doc")
                            .frame(width: 18).foregroundStyle(.secondary)
                        Text(FiletypeEditing.title(of: rule)).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .tag(index)
                    .contextMenu {
                        Button("Duplicate") { duplicate(index) }
                        Button("Remove") { remove(index) }
                    }
                }
                .onMove { source, destination in moveRules(from: source, to: destination) }      // drag a row to change the priority
            }
            Divider()
            HStack(spacing: 4) {
                Button { insert() } label: { Image(systemName: "plus") }.help("Add a filetype")
                Button { duplicate(selection) } label: { Image(systemName: "plus.square.on.square") }
                    .disabled(selection == nil).help("Duplicate the filetype")
                Button { remove() } label: { Image(systemName: "trash") }.disabled(selection == nil).help("Remove")
                Spacer()
                Button { move(-1) } label: { Image(systemName: "arrow.up") }.disabled(!canMove(-1)).help("Move up (higher priority)")
                Button { move(1) } label: { Image(systemName: "arrow.down") }.disabled(!canMove(1)).help("Move down (lower priority)")
            }
            .buttonStyle(.borderless)
            .padding(6)
            Text("Order matters: a filetype higher in the list is tried first.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom], 8)
        }
    }

    /// Drag and drop in the list; the selection stays on the filetype it was on.
    private func moveRules(from source: IndexSet, to destination: Int) {
        var order = Array(rules.indices)
        order.move(fromOffsets: source, toOffset: destination)
        rules = order.map { rules[$0] }
        if let selected = selection, let newIndex = order.firstIndex(of: selected) { selection = newIndex }
    }

    private func insert() {
        let index = (selection ?? (rules.count - 1)) + 1
        rules.insert(FiletypeRule(extensions: []), at: min(index, rules.count))
        selection = min(index, rules.count - 1)
    }

    /// A copy right below the original, with the same extensions (the notes under them say which one wins).
    private func duplicate(_ index: Int?) {
        guard let index, rules.indices.contains(index) else { return }
        rules.insert(FiletypeEditing.duplicate(of: rules[index]), at: index + 1)
        selection = index + 1
    }

    private func remove() { remove(selection) }

    private func remove(_ index: Int?) {
        guard let index, rules.indices.contains(index) else { return }
        rules.remove(at: index)
        selection = rules.isEmpty ? nil : min(index, rules.count - 1)
    }

    private func canMove(_ delta: Int) -> Bool {
        guard let index = selection else { return false }
        return rules.indices.contains(index + delta)
    }

    private func move(_ delta: Int) {
        guard let index = selection, canMove(delta) else { return }
        rules.swapAt(index, index + delta)
        selection = index + delta
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let index = selection, rules.indices.contains(index) {
            form(for: index).id(index)
        } else {
            Text("Choose a filetype").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func form(for index: Int) -> some View {
        // SwiftUI may still call these once after the row is gone (Remove, Reset): never index blindly.
        let rule = Binding(get: { rules.indices.contains(index) ? rules[index] : FiletypeRule(extensions: []) },
                           set: { if rules.indices.contains(index) { rules[index] = $0 } })
        let doubleClick = Binding<FiletypeStep?>(
            get: { rule.wrappedValue.action == nil ? nil : rule.wrappedValue.doubleClick },
            set: { step in
                var edited = rule.wrappedValue
                edited.action = step?.action
                edited.app = step?.app
                edited.command = step?.command
                edited.lister = step?.lister
                rule.wrappedValue = edited
            })
        let optionDoubleClick = Binding<FiletypeStep?>(get: { rule.wrappedValue.optionDoubleClick },
                                                       set: { rule.wrappedValue.optionDoubleClick = $0 })
        let dragAndDrop = Binding<FiletypeStep?>(get: { rule.wrappedValue.dragAndDrop },
                                                 set: { rule.wrappedValue.dragAndDrop = $0 })
        let shiftDragAndDrop = Binding<FiletypeStep?>(get: { rule.wrappedValue.shiftDragAndDrop },
                                                      set: { rule.wrappedValue.shiftDragAndDrop = $0 })
        return Form {
            Section("Which files") {
                TextField("Name", text: Binding(get: { rule.wrappedValue.name ?? "" }, set: { rule.wrappedValue.name = $0.isEmpty ? nil : $0 }))
                ExtensionsField(extensions: Binding(get: { rule.wrappedValue.extensions }, set: { rule.wrappedValue.extensions = $0 }))
                Text("Extensions without the dot, separated by commas or spaces: md, txt, tar.gz. A * stands for every file, @folder for every folder and @disk for every disk (these two only add entries to the context menu).")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(FiletypeEditing.notes(for: index, in: rules).enumerated()), id: \.offset) { _, note in
                    Label {
                        Text(note.text)
                    } icon: {
                        Image(systemName: note.warning ? "exclamationmark.triangle.fill" : "info.circle")
                            .foregroundStyle(note.warning ? Color.orange : Color.secondary)
                    }
                    .font(.caption)
                }
            }
            Section("Opening") {
                FiletypeStepEditor(title: "Double-click", step: doubleClick, noneLabel: "None (another filetype or the system decides)")
                FiletypeStepEditor(title: "⌥ + double-click", step: optionDoubleClick, noneLabel: "Same as double-click")
                SystemDefaultRow(extensions: rule.wrappedValue.extensions)
                Text("Filetypes higher in the list come first: the first one that fits the file and has a double-click decides. The context-menu entries of all that fit are shown, from top to bottom.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Drag and drop") {
                FiletypeStepEditor(title: "Drag & drop", step: dragAndDrop, noneLabel: "Use default (Finder / Settings)", forDrop: true)
                FiletypeStepEditor(title: "⇧ + drag & drop", step: shiftDragAndDrop, noneLabel: "Same as drag & drop", forDrop: true)
                MenuStepsEditor(steps: Binding(get: { rule.wrappedValue.dragAndDropMenu ?? [] },
                                               set: { rule.wrappedValue.dragAndDropMenu = $0.isEmpty ? nil : $0 }),
                                forDrop: true)
            }
            Section("Context menu") {
                MenuStepsEditor(steps: Binding(get: { rule.wrappedValue.menu ?? [] },
                                               set: { rule.wrappedValue.menu = $0.isEmpty ? nil : $0 }))
            }
        }
        .formStyle(.grouped)
    }
}

/// The extensions of a rule as one line of text. The text is kept here while it is typed, so that a comma or a space
/// at the end does not vanish before the next word.
private struct ExtensionsField: View {
    @Binding var extensions: [String]
    @State private var text: String

    init(extensions: Binding<[String]>) {
        _extensions = extensions
        _text = State(initialValue: extensions.wrappedValue.joined(separator: ", "))
    }

    var body: some View {
        TextField("Extensions", text: $text, prompt: Text("md, txt, tar.gz"))
            .onChange(of: text) { extensions = FiletypeEditing.parseExtensions($0) }
    }
}

/// One thing a filetype does: pick the action, then what it needs (an application, a command, a lister action).
struct FiletypeStepEditor: View {
    var title: LocalizedStringKey
    @Binding var step: FiletypeStep?
    /// The text for "no step"; nil when a step is required.
    var noneLabel: LocalizedStringKey?
    var allowSeparator = false
    var forDrop = false
    var allowAsk = true

    private static let openKinds: [FiletypeStep.Action] = [.open, .extract, .quicklook, .app, .shell, .lister]
    private static let dropKinds: [FiletypeStep.Action] = [.copy, .move, .makeAlias, .makeSymlink, .extract, .ask, .app, .shell, .lister]

    private var kinds: [FiletypeStep.Action] {
        let base = forDrop ? Self.dropKinds : Self.openKinds
        return allowAsk ? base : base.filter { $0 != .ask }
    }

    private static func label(_ action: FiletypeStep.Action) -> LocalizedStringKey {
        switch action {
        case .open: return "Open (system default)"
        case .extract: return "Extract"
        case .quicklook: return "Quick Look"
        case .app: return "Open with application"
        case .shell: return "Run shell command"
        case .lister: return "Lister action"
        case .copy: return "Copy"
        case .move: return "Move"
        case .makeAlias: return "Make Alias"
        case .makeSymlink: return "Make Symbolic Link"
        case .ask: return "Show action menu"
        case .separator: return "Separator"
        }
    }

    /// Choosing another action keeps the title but drops what only the old one needed.
    private var action: Binding<FiletypeStep.Action?> {
        Binding(get: { step?.action },
                set: { new in
                    guard let new else { step = nil; return }
                    var edited = step ?? FiletypeStep(action: new)
                    edited.action = new
                    if new != .app { edited.app = nil }
                    if new != .shell { edited.command = nil }
                    if new != .lister { edited.lister = nil }
                    step = edited
                })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(title, selection: action) {
                if let noneLabel { Text(noneLabel).tag(Optional<FiletypeStep.Action>.none) }
                ForEach(kinds, id: \.self) { Text(Self.label($0)).tag(Optional($0)) }
                if allowSeparator { Text(Self.label(.separator)).tag(Optional(FiletypeStep.Action.separator)) }
            }
            if let current = step {
                switch current.action {
                case .app: applicationRow
                case .shell: commandRow
                case .lister: listerRow
                default: EmptyView()
                }
            }
        }
    }

    private var applicationRow: some View {
        HStack {
            TextField("Application (bundle identifier or path)", text: Binding(get: { step?.app ?? "" },
                                                                               set: { step?.app = $0.isEmpty ? nil : $0 }))
            Button("Choose…") { chooseApplication() }
        }
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = tr("Choose an Application")
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        step?.app = FiletypeEditing.applicationSpec(for: url)
    }

    private var commandRow: some View {
        HStack {
            TextField("Shell command", text: Binding(get: { step?.command ?? "" }, set: { step?.command = $0.isEmpty ? nil : $0 }))
                .font(.system(.body, design: .monospaced))
            Menu {
                ForEach(FiletypeEditing.codes, id: \.code) { entry in
                    Button("\(entry.code)  \(entry.help)") {
                        let old = step?.command ?? ""
                        step?.command = old + (old.isEmpty || old.hasSuffix(" ") ? "" : " ") + entry.code
                    }
                }
            } label: {
                Text(verbatim: "{ }")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Insert a code for the selected files")
        }
    }

    private var listerRow: some View {
        LabeledContent("Action") {
            ActionPicker(selection: Binding(get: { step?.lister.flatMap(ListerAction.init(rawValue:)) },
                                            set: { step?.lister = $0?.rawValue }),
                         allowNone: false)
        }
    }
}

/// The entries of the context menu of a filetype: order, title and what each one does.
struct MenuStepsEditor: View {
    @Binding var steps: [FiletypeStep]
    var forDrop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        if step.action == .separator {
                            Image(systemName: "minus").frame(width: 18).foregroundStyle(.secondary)
                            Text("Separator").foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        } else {
                            TextField("Title", text: Binding(get: { steps.indices.contains(index) ? steps[index].title ?? "" : "" },
                                                             set: { if steps.indices.contains(index) { steps[index].title = $0.isEmpty ? nil : $0 } }),
                                      prompt: Text(ListerViewController.title(of: step)))
                        }
                        Button { move(index, -1) } label: { Image(systemName: "arrow.up") }.disabled(index == 0).help("Move up")
                        Button { move(index, 1) } label: { Image(systemName: "arrow.down") }.disabled(index == steps.count - 1).help("Move down")
                        Button { if steps.indices.contains(index) { steps.remove(at: index) } } label: { Image(systemName: "trash") }.help("Remove")
                    }
                    if step.action != .separator {
                        FiletypeStepEditor(title: "Action", step: Binding(get: { steps.indices.contains(index) ? steps[index] : nil },
                                                                        set: { if steps.indices.contains(index), let value = $0 { steps[index] = value } }),
                                           noneLabel: nil, forDrop: forDrop, allowAsk: false)
                    }
                }
                if index < steps.count - 1 { Divider() }
            }
            HStack {
                Button("Add Entry") { steps.append(FiletypeStep(action: .shell, title: nil)) }
                Button("Add Separator") { steps.append(FiletypeStep(action: .separator)) }
            }
            Text(forDrop
                 ? "These entries are shown in the popup menu when Drag & Drop uses Show action menu for files of this type."
                 : "These entries are added to the context menu of files of this type, after Open With. The entries of every filetype that fits the file are shown. With several files selected, only those of filetypes that fit all of them.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
    }

    private func move(_ index: Int, _ delta: Int) {
        let target = index + delta
        guard steps.indices.contains(index), steps.indices.contains(target) else { return }
        steps.swapAt(index, target)
    }
}
