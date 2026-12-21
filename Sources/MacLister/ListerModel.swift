import Foundation
import Combine

struct FileItem: Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let isPackage: Bool
    let isHidden: Bool
    var size: Int64?
    var modified: Date?
    /// Devices list only: the disk's used and free space (`size` is its capacity).
    var used: Int64? = nil
    var free: Int64? = nil
    // Loaded only while the matching column is visible:
    var created: Date? = nil
    var kind: String? = nil
    var permissions: Int? = nil
    var tags: [String] = []
    var comment: String? = nil
    // Loaded only while the files are grouped by them:
    var lastOpened: Date? = nil
    var added: Date? = nil
    var application: String? = nil
    var isSymlink = false          // servers only: shown as a file, but may point to a folder

    /// How full the disk is, 0…1 (Devices list).
    var usedFraction: Double? {
        guard let size, size > 0, let used else { return nil }
        return min(1, max(0, Double(used) / Double(size)))
    }

    /// Folders we can descend into (bundles such as .app are opened, not entered).
    var isNavigable: Bool { isDirectory && !isPackage }

    func withSize(_ newSize: Int64) -> FileItem {
        var copy = self
        copy.size = newSize
        return copy
    }
}

/// What the status line shows while a copy, move or other long job runs.
struct TransferStatus {
    var text: String
    var fraction: Double?          // nil: indeterminate
    var cancel: () -> Void
    var details: TransferMonitor? = nil     // opened when the progress bar is clicked
}

/// Magellan-style role of a lister: Copy/Move go from the source lister to the destination lister.
enum ListerRole { case none, source, destination }

/// State of one lister: current folder, its (sorted) contents, selection, history.
final class ListerModel: ObservableObject {
    enum SortKey: String { case name, size, bytes, date, created, kind, ext, permissions, tags, comment, folder, used, free, usage }

    @Published private(set) var url: URL
    @Published private(set) var items: [FileItem] = []
    @Published var errorMessage: String?
    @Published var syncBrowsing = false
    /// Called after a successful navigation with `(oldURL, newURL)` (used for synchronized browsing).
    var onNavigate: ((URL, URL) -> Void)?
    @Published var statusMessage: String?      // transient info, e.g. "Copying 3 items…"
    @Published var progress: TransferStatus?   // running copy / move: progress bar with a Cancel button
    /// Optional name and colour the user gave this lister ("NAS", "Backup" …).
    @Published var label = ""
    @Published var labelColor: String?
    @Published var role: ListerRole = .none
    /// true: the path bar shows an editable text field instead of the clickable breadcrumb.
    @Published var editingPath = false
    /// A locked role cannot be changed, cleared or swapped away until it is unlocked.
    @Published var roleLocked = false
    /// Icons instead of a list (this lister). Choosing it is remembered for the folder, and it is the way folders
    /// without a choice of their own, and new listers, start.
    @Published private(set) var showAsIcons = Settings.showAsIcons
    /// The last change of showAsIcons came from entering a folder, not from the user: the lister need not announce it.
    private(set) var viewChangedByNavigation = false
    @Published var selectedURLs: [URL] = []
    @Published private(set) var showHidden = false
    @Published private(set) var sortKey: SortKey = .name
    @Published private(set) var ascending = true
    /// What the files are grouped by (Finder's Group By). Remembered for each folder, like the icons or the list.
    @Published private(set) var groupKey: GroupKey = .none
    /// Show-pattern filter: files must match it, folders are always shown. Empty = no filter.
    @Published private(set) var filter = ""
    /// Remembered between "select by pattern" prompts.
    var lastPattern = "*"
    /// The sort order the user last chose by hand: folders without a snapshot use it.
    private var userSort: (key: SortKey, ascending: Bool) = (.name, true)
    private var sizeGeneration = 0
    typealias Measure = FolderSize.Measure
    private var sizeCache: [URL: Int64] = [:]     // folder sizes calculated on request

    /// Item the view should select after the next load (e.g. the folder we just left via Parent).
    var revealOnLoad: URL?

    private var backStack: [URL] = []
    private var watcher: DirectoryWatcher?
    private var loadGeneration = 0          // lets a late answer from a server be ignored

    /// Sum of the known sizes of the selected items.
    var selectedBytes: Int64 {
        let selected = Set(selectedURLs)
        return items.filter { selected.contains($0.url) }.compactMap(\.size).reduce(0, +)
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var isRemote: Bool { RemoteURL.isRemote(url) }
    var canGoParent: Bool { !isVirtual && (RemoteURL.isRemote(url) ? RemoteURL.path(of: url) != "/" : url.path != "/") }

    /// Two locations are the same folder when their keys are equal (symlinks in /var vs /private/var are
    /// folded for local folders).
    static func comparisonKey(_ url: URL) -> String {
        if url.scheme == VirtualPlace.scheme { return url.absoluteString }
        return RemoteURL.isRemote(url) ? RemoteURL.normalized(url).absoluteString : url.standardizedFileURL.path
    }

    /// What the path field shows: a plain path for local folders, the URL for servers.
    static func displayPath(_ url: URL) -> String {
        if let location = ArchiveBrowser.shared.location(of: url) {          // the archive's own path, then what is inside
            return ([displayPath(location.archive)] + location.inner).joined(separator: "/")
        }
        if let title = VirtualPlace.title(for: url) { return title }
        return url.isFileURL ? url.path : (RemoteURL.normalized(url).absoluteString.removingPercentEncoding ?? url.absoluteString)
    }

    /// Recents, Shared and Devices are lists, not folders.
    var virtualPlace: VirtualPlace? { VirtualPlace.place(for: url) }
    var isVirtual: Bool { virtualPlace != nil }
    private var sortBeforeVirtual: (key: SortKey, ascending: Bool)?
    private var sharedObserver: NSObjectProtocol?
    private var volumeObservers: [NSObjectProtocol] = []

    init(url: URL) {
        self.url = VirtualPlace.place(for: url) != nil ? url : (RemoteURL.isRemote(url) ? RemoteURL.normalized(url) : url.standardizedFileURL)
        applyFolderSort(for: self.url)
        applyFolderView(for: self.url)
        applyFolderGroup(for: self.url)
        reload()
        watchCurrentFolder()
        sharedObserver = NotificationCenter.default.addObserver(forName: .sharedPlacesChanged, object: nil, queue: .main) { [weak self] _ in
            if self?.virtualPlace == .shared { self?.loadVirtual() }
        }
        // a disk plugged in, ejected or renamed while the Devices list is open
        volumeObservers = DeviceList.observeChanges { [weak self] in
            if self?.virtualPlace == .devices { self?.loadVirtual() }
        }
    }

    /// The running search of a Find list, if any.
    private var findToken: CancelToken?

    func cancelFind() {
        findToken?.cancel()
        findToken = nil
        if progress != nil, virtualPlace == .find { progress = nil }
    }

    deinit {
        findToken?.cancel()
        if let sharedObserver { NotificationCenter.default.removeObserver(sharedObserver) }
        DeviceList.stopObserving(volumeObservers)
    }

    // MARK: Recents and Shared

    private func navigateVirtual(_ place: VirtualPlace, to target: URL, recordHistory: Bool) -> Bool {
        if target != url, recordHistory { backStack.append(url) }
        if sortBeforeVirtual == nil { sortBeforeVirtual = (sortKey, ascending) }
        sortKey = place == .recents ? .date : .name
        ascending = place != .recents
        watcher?.stop()
        watcher = nil
        sizeCache = [:]
        url = target
        items = []
        errorMessage = nil
        loadVirtual()
        return true
    }

    /// A folder with a snapshot is sorted the way it was saved; any other folder the way the user last chose.
    private func applyFolderSort(for target: URL) {
        guard target.isFileURL else { return }
        if let snapshot = SnapshotStore.shared.snapshot(for: target), let key = SortKey(rawValue: snapshot.sort) {
            sortKey = key
            ascending = snapshot.ascending
        } else {
            sortKey = userSort.key
            ascending = userSort.ascending
        }
    }

    /// A folder the user chose icons or the list for shows that way again; any other folder keeps the view that is on.
    /// (A lister that was brought to icons by one folder goes back to the way the user last chose for the next one.)
    private func applyFolderView(for target: URL) {
        guard ViewModeStore.isRemembered(target) else { return }
        let wanted = ViewModeStore.shared.mode(for: target) ?? Settings.showAsIcons
        guard wanted != showAsIcons else { return }
        viewChangedByNavigation = true
        showAsIcons = wanted
    }

    /// Only real, local folders are grouped: Recents, Shared, Devices, servers and archives have no groups.
    var canGroup: Bool { ViewModeStore.isRemembered(url) }

    /// The grouping that is in force: the one of the folder, nothing where grouping is not possible.
    var effectiveGroup: GroupKey { Self.grouping(groupKey, for: url) }

    /// `key` where `target` can be grouped, else none.
    static func grouping(_ key: GroupKey, for target: URL) -> GroupKey { ViewModeStore.isRemembered(target) ? key : .none }

    /// A folder the user grouped shows its groups again; any other folder is not grouped.
    private func applyFolderGroup(for target: URL) {
        guard ViewModeStore.isRemembered(target) else { return }
        groupKey = ViewModeStore.shared.group(for: target) ?? .none
    }

    /// Groups the files by `key` (`.none`: no groups) and remembers it for this folder.
    func setGroup(_ key: GroupKey) {
        guard canGroup, key != groupKey else { return }
        groupKey = key
        ViewModeStore.shared.setGroup(key, for: url)
        objectWillChange.send()
        reload()            // the data the groups need is read now
    }

    /// The user's choice for the folder shown has been saved.
    var hasSavedView: Bool { ViewModeStore.shared.contains(url) }

    /// Forgets the choice made for this folder: it shows the way the user last chose, like any other.
    func forgetSavedView() {
        guard hasSavedView else { return }
        ViewModeStore.shared.remove(url)
        let wanted = Settings.showAsIcons
        if wanted != showAsIcons { viewChangedByNavigation = false; showAsIcons = wanted }
        objectWillChange.send()
        if groupKey != .none, canGroup {
            groupKey = .none
            reload()
        }
    }

    /// Leaving Recents / Shared brings back the sort order the user had.
    private func restoreSortAfterVirtual() {
        guard let saved = sortBeforeVirtual else { return }
        sortKey = saved.key
        ascending = saved.ascending
        sortBeforeVirtual = nil
    }

    func loadVirtual() {
        guard let place = virtualPlace else { return }
        loadGeneration += 1
        let generation = loadGeneration
        let patterns = NamePattern.parse(filter)
        func shown(_ list: [FileItem]) -> [FileItem] {
            let kept = filter.isEmpty ? list : list.filter { $0.isNavigable || NamePattern.matches($0.name, patterns: patterns) }
            return Self.sorted(kept, by: sortKey, ascending: ascending)
        }
        switch place {
        case .recents:
            statusMessage = tr("Searching…")
            let columns = ColumnSettings.visible
            RecentFiles.fetch { [weak self] seeds in
                guard let self, generation == self.loadGeneration, self.virtualPlace == .recents else { return }
                if self.statusMessage == tr("Searching…") { self.statusMessage = nil }
                let made: [FileItem] = seeds.map { seed in
                    var item = self.makeItem(for: seed.url, keys: Self.itemKeys(columns), columns: columns)
                    item.modified = seed.lastUsed              // the list is about when a file was last opened
                    return item
                }
                self.items = shown(made)
                if self.items.isEmpty { self.flash(tr("No recently opened files found")) }
            }
        case .find:
            loadFind(generation: generation, shown: shown)
        case .devices:
            items = shown(DeviceList.rows()) + shown(DeviceList.placeRows())      // the disks, then the folders, each sorted
        case .shared:
            SharedPlaces.shared.start()
            items = shown(SharedPlaces.shared.rows())
            if items.isEmpty { statusMessage = tr("Searching the network…") }
            else if statusMessage == tr("Searching the network…") { statusMessage = nil }
        }
    }

    /// Runs the search of a Find list; the rows appear while it works, and Cancel (in the status line) stops it.
    private func loadFind(generation: Int, shown: @escaping ([FileItem]) -> [FileItem]) {
        cancelFind()
        guard let query = FindQuery(url: url) else {
            items = []
            flash(tr("This search cannot be repeated"))
            return
        }
        let token = CancelToken()
        findToken = token
        items = []
        statusMessage = nil
        let columns = ColumnSettings.visible
        let keys = Self.itemKeys(columns)
        func progressText(_ count: Int) -> String { count == 0 ? tr("Searching…") : tr("Searching… %d found", count) }
        progress = TransferStatus(text: progressText(0), fraction: nil, cancel: { [weak self] in self?.cancelFind() })
        FindEngine.run(query, showHidden: showHidden, cancel: token, batch: { [weak self] urls in
            guard let self, generation == self.loadGeneration, self.virtualPlace == .find else { return }
            let made = urls.map { self.makeItem(for: $0, keys: keys, columns: columns) }
            self.items = shown(self.items + made)
            if self.progress != nil {
                self.progress = TransferStatus(text: progressText(self.items.count), fraction: nil, cancel: { [weak self] in self?.cancelFind() })
            }
        }, done: { [weak self] outcome in
            guard let self, generation == self.loadGeneration, self.virtualPlace == .find else { return }
            self.progress = nil
            self.findToken = nil
            let count = self.items.count
            if outcome.cancelled {
                self.flash(tr("Search stopped: %d found so far", count))
            } else if count == 0 {
                self.flash(outcome.usedSpotlight ? tr("Nothing found (Spotlight). For folders it does not index, search the folders directly.")
                                                 : tr("Nothing found"), seconds: 10)
            } else {
                let how = outcome.usedSpotlight ? tr("Spotlight") : tr("folder scan")
                let more = outcome.truncated ? " · " + tr("only the first %d are shown", FindEngine.limit) : ""
                self.flash(trCount("%d items", count) + " · " + how + more, seconds: 15)
            }
        })
    }

    // MARK: Auto-refresh

    /// Re-reads the folder when something changes on disk (FSEvents).
    private func watchCurrentFolder() {
        watcher?.stop()
        watcher = nil
        guard url.isFileURL else { return }     // servers are refreshed on request, not watched
        watcher = DirectoryWatcher(directory: url) { [weak self] in self?.refreshFromDisk() }
    }

    /// Quiet reload: keeps messages and selection, and does nothing when the listing is unchanged.
    func refreshFromDisk() {
        guard url.isFileURL else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            errorMessage = tr("This folder no longer exists")
            return
        }
        guard let listing = try? Self.sorted(list(url), by: sortKey, ascending: ascending, grouping: effectiveGroup), listing != items else { return }
        revealOnLoad = nil
        items = listing
    }

    // MARK: Navigation

    @discardableResult
    func navigate(to target: URL, selecting: URL? = nil, recordHistory: Bool = true) -> Bool {
        cancelFind()
        if let place = VirtualPlace.place(for: target) { return navigateVirtual(place, to: target, recordHistory: recordHistory) }
        if RemoteURL.isRemote(target) { return navigateRemote(RemoteURL.normalized(target), selecting: selecting, recordHistory: recordHistory) }
        let target = target.standardizedFileURL
        if target != url { sizeCache = [:] }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue else {
            errorMessage = tr("Not a folder: %@", target.path)
            return false
        }
        let sortBefore = (sortKey, ascending, sortBeforeVirtual)
        restoreSortAfterVirtual()
        let groupBefore = groupKey
        applyFolderSort(for: target)
        applyFolderView(for: target)
        applyFolderGroup(for: target)
        let previousURL = url
        do {
            let listing = Self.sorted(try list(target), by: sortKey, ascending: ascending, grouping: Self.grouping(groupKey, for: target))
            if recordHistory, target != url { backStack.append(url) }
            revealOnLoad = selecting
            url = target            // before items: observers of `items` already see the new url
            items = listing
            errorMessage = nil
            if !isInArchive { PathHistory.shared.add(target) }
            watchCurrentFolder()
            if previousURL != target { onNavigate?(previousURL, target) }
            return true
        } catch {
            (sortKey, ascending, sortBeforeVirtual) = sortBefore          // we stay where we were, so does the sort order
            groupKey = groupBefore
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Computes the matching target folder for synchronized browsing when a paired lister moves
    /// from `oldURL` to `newURL`. Returns `nil` if the relative target does not exist as a folder.
    static func synchronizedTarget(from oldURL: URL, to newURL: URL, otherURL: URL) -> URL? {
        guard oldURL.isFileURL, newURL.isFileURL, otherURL.isFileURL else { return nil }
        let oldParts = oldURL.standardizedFileURL.pathComponents
        let newParts = newURL.standardizedFileURL.pathComponents
        var common = 0
        while common < oldParts.count && common < newParts.count && oldParts[common] == newParts[common] {
            common += 1
        }
        guard common < oldParts.count || common < newParts.count else { return nil }
        let upCount = oldParts.count - common
        let downParts = newParts[common...]
        let otherStd = otherURL.standardizedFileURL
        guard upCount < otherStd.pathComponents.count else { return nil }
        var target = otherStd
        for _ in 0..<upCount {
            target = target.deletingLastPathComponent()
        }
        for part in downParts {
            target = target.appendingPathComponent(part, isDirectory: true)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return target.standardizedFileURL
    }

    // MARK: Servers

    /// Lists a server folder in the background; the lister keeps showing the old folder until the answer
    /// arrives, and a slower earlier answer never overwrites a newer one.
    private func navigateRemote(_ target: URL, selecting: URL?, recordHistory: Bool) -> Bool {
        guard let session = RemoteSessions.shared.session(for: target) else {
            errorMessage = tr("Not connected to %@: use Connect to Server…", RemoteURL.serverLabel(of: target))
            return false
        }
        loadGeneration += 1
        let generation = loadGeneration
        let path = RemoteURL.path(of: target)
        statusMessage = tr("Loading…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try session.fs.list(path) }
            DispatchQueue.main.async {
                guard let self, generation == self.loadGeneration else { return }
                if self.statusMessage == tr("Loading…") { self.statusMessage = nil }
                switch result {
                case .success(let entries):
                    if recordHistory, target != self.url { self.backStack.append(self.url) }
                    self.revealOnLoad = selecting
                    self.watcher?.stop()
                    self.watcher = nil
                    self.restoreSortAfterVirtual()
                    if target != self.url { self.sizeCache = [:] }
                    self.url = target
                    self.items = Self.sorted(self.remoteItems(entries, in: target), by: self.sortKey, ascending: self.ascending)
                    self.errorMessage = nil
                    PathHistory.shared.add(target)
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                }
            }
        }
        return true
    }

    /// Entries of a server listing as lister rows, with the hidden-files setting and the filter applied.
    func remoteItems(_ entries: [RemoteEntry], in folder: URL) -> [FileItem] {
        let patterns = NamePattern.parse(filter)
        return entries.compactMap { entry in
            if entry.name.hasPrefix("."), !showHidden { return nil }
            if !filter.isEmpty, !entry.isDirectory, !NamePattern.matches(entry.name, patterns: patterns) { return nil }
            let child = RemoteURL.child(of: folder, named: entry.name)
            var item = FileItem(url: child, name: entry.name, isDirectory: entry.isDirectory, isPackage: false,
                                isHidden: entry.name.hasPrefix("."), size: entry.isDirectory ? sizeCache[child] : entry.size,
                                modified: entry.modified, permissions: entry.permissions)
            item.isSymlink = entry.isSymlink
            return item
        }
    }

    @discardableResult
    func navigate(toPath path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed: String
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2) ||
           (trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2) {
            typed = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            typed = trimmed
        }
        if let address = URL(string: typed), RemoteURL.isRemote(address) { return navigate(to: address) }
        if let address = URL(string: typed), NetworkMount.isMountable(address) {      // smb://server/share: mounted, then shown
            NetworkMount.mount(address, in: self)
            return true
        }
        if RemoteURL.isRemote(url) {
            // on a server: absolute, or relative to the folder shown
            let absolute = typed.hasPrefix("/") ? typed : RemoteURL.join(RemoteURL.path(of: url), typed)
            return navigate(to: RemoteURL.with(path: absolute, on: url))
        }
        let expanded = (typed as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return false }
        let target = URL(fileURLWithPath: expanded, relativeTo: url)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue {
            return navigate(to: target.deletingLastPathComponent(), selecting: target)
        }
        return navigate(to: target)
    }

    func goParent() {
        guard canGoParent else { return }
        if let location = archiveLocation, location.inner.isEmpty {          // the top of an archive: back to where it lies
            navigate(to: location.archive.deletingLastPathComponent(), selecting: location.archive)
            return
        }
        navigate(to: url.deletingLastPathComponent(), selecting: url)
    }

    /// Folders Back can return to, nearest first (the list under a right-click on Back).
    var backHistory: [URL] { Array(backStack.reversed()) }

    /// Jumps back several steps at once: the folder `steps` entries back becomes current.
    func goBack(steps: Int) {
        guard steps >= 1, steps <= backStack.count else { return }
        let saved = backStack
        let target = backStack[backStack.count - steps]
        backStack.removeLast(steps)
        if !navigate(to: target, selecting: url, recordHistory: false) { backStack = saved }
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        if !navigate(to: previous, selecting: url, recordHistory: false) { backStack.append(previous) }
    }

    func reload(selecting: URL? = nil) {
        if isVirtual { loadVirtual(); return }
        if RemoteURL.isRemote(url) {
            _ = navigateRemote(url, selecting: selecting, recordHistory: false)
            return
        }
        do {
            let listing = Self.sorted(try list(url), by: sortKey, ascending: ascending, grouping: effectiveGroup)
            revealOnLoad = selecting
            items = listing
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleHidden() {
        showHidden.toggle()
        reload()
    }

    func setFilter(_ text: String) {
        filter = text.trimmingCharacters(in: .whitespacesAndNewlines)
        reload()
    }

    /// Shows a message in the status line for a few seconds.
    func flash(_ text: String, seconds: Double = 6) {
        statusMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.statusMessage == text { self?.statusMessage = nil }
        }
    }

    /// Used when duplicating or restoring a lister; call `reload()` afterwards.
    func apply(sort: SortKey, ascending: Bool, showHidden: Bool, filter: String) {
        sortKey = sort
        self.ascending = ascending
        userSort = (sort, ascending)
        self.showHidden = showHidden
        self.filter = filter
    }

    func setLabel(_ name: String, color: String?) {
        label = name
        labelColor = name.isEmpty && color == nil ? nil : color
    }

    /// How this lister is called in menus: its label, else the folder's name.
    var displayName: String {
        if !label.isEmpty { return label }
        if let location = archiveLocation { return location.inner.last ?? location.archive.lastPathComponent }
        if let title = VirtualPlace.title(for: url), virtualPlace != nil { return title }
        return url.isFileURL ? FileManager.default.displayName(atPath: url.path) : RemoteURL.serverLabel(of: url)
    }

    func inherit(from other: ListerModel) {
        apply(sort: other.sortKey, ascending: other.ascending, showHidden: other.showHidden, filter: other.filter)
        lastPattern = other.lastPattern
        groupKey = other.groupKey
    }

    /// Recursive folder sizes in the background. Each folder's size shows in the Size column as soon as it is
    /// known; the status line shows progress with a Cancel button and, at the end, the total of all folders
    /// (and what they take on disk).
    func calculateSizes(of urls: [URL]) {
        guard !urls.isEmpty, url.isFileURL else { return }
        let folder = url
        let token = CancelToken()
        sizeGeneration += 1
        let generation = sizeGeneration
        let count = urls.count
        progress = TransferStatus(text: tr("Calculating sizes…"), fraction: 0, cancel: { token.cancel() })
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var total = Measure()
            var done = 0
            for item in urls {
                if token.isCancelled { break }
                DispatchQueue.main.async {
                    guard let self, self.sizeGeneration == generation else { return }
                    self.progress = TransferStatus(text: tr("Calculating sizes…") + " · \(item.lastPathComponent)",
                                                   fraction: Double(done) / Double(count), cancel: { token.cancel() })
                }
                guard let measured = FolderSize.measure(item, cancel: token) else { break }
                done += 1
                total.logical += measured.logical
                total.onDisk += measured.onDisk
                DispatchQueue.main.async {
                    guard let self, self.url == folder else { return }
                    self.sizeCache[item] = measured.logical
                    self.items = Self.sorted(self.items.map { $0.url == item ? $0.withSize(measured.logical) : $0 },
                                             by: self.sortKey, ascending: self.ascending, grouping: self.effectiveGroup)
                }
            }
            let cancelled = token.isCancelled
            DispatchQueue.main.async {
                guard let self, self.sizeGeneration == generation else { return }
                self.progress = nil
                guard self.url == folder else { return }
                let bytes = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
                if cancelled {
                    self.flash(tr("Cancelled after %d of %d items", done, count))
                } else {
                    self.flash(trCount("%d folders", done) + " · " + bytes(total.logical) + " · " + tr("on disk: %@", bytes(total.onDisk)), seconds: 15)
                }
            }
        }
    }

    func setShowAsIcons(_ icons: Bool, remember: Bool = true) {
        if remember {
            Settings.showAsIcons = icons
            ViewModeStore.shared.set(icons, for: url)          // this folder shows this way from now on
            objectWillChange.send()
        }
        guard icons != showAsIcons else { return }
        viewChangedByNavigation = false
        showAsIcons = icons
    }

    func setSort(_ key: SortKey, ascending: Bool) {
        guard key != sortKey || ascending != self.ascending else { return }
        sortKey = key
        self.ascending = ascending
        if !isVirtual { userSort = (key, ascending) }
        items = Self.sorted(items, by: key, ascending: ascending, grouping: effectiveGroup)
    }

    // MARK: Listing

    /// The resource values to read; optional ones only while their column is shown.
    static func itemKeys(_ columns: [ListerColumn], grouping: GroupKey = .none) -> Set<URLResourceKey> {
        var keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey,
                                         .fileSizeKey, .contentModificationDateKey]
        if columns.contains(.created) || grouping.needsCreated { keys.insert(.creationDateKey) }
        if columns.contains(.kind) || grouping.needsKind { keys.insert(.localizedTypeDescriptionKey) }
        if columns.contains(.tags) || grouping.needsTags { keys.insert(.tagNamesKey) }
        if grouping == .added { keys.insert(.addedToDirectoryDateKey) }
        if grouping == .application { keys.insert(.contentTypeKey) }
        return keys
    }

    private func makeItem(for u: URL, keys: Set<URLResourceKey>, columns: [ListerColumn], grouping: GroupKey = .none) -> FileItem {
        let values = try? u.resourceValues(forKeys: keys)
        var isDirectory = values?.isDirectory ?? false
        if values?.isSymbolicLink == true {   // a link to a folder behaves like a folder
            let target = u.resolvingSymlinksInPath()
            isDirectory = (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        }
        var item = FileItem(
            url: u,
            name: u.lastPathComponent,
            isDirectory: isDirectory,
            isPackage: values?.isPackage ?? false,
            isHidden: values?.isHidden ?? u.lastPathComponent.hasPrefix("."),
            size: isDirectory ? sizeCache[u] : values?.fileSize.map(Int64.init),
            modified: values?.contentModificationDate
        )
        if columns.contains(.created) || grouping.needsCreated { item.created = values?.creationDate }
        if columns.contains(.kind) || grouping.needsKind { item.kind = values?.localizedTypeDescription }
        if columns.contains(.tags) || grouping.needsTags { item.tags = values?.tagNames ?? [] }
        switch grouping {
        case .added: item.added = values?.addedToDirectoryDate
        case .lastOpened: item.lastOpened = GroupingData.lastOpened(of: u)
        case .application: item.application = GroupingData.applicationName(for: u, type: values?.contentType, isDirectory: isDirectory && !item.isPackage)
        default: break
        }
        if columns.contains(.permissions) {
            item.permissions = ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber)?.intValue
        }
        if columns.contains(.comment) { item.comment = FinderMetadata.comment(of: u) }
        return item
    }

    private func list(_ directory: URL) throws -> [FileItem] {
        ArchiveBrowser.shared.populate(directory)       // inside an archive: its files appear as placeholders
        let columns = ColumnSettings.visible          // optional data is read only when its column is shown
        let grouping = Self.grouping(groupKey, for: directory)        // or when the files are grouped by it
        let keys = Self.itemKeys(columns, grouping: grouping)
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: showHidden ? [] : [.skipsHiddenFiles]
        )
        let listed: [FileItem] = urls.map { makeItem(for: $0, keys: keys, columns: columns, grouping: grouping) }
        guard !filter.isEmpty else { return listed }
        let patterns = NamePattern.parse(filter)
        return listed.filter { $0.isNavigable || NamePattern.matches($0.name, patterns: patterns) }
    }

    /// Folders come first (unless the setting is off); inside each group, or among everything, the chosen column decides.
    /// With a grouping the groups come first, in their own order (Today before Yesterday), and each is sorted inside.
    static func sorted(_ items: [FileItem], by key: SortKey, ascending: Bool, foldersFirst: Bool = Settings.foldersFirst,
                       grouping: GroupKey = .none) -> [FileItem] {
        let buckets: [GroupBucket]? = grouping == .none ? nil : items.map { Grouping.bucket(for: $0, by: grouping) }
        let ranking = items.indices.sorted { i, j in
            if let buckets, buckets[i] != buckets[j] { return buckets[i] < buckets[j] }
            let (a, b) = (items[i], items[j])
            if foldersFirst, a.isNavigable != b.isNavigable { return a.isNavigable }
            let order: ComparisonResult
            switch key {
            case .name:
                order = a.name.localizedStandardCompare(b.name)
            case .size, .bytes:
                order = compare(a.size ?? -1, b.size ?? -1)
            case .date:
                order = compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .created:
                order = compare(a.created ?? .distantPast, b.created ?? .distantPast)
            case .kind:
                order = (a.kind ?? "").localizedStandardCompare(b.kind ?? "")
            case .ext:
                order = a.url.pathExtension.lowercased().localizedStandardCompare(b.url.pathExtension.lowercased())
            case .permissions:
                order = compare(a.permissions ?? -1, b.permissions ?? -1)
            case .tags:
                order = a.tags.joined(separator: ",").localizedStandardCompare(b.tags.joined(separator: ","))
            case .comment:
                order = (a.comment ?? "").localizedStandardCompare(b.comment ?? "")
            case .folder:
                order = a.url.deletingLastPathComponent().path.localizedStandardCompare(b.url.deletingLastPathComponent().path)
            case .used:
                order = compare(a.used ?? -1, b.used ?? -1)
            case .free:
                order = compare(a.free ?? -1, b.free ?? -1)
            case .usage:
                order = compare(a.usedFraction ?? -1, b.usedFraction ?? -1)
            }
            if order == .orderedSame { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
        return ranking.map { items[$0] }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}
