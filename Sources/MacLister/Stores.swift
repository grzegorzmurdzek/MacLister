import AppKit

/// ~/Library/Application Support/MacLister (the self-test redirects it into a temp folder).
enum AppSupport {
    static var override: URL?

    static var directory: URL {
        if let override { return override }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacLister", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
}

/// Magellan's "hotlist": favourite folders, kept in bookmarks.json.
final class BookmarkStore: ObservableObject {
    static let shared = BookmarkStore()

    @Published private(set) var paths: [String] = []
    private var file: URL { AppSupport.directory.appendingPathComponent("bookmarks.json") }

    private init() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([String].self, from: data) {
            paths = saved
        }
    }

    /// Local folders are stored as paths, servers as URLs.
    static func key(for url: URL) -> String { ListerModel.comparisonKey(url) }

    static func url(forKey key: String) -> URL {
        if key.contains("://"), let url = URL(string: key) { return url }
        return URL(fileURLWithPath: key)
    }

    func contains(_ url: URL) -> Bool { paths.contains(Self.key(for: url)) }

    func add(_ url: URL) {
        let path = Self.key(for: url)
        guard !paths.contains(path) else { return }
        paths.append(path)
        save()
    }

    func remove(_ path: String) {
        paths.removeAll { $0 == path }
        save()
    }

    private func save() {
        try? JSONEncoder().encode(paths).write(to: file, options: .atomic)
    }
}

extension Notification.Name {
    static let favoritesChanged = Notification.Name("MacListerFavoritesChanged")
    static let treeAppearanceChanged = Notification.Name("MacListerTreeAppearanceChanged")
    static let iconPreviewsChanged = Notification.Name("MacListerIconPreviewsChanged")
}

/// Editable Favorites shown in the folder tree pane (seeded once from Finder's sidebar, then managed in favorites.json).
final class FavoriteStore: ObservableObject {
    static let shared = FavoriteStore()

    struct Entry: Codable, Equatable {
        var name: String
        var path: String

        var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    }

    @Published private(set) var entries: [Entry] = []
    private var file: URL { AppSupport.directory.appendingPathComponent("favorites.json") }

    private init() {
        reload()
    }

    func reload() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved
            return
        }
        if AppSupport.override == nil {
            entries = FinderSidebar.read().favorites.map {
                Entry(name: $0.name, path: $0.url.standardizedFileURL.path)
            }
            save()
        } else {
            entries = []
        }
    }

    func contains(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        return entries.contains { $0.path == path }
    }

    @discardableResult
    func add(_ url: URL, name: String? = nil) -> Bool {
        guard url.isFileURL else { return false }
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue else { return false }
        let path = standardized.path
        guard !entries.contains(where: { $0.path == path }) else { return false }
        let display = (name?.isEmpty == false ? name! : FileManager.default.displayName(atPath: path))
        entries.append(Entry(name: display, path: path))
        save()
        NotificationCenter.default.post(name: .favoritesChanged, object: nil)
        return true
    }

    @discardableResult
    func remove(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        let before = entries.count
        entries.removeAll { $0.path == path }
        guard entries.count != before else { return false }
        save()
        NotificationCenter.default.post(name: .favoritesChanged, object: nil)
        return true
    }

    /// Appends any Finder sidebar favorites not yet present in MacLister's list.
    @discardableResult
    func importFromFinder() -> Int {
        let existing = Set(entries.map(\.path))
        var added = 0
        for fav in FinderSidebar.read().favorites {
            let path = fav.url.standardizedFileURL.path
            guard !existing.contains(path) else { continue }
            entries.append(Entry(name: fav.name, path: path))
            added += 1
        }
        if added > 0 {
            save()
            NotificationCenter.default.post(name: .favoritesChanged, object: nil)
        }
        return added
    }

    private func save() {
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }
}

/// Recently visited folders across all listers.
final class PathHistory: ObservableObject {
    static let shared = PathHistory()
    private static let key = "recentPaths"

    @Published private(set) var recent: [String]

    private init() {
        recent = AppSupport.override == nil ? (UserDefaults.standard.stringArray(forKey: Self.key) ?? []) : []
    }

    func add(_ url: URL) {
        let path = BookmarkStore.key(for: url)
        recent.removeAll { $0 == path }
        recent.insert(path, at: 0)
        if recent.count > 15 { recent.removeLast(recent.count - 15) }
        if AppSupport.override == nil { UserDefaults.standard.set(recent, forKey: Self.key) }
    }

    /// Forgets every recent folder.
    func clear() {
        recent = []
        if AppSupport.override == nil { UserDefaults.standard.removeObject(forKey: Self.key) }
    }
}

/// "Clear …" commands that first ask the user.
enum HistoryClearing {
    enum Kind { case recentFolders, operationLog }

    /// Tests replace the question.
    static var confirm: (_ title: String, _ detail: String) -> Bool = { title, detail in
        NSApp.bringToFront()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: tr("Clear")).hasDestructiveAction = true
        alert.addButton(withTitle: tr("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Asks, then clears. Returns whether anything was cleared.
    @discardableResult
    static func confirmAndClear(_ kind: Kind) -> Bool {
        switch kind {
        case .recentFolders:
            guard !PathHistory.shared.recent.isEmpty else { return false }
            guard confirm(tr("Clear the list of recent folders?"), tr("The Go menu forgets the folders you visited. Bookmarks and files are not affected.")) else { return false }
            PathHistory.shared.clear()
        case .operationLog:
            guard !OperationLog.shared.records.isEmpty else { return false }
            guard confirm(tr("Clear the operation log?"), tr("Files are not affected, but Undo will no longer be possible.")) else { return false }
            OperationLog.shared.clear()
        }
        return true
    }
}

// MARK: - Filetypes (what a double-click does)

/// What a filetype does: on a double-click, or as an entry of the context menu.
struct FiletypeStep: Codable, Equatable {
    enum Action: String, Codable {
        case open        // default system behaviour
        case extract     // unpack into a sub-folder
        case quicklook
        case app         // open with `app` (bundle identifier or path to an .app)
        case shell       // run `command` (see FiletypeCommand for {f}, {F}, {o}, {O} …)
        case lister      // a button action of the lister (`lister`: "checksums", "batchRename" …)
        case copy        // Drag & Drop: copy into target folder
        case move        // Drag & Drop: move into target folder
        case makeAlias   // Drag & Drop: create Finder alias in target folder
        case makeSymlink // Drag & Drop: create symbolic link in target folder
        case ask         // Drag & Drop: show action menu on drop
        case separator   // menu only: a divider
    }
    var action: Action
    var app: String?
    var command: String?
    /// Menu only: the text of the entry (a default is made from the action when missing).
    var title: String?
    /// For `lister`: the name of a ListerAction.
    var lister: String?
}

struct FiletypeRule: Codable, Equatable {
    typealias Action = FiletypeStep.Action
    /// "zip", "tar.gz" … matched against the end of the name; "*" matches every file. "@folder" stands for every folder
    /// and "@disk" for every mounted disk (Directory Opus's Directory and Drive filetypes): they only add context-menu
    /// entries, a double-click on a folder or a disk always opens it.
    var extensions: [String]
    /// The double-click. Without it the rule has nothing to say about it (a rule that only adds menu entries).
    var action: Action?
    var app: String?
    var command: String?
    var lister: String?
    /// A name for the type (shown in the context menu when it has many entries).
    var name: String?
    /// ⌥ + double-click.
    var optionDoubleClick: FiletypeStep?
    /// Entries of the context menu for files of this type.
    var menu: [FiletypeStep]?
    /// Drag & drop onto a folder or lister.
    var dragAndDrop: FiletypeStep?
    /// ⇧ + drag & drop override.
    var shiftDragAndDrop: FiletypeStep?
    /// Extra entries shown when Drag & Drop opens the action menu.
    var dragAndDropMenu: [FiletypeStep]?

    /// The double-click as a step.
    var doubleClick: FiletypeStep { FiletypeStep(action: action ?? .open, app: app, command: command, title: nil, lister: lister) }
}

/// filetypes.json — Magellan's filetype definitions. Re-read whenever the file changes.
extension FiletypeStore {
    /// Opens filetypes.json in a text editor.
    static func openInEditor() {
        shared.ensureConfigFileExists()
        let file = shared.configURL
        if let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        }
    }
}

final class FiletypeStore {
    static let shared = FiletypeStore()

    static let defaults: [FiletypeRule] = [
        FiletypeRule(extensions: ["zip", "tar", "tar.gz", "tgz", "tar.bz2", "tbz2", "tar.xz", "txz", "tar.zst", "7z", "rar", "lha", "lzh", "cab", "gz", "bz2"],
                     action: .extract),
    ] + diskAndFolderTypes

    static let diskToken = "@disk", folderToken = "@folder"

    /// The filetypes of disks and of folders: they start without entries of their own (the menus of disks and folders
    /// are built in); what you add under "Context menu" is shown in them.
    static let diskAndFolderTypes: [FiletypeRule] = [
        FiletypeRule(extensions: [diskToken], name: "Disk"),
        FiletypeRule(extensions: [folderToken], name: "Folder"),
    ]

    /// `rules` with the Disk and Folder filetypes added at the end, or nil when it has them (or either) already.
    static func addingDiskAndFolderTypes(to rules: [FiletypeRule]) -> [FiletypeRule]? {
        let tokens = Set(rules.flatMap(\.extensions).map { $0.lowercased() })
        let missing = diskAndFolderTypes.filter { !tokens.contains($0.extensions[0]) }
        return missing.isEmpty ? nil : rules + missing
    }

    /// What a URL is for the filetypes: an ordinary file (a package such as an .app is one too), a folder or a disk.
    enum Kind { case file, folder, disk }

    static func kind(of url: URL) -> Kind {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
              values.isDirectory == true, values.isPackage != true else { return .file }
        return DeviceList.isVolume(url) ? .disk : .folder
    }

    private var rules: [FiletypeRule] = FiletypeStore.defaults
    private var loadedStamp: Date?
    private var loadedPath: String?

    var configURL: URL { AppSupport.directory.appendingPathComponent("filetypes.json") }

    func ensureConfigFileExists() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            try? encoder.encode(Self.defaults).write(to: configURL, options: .atomic)
            UserDefaults.standard.set(true, forKey: Self.diskAndFolderMigrationKey)       // the defaults have them already
            return
        }
        // a file from an earlier version gets the Disk and Folder filetypes, once (deleting them later sticks)
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.diskAndFolderMigrationKey) else { return }
        defaults.set(true, forKey: Self.diskAndFolderMigrationKey)
        guard let data = try? Data(contentsOf: configURL), let saved = try? JSONDecoder().decode([FiletypeRule].self, from: data),
              let updated = Self.addingDiskAndFolderTypes(to: saved) else { return }
        try? encoder.encode(updated).write(to: configURL, options: .atomic)
    }

    static let diskAndFolderMigrationKey = "filetypesDiskAndFolderAdded"

    /// The rules as they are in filetypes.json now (for the editor).
    func currentRules() -> [FiletypeRule] {
        reloadIfNeeded()
        return rules
    }

    /// Writes the rules to filetypes.json and uses them at once. Empty fields are left out of the file.
    func save(_ edited: [FiletypeRule]) {
        let cleaned = edited.map { rule -> FiletypeRule in
            var rule = rule
            rule.extensions = rule.extensions.filter { !$0.isEmpty }
            if rule.name?.isEmpty == true { rule.name = nil }
            if rule.menu?.isEmpty == true { rule.menu = nil }
            if rule.dragAndDropMenu?.isEmpty == true { rule.dragAndDropMenu = nil }
            return rule
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(cleaned) else { return }
        try? data.write(to: configURL, options: .atomic)
        rules = cleaned
        loadedStamp = (try? FileManager.default.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date
        loadedPath = configURL.path
    }

    /// The rule that decides what a double-click does: the first one that fits and has an action of its own.
    func rule(for url: URL) -> FiletypeRule? {
        rules(for: url).first { $0.action != nil }
    }

    /// Every rule that fits the file, in the order of the file.
    func rules(for url: URL) -> [FiletypeRule] {
        reloadIfNeeded()
        let name = url.lastPathComponent.lowercased()
        let kind = Self.kind(of: url)
        return rules.filter { Self.matches($0, name: name, kind: kind) }
    }

    /// Extensions and "*" are for files; "@folder" and "@disk" for folders and disks.
    private static func matches(_ rule: FiletypeRule, name: String, kind: Kind) -> Bool {
        rule.extensions.contains { ext in
            switch ext.lowercased() {
            case diskToken: return kind == .disk
            case folderToken: return kind == .folder
            case "*": return kind == .file
            default: return kind == .file && name.hasSuffix("." + ext.lowercased()) && name.count > ext.count + 1
            }
        }
    }

    /// First matching Drag & Drop step when all dragged items agree on the same step (else nil to use defaults).
    func dropStep(for urls: [URL], shift: Bool) -> FiletypeStep? {
        guard !urls.isEmpty else { return nil }
        var resolved: [FiletypeStep] = []
        resolved.reserveCapacity(urls.count)
        for url in urls {
            let matching = rules(for: url)
            let step: FiletypeStep? = shift
                ? (matching.first { $0.shiftDragAndDrop != nil }?.shiftDragAndDrop ?? matching.first { $0.dragAndDrop != nil }?.dragAndDrop)
                : matching.first { $0.dragAndDrop != nil }?.dragAndDrop
            guard let step else { return nil }
            resolved.append(step)
        }
        guard let first = resolved.first, resolved.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    private func matchingRules(for allURLs: [URL]) -> [FiletypeRule] {
        guard let first = allURLs.first else { return [] }
        reloadIfNeeded()
        let names = allURLs.map { ($0.lastPathComponent.lowercased(), Self.kind(of: $0)) }
        return rules(for: first).filter { rule in names.allSatisfy { Self.matches(rule, name: $0.0, kind: $0.1) } }
    }

    private func collectedSteps(for urls: [URL], extract: (FiletypeRule) -> [FiletypeStep]?) -> [FiletypeStep] {
        var steps: [FiletypeStep] = []
        for rule in matchingRules(for: urls) {
            guard let list = extract(rule), !list.isEmpty else { continue }
            if !steps.isEmpty { steps.append(FiletypeStep(action: .separator)) }
            steps.append(contentsOf: list)
        }
        return steps
    }

    /// The context-menu entries for these files: those of every rule that fits all of them, one rule after another
    /// with a divider between rules.
    func menuSteps(for urls: [URL]) -> [FiletypeStep] {
        collectedSteps(for: urls, extract: \.menu)
    }

    /// Extra entries shown in the Drag & Drop action menu for these files.
    func dropMenuSteps(for urls: [URL]) -> [FiletypeStep] {
        collectedSteps(for: urls, extract: \.dragAndDropMenu)
    }

    private func reloadIfNeeded() {
        ensureConfigFileExists()
        let stamp = (try? FileManager.default.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date
        guard stamp != loadedStamp || configURL.path != loadedPath else { return }
        loadedStamp = stamp
        loadedPath = configURL.path
        guard let data = try? Data(contentsOf: configURL) else { return }
        do { rules = try JSONDecoder().decode([FiletypeRule].self, from: data) }
        catch { NSLog("[MacLister] filetypes.json not applied: %@", String(describing: error)) }
    }
}

// MARK: - Saved layouts ("snapshot")

struct ListerSnapshot: Codable {
    var path: String
    var x: Double, y: Double, width: Double, height: Double
    var role: String
    var sort: String
    var ascending: Bool
    var showHidden: Bool
    var filter: String
    var locked: Bool?
    var label: String?
    var labelColor: String?
    /// Listers with the same number were tabs of one window (in this order); `selectedTab`: the tab that was shown.
    var tabGroup: Int?
    var selectedTab: Bool?
    /// The two panes of one two-panel window share a number; `rightPane`: the right one.
    var twoPanel: Int?
    var rightPane: Bool?
    /// Shown as icons (true) or as a list (false); nil in layouts saved before this was kept.
    var icons: Bool?
}

enum LayoutStore {
    static var url: URL { AppSupport.directory.appendingPathComponent("layout.json") }

    /// Remembers every open lister: folder, position, size, role, sort, filter.
    @discardableResult
    static func save(from manager: ListerManager) -> Int {
        let snapshots = capture(from: manager)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(snapshots).write(to: url, options: .atomic)
        return snapshots.count
    }

    /// What every open lister looks like now (a layout, or a workspace, is a list of these).
    static func capture(from manager: ListerManager) -> [ListerSnapshot] {
        var groups: [ObjectIdentifier: Int] = [:]
        var duals: [ObjectIdentifier: Int] = [:]
        return manager.menuOrder.compactMap { controller, _ in
            guard let frame = controller.window?.frame, controller.model.url.isFileURL else { return nil }   // servers are not restored
            let model = controller.model
            var tabGroup: Int?
            if manager.tabs(of: controller).count > 1, let group = controller.window?.tabGroup {
                tabGroup = groups[ObjectIdentifier(group)] ?? groups.count
                groups[ObjectIdentifier(group)] = tabGroup
            }
            var twoPanel: Int?
            if let dual = controller.dualHost {
                twoPanel = duals[ObjectIdentifier(dual)] ?? duals.count
                duals[ObjectIdentifier(dual)] = twoPanel
            }
            let role: String
            switch model.role { case .source: role = "source"; case .destination: role = "destination"; case .none: role = "none" }
            return ListerSnapshot(path: model.url.path, x: frame.minX, y: frame.minY, width: frame.width, height: frame.height,
                                  role: role, sort: model.sortKey.rawValue, ascending: model.ascending,
                                  showHidden: model.showHidden, filter: model.filter,
                                  locked: model.roleLocked ? true : nil,
                                  label: model.label.isEmpty ? nil : model.label, labelColor: model.labelColor,
                                  tabGroup: tabGroup, selectedTab: tabGroup == nil ? nil : manager.isSelectedTab(controller),
                                  twoPanel: twoPanel, rightPane: controller.dualHost?.rightPane === controller ? true : nil,
                                  icons: model.showAsIcons)
        }
    }

    /// Opens the saved listers (existing ones stay). Returns how many were opened.
    @discardableResult
    static func restore(into manager: ListerManager) -> Int {
        guard let data = try? Data(contentsOf: url),
              let snapshots = try? JSONDecoder().decode([ListerSnapshot].self, from: data) else { return 0 }
        return open(snapshots, into: manager)
    }

    /// Opens these listers (existing ones stay). Folders that are gone are skipped. Returns how many were opened.
    @discardableResult
    static func open(_ snapshots: [ListerSnapshot], into manager: ListerManager) -> Int {
        var opened: [(controller: ListerWindowController, snapshot: ListerSnapshot)] = []
        manager.restoringLayout = true      // the layout brings its own roles
        defer { manager.restoringLayout = false }
        var groupHosts: [Int: ListerWindowController] = [:]
        var dualWindows: [Int: DualListerWindowController] = [:]
        for snapshot in snapshots {
            let folder = URL(fileURLWithPath: snapshot.path)
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            let configure: (ListerWindowController) -> Void = { controller in
                controller.model.apply(sort: ListerModel.SortKey(rawValue: snapshot.sort) ?? .name,
                                       ascending: snapshot.ascending, showHidden: snapshot.showHidden, filter: snapshot.filter)
                if let icons = snapshot.icons { controller.model.setShowAsIcons(icons, remember: false) }   // this window only
                controller.model.reload()
            }
            let controller: ListerWindowController
            // A two-panel window opens with its left pane, with the folder of the right one too.
            if let number = snapshot.twoPanel {
                if let dual = dualWindows[number] {
                    controller = snapshot.rightPane == true ? dual.rightPane : dual.leftPane
                } else {
                    let right = snapshots.first { $0.twoPanel == number && $0.rightPane == true }
                        .map { URL(fileURLWithPath: $0.path) }
                        .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                    let dual = manager.openDual(left: folder, right: right ?? folder, anchor: .origin(NSPoint(x: snapshot.x, y: snapshot.y))) { dual in
                        dual.window?.setFrame(NSRect(x: snapshot.x, y: snapshot.y, width: snapshot.width, height: snapshot.height), display: false)
                    }
                    dualWindows[number] = dual
                    controller = snapshot.rightPane == true ? dual.rightPane : dual.leftPane
                }
                configure(controller)
            } else if let group = snapshot.tabGroup, Settings.listerTabs, let host = groupHosts[group],
               let tab = manager.openTab(directory: folder, in: host, configure: configure) {
                controller = tab
            } else {
                controller = manager.openLister(directory: folder, anchor: .origin(NSPoint(x: snapshot.x, y: snapshot.y))) { controller in
                    controller.window?.setFrame(NSRect(x: snapshot.x, y: snapshot.y, width: snapshot.width, height: snapshot.height), display: false)
                    configure(controller)
                }
                if let group = snapshot.tabGroup { groupHosts[group] = controller }
            }
            if let label = snapshot.label { controller.model.setLabel(label, color: snapshot.labelColor) }
            else if snapshot.labelColor != nil { controller.model.setLabel("", color: snapshot.labelColor) }
            opened.append((controller, snapshot))
        }
        // The tab that was shown is shown again; then the roles, which belong to the tabs you see.
        for (controller, snapshot) in opened where snapshot.selectedTab == true { manager.select(controller) }
        for (controller, snapshot) in opened {
            switch snapshot.role {
            // toggling a role the lister already has would clear it (a two-panel window takes its roles as it opens)
            case "source" where controller.model.role != .source:           manager.toggleRole(.source, for: controller)
            case "destination" where controller.model.role != .destination: manager.toggleRole(.destination, for: controller)
            default:            break
            }
            if snapshot.locked == true, controller.model.role != .none { controller.model.roleLocked = true }
        }
        return opened.count
    }
}
