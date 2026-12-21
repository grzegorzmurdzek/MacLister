import AppKit

/// Directory-Opus-style features: pattern selection, filter, folder sizes, compare, info,
/// duplicate, filetype actions, bookmarks.
extension ListerViewController {

    // MARK: - Small text prompt

    func promptText(title: String, message: String, initial: String, button: String,
                    completion: @escaping (String) -> Void) {
        guard let window = view.window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = initial

        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: tr("Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { completion(field.stringValue) }
        }
        field.selectText(nil)
    }

    // MARK: - Selection

    /// Replaces the selection with the rows showing these URLs.
    func select(urls: Set<URL>) {
        var indexes = IndexSet()
        for (i, row) in rows.enumerated() where urls.contains(row.url) { indexes.insert(i) }
        selectRows(indexes)
        if let first = indexes.first { scrollRowToVisible(first) }
    }

    func selectAllRows() { selectRows(IndexSet(rows.indices)) }

    func selectNoRows() { selectRows([]) }

    func invertSelection() {
        let current = selectedRowIndexes
        var inverted = IndexSet()
        for i in rows.indices where !current.contains(i) { inverted.insert(i) }
        selectRows(inverted)
    }

    func promptPattern(select: Bool) {
        promptText(
            title: select ? tr("Select by Pattern") : tr("Deselect by Pattern"),
            message: tr("Wildcards such as *.jpg or IMG_??.png, several separated by spaces. Text without wildcards matches names containing it."),
            initial: model.lastPattern,
            button: select ? tr("Select") : tr("Deselect")
        ) { [weak self] text in
            self?.model.lastPattern = text
            self?.applyPattern(text, select: select)
        }
    }

    /// Adds (or removes) every row whose name matches the pattern to the selection.
    func applyPattern(_ text: String, select: Bool) {
        let patterns = NamePattern.parse(text)
        guard !patterns.isEmpty else { return }
        var indexes = selectedRowIndexes
        for (i, row) in rows.enumerated() where NamePattern.matches(row.name, patterns: patterns) {
            if select { indexes.insert(i) } else { indexes.remove(i) }
        }
        selectRows(indexes)
    }

    // MARK: - Filter

    func promptFilter() {
        promptText(
            title: tr("Filter"),
            message: tr("Show only files matching these patterns (folders always stay). Leave empty to show everything."),
            initial: model.filter,
            button: tr("Apply")
        ) { [weak self] text in self?.model.setFilter(text) }
    }

    // MARK: - Folder sizes

    /// Calculates the sizes of the selected folders, or of all folders here when none is selected.
    func calculateFolderSizes() {
        if remoteUnavailable(tr("Folder sizes")) { return }
        let selectedFolders = selectedItems.filter(\.isDirectory).map(\.url)
        let targets = selectedFolders.isEmpty ? rows.filter(\.isDirectory).map(\.url) : selectedFolders
        guard !targets.isEmpty else {
            flash(tr("No folders to measure"))
            return
        }
        model.calculateSizes(of: targets)
    }

    // MARK: - Compare

    /// Selects, in both the source and the destination lister, the items that are missing on the
    /// other side or differ (other size, or newer). Magellan's "compare".
    func compareWithDestination() {
        let manager = ListerManager.shared
        guard let destination = manager.destinationController else {
            model.errorMessage = tr("No destination lister: press DST in the lister to compare with")
            return
        }
        guard let source = manager.sourceController ?? windowController,
              source !== destination else {
            model.errorMessage = tr("Source and destination are the same lister")
            return
        }
        model.errorMessage = nil
        let inSource = Self.differing(source.model.items, against: destination.model.items)
        let inDestination = Self.differing(destination.model.items, against: source.model.items)
        source.listerViewController?.select(urls: inSource)
        destination.listerViewController?.select(urls: inDestination)
        flash(tr("Compare: %d differ in source, %d in destination", inSource.count, inDestination.count))
    }

    /// Items of `items` that have no same-named counterpart in `other`, or whose file differs
    /// (different size, or modified more than 2 s later).
    static func differing(_ items: [FileItem], against other: [FileItem]) -> Set<URL> {
        var byName: [String: FileItem] = [:]
        for item in other { byName[item.name] = item }
        return Set(items.filter { item in
            guard let counterpart = byName[item.name] else { return true }
            if item.isDirectory || counterpart.isDirectory { return false }
            if item.size != counterpart.size { return true }
            if let mine = item.modified, let theirs = counterpart.modified, mine > theirs.addingTimeInterval(2) { return true }
            return false
        }.map(\.url))
    }

    // MARK: - Source / destination helpers

    /// Opens the selected folder (or this folder) in the destination lister.
    func showInDestination() {
        guard let destination = ListerManager.shared.destinationController, destination.model !== model else {
            model.errorMessage = tr("No other destination lister: press DST in another lister first")
            return
        }
        let target = selectedItems.count == 1 && selectedItems[0].isNavigable ? selectedItems[0].url : model.url
        destination.model.navigate(to: target)
    }

    /// Makes the destination lister show the same folder as the source.
    func destinationHere() {
        let manager = ListerManager.shared
        let sourceModel = manager.sourceController?.model ?? model
        guard let destination = manager.destinationController, destination.model !== sourceModel else {
            model.errorMessage = tr("No other destination lister: press DST in another lister first")
            return
        }
        destination.model.navigate(to: sourceModel.url)
    }

    // MARK: - Info and duplicate

    func showInfo() {
        if remoteUnavailable(tr("Info")) { return }
        let urls = model.selectedURLs.isEmpty ? [model.url] : model.selectedURLs
        model.statusMessage = tr("Reading info…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let info = InfoText.make(for: urls)
            DispatchQueue.main.async {
                self?.model.statusMessage = nil
                self?.presentInfo(info, urls: urls)
            }
        }
    }

    private func presentInfo(_ info: (title: String, body: String), urls: [URL]) {
        guard let window = view.window else { return }
        let files = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
        let openWith = files.count == urls.count && !model.isInArchive && !model.isVirtual ? InfoOpenWith.make(for: urls) : nil
        let icon = urls.count == 1 ? NSWorkspace.shared.icon(forFile: urls[0].path) : NSImage(named: NSImage.multipleDocumentsName)
        SheetPresenter().present(on: window, size: NSSize(width: 480, height: openWith == nil ? 280 : 340),
                                 closeOnEscapeOrSpace: true) { close in
            InfoView(title: info.title, text: info.body, icon: icon, openWith: openWith, canChecksum: !files.isEmpty,
                     onChecksums: { [weak self] in
                         close()
                         DispatchQueue.main.async { self?.showChecksums(for: files) }
                     },
                     onMakeDefault: { [weak self] app, done in
                         guard let self, let file = urls.first else { done(false); return }
                         self.makeDefault(app, for: file, completion: done)
                     },
                     onOther: { [weak self] done in
                         guard let self, let file = urls.first else { done(nil); return }
                         self.chooseApplication(for: [file], alwaysFor: file, completion: done)
                     },
                     close: close)
        }
    }

    /// Duplicates the selected files next to the originals ("name copy.ext").
    func duplicateSelection() {
        if remoteUnavailable(tr("Duplicate")) { return }
        if refuseInArchive(tr("Duplicate")) { return }
        let urls = model.selectedURLs
        guard !urls.isEmpty else { NSSound.beep(); return }
        duplicate(urls)
    }

    /// Copies the files next to the originals under new names ("name copy"), and selects the first copy.
    func duplicate(_ urls: [URL]) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FileTransfer.duplicate(urls)
            DispatchQueue.main.async {
                guard let self else { return }
                OperationLog.shared.record(kind: .duplicate, items: urls, result: result,
                                           from: Self.placeName(urls.first?.deletingLastPathComponent()), to: Self.placeName(self.model.url))
                var selection: [ObjectIdentifier: URL] = [:]
                if let first = result.done.first, let controller = self.windowController {
                    selection[ObjectIdentifier(controller)] = first
                }
                ListerManager.shared.reloadListers(showing: [self.model.url], selecting: selection)
                if !result.failures.isEmpty { self.model.errorMessage = result.failures.joined(separator: "; ") }
            }
        }
    }

    func duplicateLister() {
        guard let controller = windowController else { return }
        ListerManager.shared.duplicate(controller)
    }

    /// Opens the selected folder in a new lister.
    func openFolderInNewLister() {
        guard selectedItems.count == 1 else { return }
        openInNewLister(selectedItems[0])
    }

    /// Whether `item` is a folder that can open in a lister of its own (not on a server, in an archive or in a virtual place).
    func canOpenInNewLister(_ item: FileItem) -> Bool {
        item.isNavigable && !isRemote && !model.isInArchive && item.url.scheme != VirtualPlace.scheme
    }

    /// Opens the selected folder in a new tab of this lister's window.
    func openFolderInNewTab() {
        guard selectedItems.count == 1 else { return }
        openInNewTab(selectedItems[0])
    }

    func openInNewTab(_ item: FileItem) {
        guard canOpenInNewLister(item), let controller = windowController else { return }
        ListerManager.shared.openFolder(item.url, inNewTabFrom: controller)
    }

    /// The lister this view belongs to: its window's controller, or one pane of a two-panel window.
    var windowController: ListerWindowController? {
        ListerManager.shared.controller(for: self) ?? view.window?.windowController as? ListerWindowController
    }

    /// Split into Two Listers (a pane of a two-panel window); elsewhere it only explains.
    func splitTwoPanel() {
        guard let dual = windowController?.dualHost else { flash(tr("This lister is not part of a two-panel window")); return }
        ListerManager.shared.splitTwoPanel(dual)
    }

    /// Collapse to Single Lister (a pane of a two-panel window): keeps SRC and closes the other pane.
    func collapseToSinglePanel() {
        guard let dual = windowController?.dualHost else { flash(tr("This lister is not part of a two-panel window")); return }
        ListerManager.shared.collapseToSinglePanel(dual)
    }

    /// ⌘T: a new tab on this folder.
    func newTab() {
        guard let controller = windowController else { return }
        ListerManager.shared.newTab(from: controller)
    }

    func selectNeighbourTab(forward: Bool) {
        guard let controller = windowController else { return }
        guard Settings.listerTabs else { flash(tr("Tabs are off: turn them on in Settings → Tabs")); return }
        ListerManager.shared.selectNeighbourTab(of: controller, forward: forward)
    }

    /// The menu item that names this lister — or this tab, when the window has tabs.
    var nameMenuTitle: String {
        if isTab { return model.label.isEmpty ? tr("Name This Tab…") : tr("Rename This Tab…") }
        return model.label.isEmpty ? tr("Name This Lister…") : tr("Rename This Lister…")
    }

    func openInNewLister(_ item: FileItem) {
        guard canOpenInNewLister(item), let controller = windowController else { return }
        ListerManager.shared.openFolder(item.url, inNewListerFrom: controller)
    }

    func addBookmark() {
        if refuseInList(tr("Add Bookmark")) { return }
        if refuseInArchive(tr("Add Bookmark")) { return }
        BookmarkStore.shared.add(model.url)
        flash(tr("Bookmarked %@", model.url.lastPathComponent))
    }

    // MARK: - Filetypes

    /// Runs a filetype rule for a double-clicked file (⌥ + double-click: its `optionDoubleClick`, when it has one).
    /// Returns false to fall back to the default open.
    func runFiletype(_ rule: FiletypeRule, on item: FileItem, option: Bool = false) -> Bool {
        runFiletypeStep((option ? rule.optionDoubleClick : nil) ?? rule.doubleClick, on: [item])
    }

    /// Does what one step of a filetype says with these files. Returns false when there is nothing to do and the
    /// caller should open them the usual way (`open`, or `extract` for something that is no archive).
    func runFiletypeStep(_ step: FiletypeStep, on items: [FileItem]) -> Bool {
        runFiletypeStep(step, on: items.map(\.url))
    }

    func runFiletypeStep(_ step: FiletypeStep, on urls: [URL], targetFolder: URL? = nil) -> Bool {
        switch step.action {
        case .open, .separator:
            return false
        case .extract:
            let archives = urls.filter { ArchiveExtractor.isArchive($0) }
            guard !archives.isEmpty else { return false }
            extractArchives(archives, from: model, into: targetFolder)
            return true
        case .quicklook:
            toggleQuickLook()
            return true
        case .app:
            guard let spec = step.app, let app = Self.applicationURL(spec) else {
                model.errorMessage = tr("Filetype application not found: %@", step.app ?? tr("(none)"))
                return true
            }
            open(urls, with: app)
            return true
        case .shell:
            guard let command = step.command, !command.isEmpty else {
                model.errorMessage = tr("Filetype has no \"command\"")
                return true
            }
            runFiletypeCommand(command, on: urls, targetFolder: targetFolder)
            return true
        case .lister:
            guard let name = step.lister, let action = ListerAction(rawValue: name) else {
                model.errorMessage = tr("Unknown filetype action: %@", step.lister ?? tr("(none)"))
                return true
            }
            if action == .open { return false }     // that would come back here through the double-click
            perform(ListerButton(title: action.title, symbol: nil, action: action, command: step.command))
            return true
        case .copy:
            transfer(.copy, items: urls, into: targetFolder ?? destinationOrSelfURL)
            return true
        case .move:
            transfer(.move, items: urls, into: targetFolder ?? destinationOrSelfURL)
            return true
        case .makeAlias:
            makeLinksAtDrop(symbolic: false, items: urls, into: targetFolder ?? destinationOrSelfURL)
            return true
        case .makeSymlink:
            makeLinksAtDrop(symbolic: true, items: urls, into: targetFolder ?? destinationOrSelfURL)
            return true
        case .ask:
            presentDropMenu(for: urls, into: targetFolder ?? destinationOrSelfURL, anchorView: view, anchorPoint: nil)
            return true
        }
    }

    private var destinationOrSelfURL: URL {
        let manager = ListerManager.shared
        return manager.destinationController.flatMap { $0.model !== model ? $0.model.url : nil } ?? model.url
    }

    /// A shell command of a filetype: {f}, {F}, {o}, {O} … stand for the files, see FiletypeCommand.
    func runFiletypeCommand(_ template: String, on urls: [URL], targetFolder: URL? = nil) {
        if remoteUnavailable(tr("Shell commands")) { return }
        let destination = ListerManager.shared.destinationController?.model
        let usable = destination.map { $0 !== model && !$0.isRemote && $0.virtualPlace == nil } ?? false
        let sourceDir = targetFolder != nil
            ? (urls.first?.deletingLastPathComponent() ?? model.url)
            : (model.virtualPlace == nil ? model.url : (urls.first?.deletingLastPathComponent() ?? model.url))
        let destDir = targetFolder ?? (usable ? destination?.url : nil)
        let destSelection = targetFolder == nil && usable ? (destination?.selectedURLs ?? []) : []
        let context = FiletypeCommand.Context(
            directory: sourceDir,
            selection: urls,
            destinationDirectory: destDir,
            destinationSelection: destSelection)
        let expansion = FiletypeCommand.expand(template, in: context)
        if let error = expansion.error { model.errorMessage = error; return }
        materialized(urls) { [weak self] in
            self?.runShellCommands(expansion.commands, directory: context.directory, selection: urls)
        }
    }

    static func applicationURL(_ spec: String) -> URL? {
        if let byID = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spec) { return byID }
        let path = (spec as NSString).expandingTildeInPath
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    // MARK: - Drag and drop

    enum ResolvedDrop: Equatable {
        case refuse
        case copy
        case move
        case makeAlias
        case makeSymlink
        case ask
        case step(FiletypeStep)
    }

    static func droppedURLs(from pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (objects ?? []).map(\.standardizedFileURL)
    }

    static func resolveDrop(for urls: [URL], into folder: URL, modifiers: NSEvent.ModifierFlags,
                            sourceMask: NSDragOperation, store: FiletypeStore = .shared,
                            defaultAction: DropAction = Settings.defaultDropAction) -> ResolvedDrop {
        guard !urls.isEmpty else { return .refuse }
        let target = folder.standardizedFileURL.path
        let customStep = store.dropStep(for: urls, shift: modifiers.contains(.shift))
        let allowsSameFolderStep: Bool = {
            guard let action = customStep?.action else { return false }
            return action == .extract || action == .shell || action == .app || action == .lister || action == .quicklook
        }()
        let hasModifierOverride = modifiers.contains(.option) || modifiers.contains(.command)
        for url in urls {
            let item = url.standardizedFileURL
            if target == item.path || target.hasPrefix(item.path + "/") { return .refuse }
            if item.deletingLastPathComponent().path == target {
                if hasModifierOverride || !allowsSameFolderStep { return .refuse }
            }
        }

        func constrainTransfer(_ wanted: ResolvedDrop) -> ResolvedDrop {
            if wanted == .move && !sourceMask.contains(.move) {
                return sourceMask.contains(.copy) ? .copy : .refuse
            }
            if wanted == .copy && !sourceMask.contains(.copy) {
                return sourceMask.contains(.move) ? .move : .refuse
            }
            return wanted
        }

        if modifiers.contains(.option) && modifiers.contains(.command) {
            return .makeAlias
        }
        if modifiers.contains(.option) {
            return constrainTransfer(.copy)
        }
        if modifiers.contains(.command) {
            return constrainTransfer(.move)
        }
        if let customStep {
            switch customStep.action {
            case .copy:        return constrainTransfer(.copy)
            case .move:        return constrainTransfer(.move)
            case .makeAlias:   return .makeAlias
            case .makeSymlink: return .makeSymlink
            case .ask:         return .ask
            case .extract, .app, .shell, .lister, .quicklook, .open:
                return .step(customStep)
            case .separator:
                break
            }
        }
        switch defaultAction {
        case .finder:  return constrainTransfer(urls.allSatisfy { sameVolume($0, folder) } ? .move : .copy)
        case .copy:    return constrainTransfer(.copy)
        case .move:    return constrainTransfer(.move)
        case .alias:   return .makeAlias
        case .symlink: return .makeSymlink
        case .ask:     return .ask
        }
    }

    /// Finder rules by default (or customized via Settings / Filetypes): returns [] when drop is refused.
    static func dragOperation(for urls: [URL], into folder: URL, modifiers: NSEvent.ModifierFlags,
                              sourceMask: NSDragOperation) -> NSDragOperation {
        switch resolveDrop(for: urls, into: folder, modifiers: modifiers, sourceMask: sourceMask) {
        case .refuse:
            return []
        case .move:
            return .move
        case .copy:
            return .copy
        case .makeAlias, .makeSymlink:
            if sourceMask.contains(.link) { return .link }
            if sourceMask.contains(.copy) { return .copy }
            if sourceMask.contains(.move) { return .move }
            return .generic
        case .ask, .step:
            if sourceMask.contains(.copy) { return .copy }
            if sourceMask.contains(.generic) { return .generic }
            return .move
        }
    }

    @discardableResult
    func performResolvedDrop(urls: [URL], into folder: URL, modifiers: NSEvent.ModifierFlags,
                             sourceMask: NSDragOperation, anchorView: NSView? = nil, anchorPoint: NSPoint? = nil) -> Bool {
        if RemoteURL.isRemote(folder) {
            let op = Self.remoteDragOperation(for: urls, modifiers: modifiers)
            guard op != [] else { return false }
            transfer(op == .move ? .move : .copy, items: urls, into: folder)
            return true
        }
        let resolved = Self.resolveDrop(for: urls, into: folder, modifiers: modifiers, sourceMask: sourceMask)
        switch resolved {
        case .refuse:
            return false
        case .copy:
            transfer(.copy, items: urls, into: folder)
            return true
        case .move:
            transfer(.move, items: urls, into: folder)
            return true
        case .makeAlias:
            makeLinksAtDrop(symbolic: false, items: urls, into: folder)
            return true
        case .makeSymlink:
            makeLinksAtDrop(symbolic: true, items: urls, into: folder)
            return true
        case .step(let step):
            runDropStep(step, on: urls, into: folder)
            return true
        case .ask:
            let targetView = anchorView ?? view
            let point = anchorPoint ?? targetView.convert(view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            DispatchQueue.main.async { [weak self, weak targetView] in
                guard let self, let targetView else { return }
                self.presentDropMenu(for: urls, into: folder, anchorView: targetView, anchorPoint: point)
            }
            return true
        }
    }

    private func runDropStep(_ step: FiletypeStep, on urls: [URL], into folder: URL) {
        if !runFiletypeStep(step, on: urls, targetFolder: folder) {
            if step.action == .extract {
                model.errorMessage = tr("not a supported archive")
            } else {
                transfer(.copy, items: urls, into: folder)
            }
        }
    }

    func makeDropMenu(for urls: [URL], into folder: URL) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ handler: @escaping () -> Void) {
            let item = DropMenuItem(title: title, action: #selector(DropMenuItem.fire), keyEquivalent: "")
            item.target = item
            item.handler = handler
            menu.addItem(item)
        }
        add(tr("Copy Here")) { [weak self] in self?.transfer(.copy, items: urls, into: folder) }
        add(tr("Move Here")) { [weak self] in self?.transfer(.move, items: urls, into: folder) }
        add(tr("Make Alias Here")) { [weak self] in self?.makeLinksAtDrop(symbolic: false, items: urls, into: folder) }
        add(tr("Make Symbolic Link Here")) { [weak self] in self?.makeLinksAtDrop(symbolic: true, items: urls, into: folder) }
        let archives = urls.filter { ArchiveExtractor.isArchive($0) }
        if !archives.isEmpty {
            add(tr("Extract Here")) { [weak self] in
                guard let self else { return }
                self.extractArchives(archives, from: self.model, into: folder)
            }
        }
        let custom = FiletypeStore.shared.dropMenuSteps(for: urls)
        if !custom.isEmpty {
            menu.addItem(.separator())
            for step in custom {
                if step.action == .separator {
                    if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
                    continue
                }
                add(Self.title(of: step)) { [weak self] in self?.runDropStep(step, on: urls, into: folder) }
            }
            if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.numberOfItems - 1) }
        }
        return menu
    }

    func presentDropMenu(for urls: [URL], into folder: URL, anchorView: NSView, anchorPoint: NSPoint?) {
        let menu = makeDropMenu(for: urls, into: folder)
        let point = anchorPoint ?? NSPoint(x: anchorView.bounds.midX, y: anchorView.bounds.midY)
        menu.popUp(positioning: nil, at: point, in: anchorView)
    }

    func makeLinksAtDrop(symbolic: Bool, items urls: [URL], into folder: URL) {
        if ArchiveBrowser.shared.location(of: folder) != nil {
            flash(tr("“%@” is not available inside an archive: it is read-only. Copy the files out first.", symbolic ? tr("Make Symbolic Link") : tr("Make Alias")))
            return
        }
        let result = LinkMaker.make(symbolic: symbolic, items: urls, in: folder)
        ListerManager.shared.reloadListers(showing: [folder])
        if !result.failures.isEmpty { model.errorMessage = result.failures.joined(separator: "; ") }
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        func id(_ url: URL) -> NSObject? {
            (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        }
        guard let x = id(a), let y = id(b) else { return false }
        return x.isEqual(y)
    }

    // MARK: - Transient status

    /// Shows a message in the status bar for a few seconds.
    func flash(_ text: String) { model.flash(text) }

    // MARK: - Select by attributes

    func promptSelectByAttributes() {
        guard let window = view.window else { return }
        SheetPresenter().present(on: window, size: NSSize(width: 440, height: 330)) { close in
            SelectByAttributesView(onSelect: { [weak self] filter in self?.applyAttributeFilter(filter) }, close: close)
        }
    }

    /// Adds every matching row to the selection.
    func applyAttributeFilter(_ filter: AttributeFilter) {
        var indexes = selectedRowIndexes
        for (i, row) in rows.enumerated() where filter.matches(row) { indexes.insert(i) }
        selectRows(indexes)
        flash(tr("%d selected", indexes.count))
    }

    // MARK: - Batch rename and attributes

    func promptBatchRename() {
        if remoteUnavailable(tr("Batch rename")) { return }
        if refuseInArchive(tr("Batch rename")) { return }
        let urls = model.selectedURLs
        guard !urls.isEmpty, let window = view.window else { NSSound.beep(); return }
        if refuseIfBusy(urls) { return }
        SheetPresenter().present(on: window, size: NSSize(width: 620, height: 560)) { close in
            BatchRenameView(items: urls, onApply: { [weak self] plan in self?.applyRename(plan) }, close: close)
        }
    }

    func applyRename(_ plan: [RenameEntry]) {
        let result = BatchRename.apply(plan)
        var selection: [ObjectIdentifier: URL] = [:]
        if let first = result.renamed.first, let controller = windowController { selection[ObjectIdentifier(controller)] = first }
        ListerManager.shared.reloadListers(showing: Array(Set(plan.map { $0.url.deletingLastPathComponent() })), selecting: selection)
        if !result.failures.isEmpty { model.errorMessage = result.failures.joined(separator: "; ") }
        else { flash(result.renamed.count == 1 ? tr("Renamed 1 item") : trCount("Renamed %d items", result.renamed.count)) }
    }

    /// Permissions, dates, hidden flag, tags and comment of the selection (or of this folder).
    func promptAttributes() {
        if refuseInArchive(tr("Attributes")) { return }
        if remoteUnavailable(tr("Attributes")) { return }
        let urls = model.selectedURLs.isEmpty ? [model.url] : model.selectedURLs
        guard let window = view.window else { return }
        let title = urls.count == 1 ? tr("Attributes of “%@”", urls[0].lastPathComponent) : trCount("Attributes of %d Items", urls.count)
        let initial = AttributeFormState.initial(for: urls)
        SheetPresenter().present(on: window, size: NSSize(width: 480, height: 560)) { close in
            AttributesView(title: title, initial: initial, onApply: { [weak self] change in self?.applyAttributes(change, to: urls) }, close: close)
        }
    }

    func applyAttributes(_ change: AttributeChange, to urls: [URL]) {
        let failures = AttributeEditor.apply(change, to: urls)
        model.reload()
        if !failures.isEmpty { model.errorMessage = failures.joined(separator: "; ") } else { flash(tr("Attributes changed")) }
    }

    // MARK: - Alias and symbolic link

    /// Creates aliases or symbolic links to the selected items in the destination lister's folder, or
    /// next to the originals when there is no destination.
    func makeLinks(symbolic: Bool) {
        if refuseInArchive(symbolic ? tr("Make Symbolic Link") : tr("Make Alias")) { return }
        if remoteUnavailable(tr("Aliases and links")) { return }
        let urls = model.selectedURLs
        guard !urls.isEmpty else { NSSound.beep(); return }
        let manager = ListerManager.shared
        let folder = manager.destinationController.flatMap { $0.model !== model ? $0.model.url : nil }
        let result = LinkMaker.make(symbolic: symbolic ? true : false, items: urls, in: folder)
        let shown = [model.url] + (folder.map { [$0] } ?? [])
        manager.reloadListers(showing: shown)
        if !result.failures.isEmpty { model.errorMessage = result.failures.joined(separator: "; ") }
    }
}

extension ListerViewController {
    /// Test helper: selects the rows showing these URLs.
    func setSelectionForSheetTest(_ urls: [URL]) { select(urls: Set(urls)) }
}

private final class DropMenuItem: NSMenuItem {
    var handler: (() -> Void)?
    @objc func fire() { handler?() }
}
