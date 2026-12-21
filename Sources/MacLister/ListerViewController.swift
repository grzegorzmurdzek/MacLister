import AppKit
import SwiftUI
import Combine
import QuickLookUI

/// Root view of a lister: files dropped on any part of it that is not a folder row (path bar, button bar, status
/// line, the gap around the list) go into the lister's own folder, just like a drop on the empty part of the list.
final class ListerDropView: NSView {
    var dropOperation: (NSDraggingInfo) -> NSDragOperation = { _ in [] }
    var performDrop: (NSDraggingInfo) -> Bool = { _ in false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var onDragEnd: (() -> Void)?
    override func draggingExited(_ sender: NSDraggingInfo?) { onDragEnd?() }
    override func draggingEnded(_ sender: NSDraggingInfo) { onDragEnd?() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { dropOperation(sender) != [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { performDrop(sender) }
}

/// NSTableView that routes key presses (Space, Return, Backspace, ⌘↑ …) to a handler first.
final class ListerTableView: NSTableView, NSServicesMenuRequestor {
    var keyHandler: ((NSEvent) -> Bool)?
    /// The drag left the list or ended (spring-loaded folders stop waiting).
    var onDragEnd: (() -> Void)?
    /// Is this table row the header of a group? Headers are never selected.
    var isGroupHeader: (Int) -> Bool = { _ in false }

    override func selectRowIndexes(_ indexes: IndexSet, byExtendingSelection extend: Bool) {
        super.selectRowIndexes(indexes.filteredIndexSet { !isGroupHeader($0) }, byExtendingSelection: extend)
    }

    // Only through super when NSTableView has the method: on macOS 27 it has no draggingEnded, AppKit still calls it
    // when a drag ends (a ⌘-drag that moves files), and the call to super threw "unrecognized selector" and crashed.
    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragEnd?()
        if DragDestination.superHas(#selector(NSDraggingDestination.draggingExited(_:)), in: NSTableView.self) { super.draggingExited(sender) }
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        onDragEnd?()
        if DragDestination.superHas(#selector(NSDraggingDestination.draggingEnded(_:)), in: NSTableView.self) { super.draggingEnded(sender) }
    }
    /// The files a service (Services submenu) may work on: the local selection.
    var servicesURLs: () -> [URL] = { [] }

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        if returnType == nil, let sendType, FinderServices.sendTypes.contains(sendType), !servicesURLs().isEmpty { return self }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        FinderServices.write(servicesURLs(), to: pboard, types: types)
    }

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true { return }
        super.keyDown(with: event)
    }

    // MARK: Drag-select (Directory Opus style)

    /// Press on empty space of a row, or below the rows, and drag: every row between the press and the pointer is
    /// selected (only the vertical span counts, so nothing is drawn over the list).
    /// A press anywhere on a selected row drags the selected files. A press on a file name drags the file itself, unless "Drag-select from file names" is on and the file
    /// is not selected yet (a selected file is always dragged as a file).
    var lassoFromNames: () -> Bool = { Settings.dragSelectFromNames }

    /// Does a press at `point` (table coordinates) start a drag-selection?
    func startsLasso(at point: NSPoint) -> Bool {
        let row = self.row(at: point)
        guard row >= 0 else { return true }
        if selectedRowIndexes.contains(row) { return false }     // a selected row is dragged as files from anywhere in it
        guard let nameColumn = tableColumns.firstIndex(where: { $0.identifier.rawValue == "name" }),
              let cell = view(atColumn: nameColumn, row: row, makeIfNecessary: false) as? NSTableCellView,
              let icon = cell.imageView, let text = cell.textField else { return true }
        let font = text.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let textWidth = ceil((text.stringValue as NSString).size(withAttributes: [.font: font]).width)
        let textFrame = NSRect(x: text.frame.minX, y: text.frame.minY, width: min(textWidth + 4, text.frame.width), height: text.frame.height)
        let nameArea = icon.frame.union(textFrame)
        guard nameArea.contains(convert(point, to: cell)) else { return true }      // size, date … or blank part of the row
        return lassoFromNames() && !selectedRowIndexes.contains(row)
    }

    /// The rows a vertical span (table coordinates) touches.
    func rowsTouched(by rect: NSRect) -> IndexSet {
        let range = rows(in: NSRect(x: rect.minX, y: rect.minY, width: max(rect.width, 1), height: max(rect.height, 1)))
        return range.length > 0 ? IndexSet(integersIn: range.location..<(range.location + range.length)) : IndexSet()
    }

    /// Selection after dragging from `start` to `end`: replaces the selection, or adds to `base` with ⌘ / ⇧.
    func applyLasso(from start: NSPoint, to end: NSPoint, extending base: IndexSet?) {
        let rect = NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        let hit = rowsTouched(by: rect)
        selectRowIndexes(base.map { $0.union(hit) } ?? hit, byExtendingSelection: false)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard event.clickCount == 1, !event.modifierFlags.contains(.control), startsLasso(at: point) else {
            super.mouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        let extend = !event.modifierFlags.intersection([.command, .shift]).isEmpty
        let base = extend ? selectedRowIndexes : nil
        let clickedRow = row(at: point)
        var moved = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if !moved { select(clickAt: clickedRow, event: event) }
                break
            }
            let here = convert(next.locationInWindow, from: nil)
            if !moved, hypot(here.x - point.x, here.y - point.y) < 3 { continue }
            moved = true
            autoscroll(with: next)
            applyLasso(from: point, to: convert(next.locationInWindow, from: nil), extending: base)
        }
    }

    /// A plain click on the blank part of a row (the press did not turn into a drag).
    private func select(clickAt row: Int, event: NSEvent) {
        if row < 0 {
            if event.modifierFlags.intersection([.command, .shift]).isEmpty { deselectAll(nil) }
        } else if event.modifierFlags.contains(.command) {
            if selectedRowIndexes.contains(row) { deselectRow(row) } else { selectRowIndexes([row], byExtendingSelection: true) }
        } else if event.modifierFlags.contains(.shift), let anchor = selectedRowIndexes.first {
            selectRowIndexes(IndexSet(integersIn: min(anchor, row)...max(anchor, row)), byExtendingSelection: false)
        } else {
            selectRowIndexes([row], byExtendingSelection: false)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘-combinations normally never reach keyDown; give the handler a chance first.
        if window?.firstResponder === self, event.modifierFlags.contains(.command), keyHandler?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Content of a lister window: path bar (SwiftUI) / file table (AppKit) / button bar (SwiftUI).
final class ListerViewController: NSViewController {
    let model: ListerModel
    let tableView = ListerTableView()
    /// The same rows as icons (see ListerViewController+Icons); one of the two is shown, see model.showAsIcons.
    let collectionView = ListerCollectionView()
    let tableScroll = NSScrollView()
    let iconScroll = NSScrollView()
    var rows: [FileItem] = []
    /// The runs of rows that have a header above them while the files are grouped (see ListerViewController+Groups).
    var groups: [RowGroup] = []
    /// Grouped list: for each table row the index in `rows`, or -(group + 1) for a header. Empty when not grouped.
    var tableEntries: [Int] = []
    /// Grouped list: the table row of each of `rows`. Empty when not grouped.
    var itemTableRows: [Int] = []
    private var lastURL: URL?
    private var cancellables = Set<AnyCancellable>()
    private var layouts: [ButtonBarPosition: [NSLayoutConstraint]] = [:]
    private var currentPosition: ButtonBarPosition?
    /// True while columns are created or fitted by code, so only the user's own resizing gets remembered.
    private var isBuildingColumns = false
    var downloadGeneration = 0                      // the newest download to the cache owns the progress display
    var quickLookDownloadCancel: (() -> Void)?      // the download that feeds the open Quick Look panel
    private var columnsShowListLayout = false
    /// The name being edited in place (F2, Rename…): the item, its text field, and whether Esc or a reload ended it.
    var inlineRename: (item: FileItem, field: NSTextField, cancelled: Bool)?
    private var columnsShowDevices = false      // the Devices list has its own columns (Used, Free, Usage)
    private let columnMenu = NSMenu(title: "Columns")
    let treeController = FolderTreeController()
    var splitView: NSSplitView?
    fileprivate var didPlaceTree = false
    /// Anchor / cursor for Finder-like arrow navigation in icon view.
    var iconNavigationAnchor: Int?
    var iconNavigationCursor: Int?
    /// The extraction that feeds the open Quick Look panel; stopped when the selection moves on.
    var archiveQuickLookToken: CancelToken?
    /// Opens the folder under a dragged file after a moment (Settings: spring-loaded folders).
    let springLoader = SpringLoader()
    /// Is the directory tree beside the list? New listers start like the last one you set.
    var treeVisible = Settings.showFolderTree

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    /// The exact size, with the thousands separator of the language: 1 234 567.
    private static let bytesFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        return f
    }()

    /// Text shown in a column for an item.
    static func text(for column: ListerColumn, of item: FileItem) -> String {
        switch column {
        case .name: return item.name
        case .size: return item.size.map { sizeFormatter.string(fromByteCount: $0) } ?? "--"
        case .bytes: return item.size.map { bytesFormatter.string(from: NSNumber(value: $0)) ?? String($0) } ?? "--"
        case .date: return item.modified.map { DateText.string($0) } ?? "--"
        case .created: return item.created.map { DateText.string($0) } ?? "--"
        case .kind: return item.kind ?? (item.isDirectory ? tr("Folder") : "--")
        case .ext: return item.isDirectory && !item.isPackage ? "" : item.url.pathExtension.lowercased()
        case .permissions: return item.permissions.map(InfoText.permissionString) ?? "--"
        case .tags: return item.tags.joined(separator: ", ")
        case .comment: return item.comment ?? ""
        case .folder:
            return item.url.isFileURL ? PathText.short(item.url.deletingLastPathComponent().path) : (item.kind ?? "")
        case .used: return item.used.map { sizeFormatter.string(fromByteCount: $0) } ?? "--"
        case .free: return item.free.map { sizeFormatter.string(fromByteCount: $0) } ?? "--"
        case .usage: return item.usedFraction.map { "\(Int(($0 * 100).rounded()))%" } ?? ""
        }
    }

    init(model: ListerModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - View

    override func loadView() {
        let root = ListerDropView(frame: NSRect(x: 0, y: 0, width: 680, height: 440))
        root.dropOperation = { [weak self] in self?.dropOperation(for: $0, row: -1, operation: .above) ?? [] }
        root.performDrop = { [weak self] in self?.springLoader.cancel(); return self?.performDrop($0, row: -1, operation: .above) ?? false }
        root.onDragEnd = { [weak self] in self?.springLoader.cancel() }

        let pathBar = NSHostingView(rootView: PathBarView(model: model,
                                                          onToggleRole: { [weak self] in self?.toggleRole($0) },
                                                          onToggleRoleLock: { [weak self] in self?.toggleRoleLock($0) },
                                                          onConnect: { [weak self] in self?.connectChoice($0) },
                                                          onEditLabel: { [weak self] in self?.promptLabel() },
                                                          onToggleSync: { [weak self] in
                                                              guard let self, let c = self.windowController else { return }
                                                              ListerManager.shared.toggleSyncBrowsing(for: c)
                                                          },
                                                          onIconSize: { [weak self] in self?.setIconSize($0) }))
        let buttonBar = NSHostingView(rootView: ButtonBarView(model: model, store: .shared) { [weak self] in
            self?.perform($0)
        })
        let statusBar = NSHostingView(rootView: StatusBarView(model: model))
        // Fixed-height bars: don't let SwiftUI's ideal size drive the window size.
        pathBar.sizingOptions = []
        buttonBar.sizingOptions = []
        statusBar.sizingOptions = []

        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = true          // columns wider than the window scroll instead of being squeezed
        tableScroll.autohidesScrollers = true
        tableScroll.documentView = tableView
        configureTable()

        // the directory tree (optional) and the file list side by side
        configureTree()
        let scrollView = TreeSplitView()
        scrollView.isVertical = true
        scrollView.dividerStyle = .thin
        scrollView.delegate = self
        scrollView.addArrangedSubview(treeController.paneView)
        let listArea = NSView()                 // the list and the icons share this place, one of them is shown
        configureIcons()
        for scroll in [tableScroll, iconScroll] {
            scroll.frame = listArea.bounds
            scroll.autoresizingMask = [.width, .height]
            listArea.addSubview(scroll)
        }
        tableScroll.isHidden = model.showAsIcons
        iconScroll.isHidden = !model.showAsIcons
        scrollView.addArrangedSubview(listArea)
        scrollView.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        treeController.paneView.isHidden = !treeVisible
        splitView = scrollView

        for v in [pathBar, scrollView, buttonBar, statusBar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            pathBar.heightAnchor.constraint(equalToConstant: 48),
            buttonBar.heightAnchor.constraint(equalToConstant: 44),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 28),
        ])
        // The vertical stacking of the bars is switchable.
        layouts = [
            .abovePath: [
                buttonBar.topAnchor.constraint(equalTo: root.topAnchor),
                pathBar.topAnchor.constraint(equalTo: buttonBar.bottomAnchor),
                scrollView.topAnchor.constraint(equalTo: pathBar.bottomAnchor),
                scrollView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            ],
            .belowPath: [
                pathBar.topAnchor.constraint(equalTo: root.topAnchor),
                buttonBar.topAnchor.constraint(equalTo: pathBar.bottomAnchor),
                scrollView.topAnchor.constraint(equalTo: buttonBar.bottomAnchor),
                scrollView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            ],
            .bottom: [
                pathBar.topAnchor.constraint(equalTo: root.topAnchor),
                scrollView.topAnchor.constraint(equalTo: pathBar.bottomAnchor),
                buttonBar.topAnchor.constraint(equalTo: scrollView.bottomAnchor),
                buttonBar.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            ],
        ]
        view = root
        applyButtonBarPosition()
    }

    /// Restacks the bars when the button-bar position setting changes.
    private func applyButtonBarPosition() {
        let position = Settings.buttonBarPosition
        guard position != currentPosition else { return }
        if let old = currentPosition { NSLayoutConstraint.deactivate(layouts[old] ?? []) }
        NSLayoutConstraint.activate(layouts[position] ?? [])
        currentPosition = position
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.publisher(for: .columnsChanged)
            .sink { [weak self] _ in
                self?.rebuildColumns()
                self?.model.reload()
            }
            .store(in: &cancellables)
        // Remember the widths the user drags (Name is not stored: it takes the remaining space).
        NotificationCenter.default.publisher(for: NSTableView.columnDidResizeNotification, object: tableView)
            .sink { [weak self] note in
                guard let self, !self.isBuildingColumns, !self.isFittingName,
                      let tableColumn = note.userInfo?["NSTableColumn"] as? NSTableColumn,
                      let column = ListerColumn(rawValue: tableColumn.identifier.rawValue) else { return }
                if column == .name {
                    ColumnSettings.setNameWidth(tableColumn.width, devices: self.model.virtualPlace == .devices)      // dragged by the user
                } else {
                    ColumnSettings.setWidth(tableColumn.width, of: column)
                }
                self.fitNameColumn()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in self?.applyButtonBarPosition() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .iconPreviewsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if self?.iconMode == true { self?.reloadGrid() }
            }
            .store(in: &cancellables)
        // Combine's $items emits the *new* value before the property changes, so use the argument.
        model.$items
            .sink { [weak self] items in self?.apply(items) }
            .store(in: &cancellables)
        model.$url
            .receive(on: DispatchQueue.main)
            .sink { [weak self] url in
                guard self?.treeVisible == true else { return }
                self?.treeController.reveal(ArchiveBrowser.shared.treeFolder(for: url))
            }
            .store(in: &cancellables)
        model.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.treeVisible, let model = Optional(self.model) else { return }
                self.treeController.refresh(ArchiveBrowser.shared.treeFolder(for: model.url))
            }
            .store(in: &cancellables)
        model.$showAsIcons
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyViewMode() }
            .store(in: &cancellables)
        model.$showHidden
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hidden in
                guard let self else { return }
                self.treeController.showHidden = hidden
                if self.treeVisible { self.treeController.hiddenChanged(showing: ArchiveBrowser.shared.treeFolder(for: self.model.url)) }
            }
            .store(in: &cancellables)
        if treeVisible { treeController.reveal(ArchiveBrowser.shared.treeFolder(for: model.url)) }
    }

    private func configureTree() {
        treeController.showHidden = model.showHidden
        treeController.onSelect = { [weak self] url in
            guard let self, url.standardizedFileURL != self.model.url else { return }
            self.model.navigate(to: url)
        }
        treeController.onDrop = { [weak self] urls, folder, modifiers, sourceMask, windowPoint in
            guard let self else { return }
            let local = self.view.convert(windowPoint, from: nil)
            self.performResolvedDrop(urls: urls, into: folder, modifiers: modifiers, sourceMask: sourceMask, anchorView: self.view, anchorPoint: local)
        }
        treeController.onOpenInNewLister = { [weak self] url in
            guard let controller = self?.windowController else { return }
            ListerManager.shared.openFolder(url, inNewListerFrom: controller)
        }
        treeController.onOpenInNewTab = { [weak self] url in
            guard let controller = self?.windowController else { return }
            if Settings.listerTabs, !controller.isPane {
                ListerManager.shared.openFolder(url, inNewTabFrom: controller)
            } else {
                ListerManager.shared.openFolder(url, inNewListerFrom: controller)
            }
        }
        treeController.onHideTree = { [weak self] in self?.setTree(visible: false, remember: true) }
    }

    /// Shows or hides the directory tree (and remembers it for new listers).
    func toggleTree() { setTree(visible: !treeVisible, remember: true) }

    /// Shows or hides the tree; `remember`: new listers start the same way.
    func setTree(visible: Bool, remember: Bool) {
        treeVisible = visible
        if remember { Settings.showFolderTree = treeVisible }
        treeController.paneView.isHidden = !treeVisible
        splitView?.adjustSubviews()
        // the divider next to a hidden pane is not drawn any more, but its old pixels would stay on screen
        splitView?.needsDisplay = true
        splitView?.superview?.needsDisplay = true
        if treeVisible {
            treeController.showHidden = model.showHidden
            treeController.reveal(ArchiveBrowser.shared.treeFolder(for: model.url))
            splitView?.setPosition(Settings.folderTreeWidth, ofDividerAt: 0)
            didPlaceTree = true
        }
        flash(treeVisible ? tr("Folder tree shown") : tr("Folder tree hidden"))
    }

    var treeMenuTitle: String { treeVisible ? tr("Hide Folder Tree") : tr("Show Folder Tree") }

    /// Columns start with fixed widths; once the real width is known the Name column takes what is left,
    /// so the Modified column is not cut off in narrow windows.
    override func viewDidLayout() {
        super.viewDidLayout()
        if treeVisible, !didPlaceTree, let split = splitView, split.bounds.width > 300 {
            didPlaceTree = true
            split.setPosition(Settings.folderTreeWidth, ofDividerAt: 0)
        }
        fitNameColumn()
    }

    private var isFittingName = false

    /// The Name column has the width you dragged it to; without one it takes what the other columns leave (never below
    /// its minimum, and then the list scrolls sideways).
    private func fitNameColumn() {
        guard !isFittingName, let scroll = tableView.enclosingScrollView, scroll.contentSize.width > 0,
              let name = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name")) else { return }
        let devices = model.virtualPlace == .devices
        let wanted: CGFloat
        if let chosen = ColumnSettings.nameWidth(devices: devices) {
            wanted = max(name.minWidth, chosen)
        } else {
            let others = tableView.tableColumns.filter { $0 !== name }.map(\.width).reduce(0, +)
            let spacing = CGFloat(tableView.tableColumns.count) * tableView.intercellSpacing.width
            wanted = max(name.minWidth, (scroll.contentSize.width - others - spacing).rounded(.down))
        }
        guard abs(name.width - wanted) >= 1 else { return }
        isFittingName = true
        name.width = wanted
        isFittingName = false
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(listView)
    }

    /// (Re)creates the table columns from the visible-columns setting.
    /// The columns the user chose; lists such as Recents always get "Where", since their files come from everywhere.
    private var activeColumns: [ListerColumn] {
        var chosen = ColumnSettings.visible
        if model.isVirtual && !chosen.contains(.folder) { chosen.append(.folder) }
        if model.virtualPlace == .devices {          // how much room each disk has, right behind its capacity
            chosen.removeAll { $0 == .date || $0 == .created }        // a disk has no dates: the room goes to the names
            let at = (chosen.firstIndex(of: .size) ?? 0) + 1
            chosen.insert(contentsOf: ColumnSettings.deviceColumns, at: at)
        }
        return chosen
    }

    private func rebuildColumns() {
        columnsShowListLayout = model.isVirtual
        columnsShowDevices = model.virtualPlace == .devices
        isBuildingColumns = true
        defer { isBuildingColumns = false }
        for column in tableView.tableColumns { tableView.removeTableColumn(column) }
        for column in activeColumns {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tableColumn.title = column.title
            tableColumn.width = ColumnSettings.width(of: column)
            tableColumn.minWidth = column.minWidth
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            if column.rightAligned { tableColumn.headerCell.alignment = .right }
            tableView.addTableColumn(tableColumn)
        }
        tableView.sortDescriptors = [NSSortDescriptor(key: model.sortKey.rawValue, ascending: model.ascending)]
        tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name"))?.minWidth = ColumnSettings.nameMinWidth(devices: model.virtualPlace == .devices)
        if isViewLoaded { view.needsLayout = true }   // (`view` itself must not be touched inside loadView)
    }

    private func configureTable() {
        rebuildColumns()

        // Only the column you drag changes; Name takes what the others leave (fitNameColumn). AppKit's own autoresizing
        // squeezed every column to its minimum in a narrow window, and then nothing could be dragged any more.
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsMultipleSelection = true
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.style = .fullWidth
        tableView.rowHeight = 22
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.keyHandler = { [weak self] in self?.handleKey($0) ?? false }
        tableView.onDragEnd = { [weak self] in self?.springLoader.cancel() }

        // Right-click on the header chooses the columns.
        columnMenu.delegate = self
        tableView.headerView?.menu = columnMenu

        // Drag and drop: files can be dragged out of this table and dropped onto it (or onto a folder row).
        tableView.registerForDraggedTypes([.fileURL])
        tableView.setDraggingSourceOperationMask([.copy, .move, .link, .generic], forLocal: true)
        tableView.setDraggingSourceOperationMask([.copy, .move, .link, .generic], forLocal: false)
        tableView.draggingDestinationFeedbackStyle = .regular

        tableView.servicesURLs = { [weak self] in
            guard let self, !self.isRemote else { return [] }
            return self.selectedItems.map(\.url)
        }

        let contextMenu = NSMenu()
        contextMenu.delegate = self      // rebuilt on every right-click, see menuNeedsUpdate
        tableView.menu = contextMenu
    }

    // MARK: - Model → table

    private func apply(_ items: [FileItem]) {
        let sameFolder = lastURL == model.url
        let previouslySelected = Set(selectedItems.map(\.url))
        lastURL = model.url

        // the header arrow follows the model (a snapshot or leaving a list can change the sort order by itself)
        if tableView.sortDescriptors.first?.key != model.sortKey.rawValue || tableView.sortDescriptors.first?.ascending != model.ascending {
            tableView.sortDescriptors = [NSSortDescriptor(key: model.sortKey.rawValue, ascending: model.ascending)]
        }
        if model.isVirtual != columnsShowListLayout || (model.virtualPlace == .devices) != columnsShowDevices { rebuildColumns() }
        if inlineRename != nil { inlineRename?.cancelled = true }      // the cells are rebuilt: the name being typed is dropped
        rows = items
        updateGroups()
        tableView.reloadData()
        if iconMode { reloadGrid() }

        var toSelect = IndexSet()
        if let reveal = model.revealOnLoad, let i = rows.firstIndex(where: { $0.url == reveal }) {
            toSelect.insert(i)
        } else if sameFolder {
            for (i, item) in rows.enumerated() where previouslySelected.contains(item.url) { toSelect.insert(i) }
        }
        model.revealOnLoad = nil
        iconNavigationAnchor = toSelect.first
        iconNavigationCursor = toSelect.first
        selectRows(toSelect)
        if let first = toSelect.first {
            scrollRowToVisible(first)
        } else if !sameFolder {
            scrollRowToVisible(0)
        }
        syncSelectionToModel()
    }

    var selectedItems: [FileItem] {
        selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    }

    func syncSelectionToModel() {
        model.selectedURLs = selectedItems.map(\.url)
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
           panel.isVisible, panel.dataSource === self {
            if isRemote { refreshRemoteQuickLook() }
            else {
                let files = selectedItems.filter { !$0.isDirectory }.map(\.url)
                materialized(files, token: freshQuickLookToken()) { QLPreviewPanel.shared()?.reloadData() }
            }
        }
    }

    // MARK: - Opening

    @objc private func rowDoubleClicked() { handleDoubleClick(row: row(forTableRow: tableView.clickedRow) ?? -1) }

    func handleDoubleClick(row: Int) {
        let flags = NSEvent.modifierFlags
        activateRow(row, inNewLister: flags.contains(.shift),
                    inNewTab: flags.contains(.command) && Settings.listerTabs, option: flags.contains(.option))
    }

    /// A double-click on a row. With Shift a folder opens in a new lister instead (as in Directory Opus); with ⌘ in a
    /// new tab (as in Finder), while tabs are on. With ⌥ a file does what its filetype says for ⌥ + double-click.
    func activateRow(_ row: Int, inNewLister: Bool, inNewTab: Bool = false, option: Bool = false) {
        guard rows.indices.contains(row) else { return }   // header click
        let item = rows[row]
        if inNewLister, canOpenInNewLister(item) {
            openInNewLister(item)
        } else if inNewTab, canOpenInNewLister(item) {
            openInNewTab(item)
        } else {
            open(item, option: option)
        }
    }

    func open(_ item: FileItem, option: Bool = false) {
        if item.url.scheme == VirtualPlace.scheme { openSharedRow(item); return }
        if isRemote { openRemote(item); return }
        // a file inside an archive is taken out of it first
        if !item.isNavigable, ArchiveBrowser.shared.needsMaterialization([item.url]) {
            materialized([item.url]) { [weak self] in self?.open(item, option: option) }
            return
        }
        if item.isNavigable {
            model.navigate(to: item.url)
        } else if Settings.browseArchives, ArchiveExtractor.isBrowsable(item.url),
                  FiletypeStore.shared.rule(for: item.url).map({ $0.action == .extract }) ?? true {
            // An archive opens like a folder (read-only). The stock filetype rule for archives is "extract", so that rule
            // gives way; a rule that does something else (an app, a command) still wins.
            browseArchive(item.url)
        } else if let rule = FiletypeStore.shared.rule(for: item.url), runFiletype(rule, on: item, option: option) {
            return
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    private func openSelection() {
        let items = selectedItems
        if items.count == 1 { open(items[0]); return }
        // files inside an archive come out together (one pass, one question about the password), then each is opened
        let files = items.filter { !$0.isNavigable }.map(\.url)
        if ArchiveBrowser.shared.needsMaterialization(files) {
            materialized(files) { [weak self] in self?.openSelection() }
            return
        }
        for item in items {
            if item.isNavigable {
                ListerManager.shared.openLister(directory: item.url, anchor: .cascade(from: view.window))
            } else {
                open(item)
            }
        }
    }

    // MARK: - Keyboard

    func handleKey(_ event: NSEvent) -> Bool {
        // shortcuts the user assigned (Keyboard Shortcuts…) win over everything below
        if let action = ShortcutStore.shared.action(for: event) {
            perform(ListerButton(title: action.title, symbol: nil, action: action))
            return true
        }
        // Arrow and function keys always carry .function / .numericPad; they are not real modifiers.
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad])
        let plain = mods.isEmpty
        let command = mods == .command

        // Directory Opus habit: + and - select / deselect by pattern, * inverts the selection.
        if mods.subtracting(.shift).isEmpty, let typed = event.characters {
            switch typed {
            case "+": promptPattern(select: true); return true
            case "-": promptPattern(select: false); return true
            case "*": invertSelection(); return true
            default: break
            }
        }

        switch event.keyCode {
        case 18 where command:                    // ⌘1 → icons
            model.setShowAsIcons(true)
        case 19 where command:                    // ⌘2 → list
            model.setShowAsIcons(false)
        case 49 where plain:                      // Space → Quick Look
            toggleQuickLook()
        case 36 where plain, 76 where plain:      // Return / Enter → rename (Mac native) or open (Windows)
            if Settings.navigationKeyMode == .macNative { renameSelection() } else { openSelection() }
        case 48 where plain:                      // Tab → next lister
            ListerManager.shared.focusNeighbour(of: windowController, forward: true)
        case 48 where mods == .shift:             // ⇧Tab → previous lister
            ListerManager.shared.focusNeighbour(of: windowController, forward: false)
        case 48 where mods == .control:           // ⌃Tab → next tab
            selectNeighbourTab(forward: true)
        case 48 where mods == [.control, .shift]: // ⌃⇧Tab → previous tab
            selectNeighbourTab(forward: false)
        case 30 where mods == [.command, .shift]: // ⇧⌘] → next tab
            selectNeighbourTab(forward: true)
        case 33 where mods == [.command, .shift]: // ⇧⌘[ → previous tab
            selectNeighbourTab(forward: false)
        case 17 where command:                    // ⌘T → new tab
            newTab()
        case 8 where command:                     // ⌘C → copy the files to the pasteboard
            copyFilesToPasteboard()
        case 7 where command:                     // ⌘X → cut (moves when pasted)
            copyFilesToPasteboard(cut: true)
        case 9 where command:                     // ⌘V → paste into this folder
            pasteFiles()
        case 6 where command:                     // ⌘Z → undo the last copy / move
            undoLastOperation()
        case 51 where plain:                      // Backspace → Parent (Windows mode only)
            guard Settings.navigationKeyMode == .windows else { return false }
            model.goParent()
        case 126 where command:                   // ⌘↑ → Parent
            model.goParent()
        case 125 where command:                   // ⌘↓ → open selection
            openSelection()
        case 123...126 where iconMode && (plain || mods == .shift):
            return handleIconArrowKey(event.keyCode, extendSelection: mods == .shift)
        case 51 where command:                    // ⌘⌫ → Trash
            perform(ListerButton(title: tr("Delete"), symbol: nil, action: .delete))
        case 37 where mods == [.command, .shift]: // ⌘⇧L → all listers to the front
            ListerManager.shared.bringAllToFront()
        case 5 where mods == [.command, .shift]:  // ⌘⇧G → Go to Folder / type a path (Finder)
            model.editingPath = true
        case 40 where command:                    // ⌘K → connect to a server
            connectToServer()
        case 37 where command:                    // ⌘L → type a path
            model.editingPath = true
        case 34 where command:                    // ⌘I → info
            showInfo()
        case 34 where mods == [.command, .option]: // ⌥⌘I → attributes
            promptAttributes()
        case 2 where command:                     // ⌘D → duplicate the selected files
            duplicateSelection()
        case 2 where mods == [.command, .option]: // ⌥⌘D → duplicate this lister
            duplicateLister()
        case 17 where mods == [.command, .option]: // ⌥⌘T → directory tree
            toggleTree()
        case 3 where mods == [.command, .shift]:  // ⇧⌘F → find
            promptFind()
        case 3 where command:                     // ⌘F → filter
            promptFilter()
        case 11 where command:                    // ⌘B → bookmark this folder
            addBookmark()
        case 120 where plain:                     // F2 → rename
            renameSelection()
        case 14 where command:                    // ⌘E → extract archives
            extractSelection()
        case 96 where mods == .shift:             // ⇧F5 → copy as (new names)
            startTransferAs(.copy)
        case 97 where mods == .shift:             // ⇧F6 → move as
            startTransferAs(.move)
        case 96 where plain:                      // F5 → copy to destination
            startTransfer(.copy)
        case 97 where plain:                      // F6 → move to destination
            startTransfer(.move)
        case 47 where mods == [.command, .shift]: // ⌘⇧. → hidden files
            model.toggleHidden()
        default:
            return false
        }
        return true
    }

    // MARK: - Quick Look

    func toggleQuickLook() {
        if isRemote { remoteQuickLook(); return }
        guard !selectedItems.isEmpty, let panel = QLPreviewPanel.shared() else {
            NSSound.beep()
            return
        }
        if QLPreviewPanel.sharedPreviewPanelExists(), panel.isVisible {
            panel.orderOut(nil)
        } else {
            // files inside an archive are taken out first, then the panel shows them
            let files = selectedItems.filter { !$0.isDirectory }.map(\.url)
            materialized(files, token: freshQuickLookToken()) { QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil) }
        }
    }

    // The window finds us through the responder chain (view → view controller → window).
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

// MARK: - Table

extension ListerViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count + groups.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { isHeaderTableRow(row) }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        isHeaderTableRow(row) ? GroupRowView() : nil
    }

    /// Group headers cannot be selected (a click on one, or a drag over it, selects nothing).
    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        groups.isEmpty ? proposed : proposed.filteredIndexSet { !isHeaderTableRow($0) }
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row tableRow: Int) -> NSView? {
        if let group = groupIndex(forTableRow: tableRow) {
            let header = tableView.makeView(withIdentifier: GroupHeaderView.identifier, owner: self) as? GroupHeaderView ?? GroupHeaderView(showsLine: false)
            header.identifier = GroupHeaderView.identifier
            header.show(groups[group])
            return header
        }
        guard let column, let row = self.row(forTableRow: tableRow), rows.indices.contains(row) else { return nil }
        let item = rows[row]
        switch column.identifier.rawValue {
        case "name":
            let cell = reusableCell("NameCell", in: tableView, make: makeNameCell)
            cell.imageView?.image = Self.icon(for: item)
            cell.textField?.stringValue = item.name
            cell.textField?.textColor = item.isHidden ? .secondaryLabelColor : .labelColor
            return cell
        default:
            guard let kind = ListerColumn(rawValue: column.identifier.rawValue) else { return nil }
            if kind == .usage {
                let cell = reusableCell("Cell-usage", in: tableView, make: makeUsageCell) as? UsageCell
                cell?.show(fraction: item.usedFraction, text: Self.text(for: .usage, of: item))
                return cell
            }
            let cell = reusableCell("Cell-\(kind.rawValue)", in: tableView) {
                self.makeTextCell($0, alignment: kind.rightAligned ? .right : .left)
            }
            // in the Devices list "Where" is where the disk is mounted, not the folder that holds it
            cell.textField?.stringValue = kind == .folder && model.virtualPlace == .devices ? PathText.short(item.url.path) : Self.text(for: kind, of: item)
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        syncSelectionToModel()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
              let sortKey = ListerModel.SortKey(rawValue: key) else { return }
        model.setSort(sortKey, ascending: descriptor.ascending)
    }

    /// Lets files be dragged out of the lister (Finder, Mail, other listers…).
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        self.row(forTableRow: row).flatMap { dragWriter(forRow: $0) }
    }

    func dragWriter(forRow row: Int) -> NSPasteboardWriting? {
        // files on a server cannot be dragged out yet (they would have to be downloaded first)
        guard rows.indices.contains(row), !isRemote else { return nil }
        let url = rows[row].url
        // a drag cannot wait: what is still inside an archive is taken out now (all selected rows in one pass, the first
        // time this is asked for), unless it is too much for that
        let dragged = selectedRowIndexes.contains(row) ? selectedItems.map(\.url) : [url]
        if ArchiveBrowser.shared.needsMaterialization(dragged) {
            if ArchiveBrowser.shared.pendingBytes(dragged) > 100_000_000 {
                flash(tr("This is too big to drag out of an archive: use Copy instead"))
                return nil
            }
            if let failure = ArchiveBrowser.shared.materializeNow(dragged) {
                flash(failure.message)
                return nil
            }
        }
        return url as NSURL
    }

    // MARK: Drop target

    /// Dropping on a folder row targets that folder; anywhere else targets the lister's own folder.
    func dropFolder(forRow row: Int, operation: NSTableView.DropOperation) -> URL {
        if operation == .on, rows.indices.contains(row), rows[row].isNavigable { return rows[row].url }
        return model.url
    }

    /// What a drop would do (and nothing when it cannot go here). `row` -1: not on a row.
    func dropOperation(for info: NSDraggingInfo, row: Int, operation: NSTableView.DropOperation) -> NSDragOperation {
        let urls = Self.droppedURLs(from: info.draggingPasteboard)
        guard !urls.isEmpty, !model.isVirtual, !model.isInArchive else { return [] }
        let folder = dropFolder(forRow: row, operation: operation)
        if RemoteURL.isRemote(folder) { return Self.remoteDragOperation(for: urls, modifiers: NSEvent.modifierFlags) }
        return Self.dragOperation(for: urls, into: folder, modifiers: NSEvent.modifierFlags,
                                  sourceMask: info.draggingSourceOperationMask)
    }

    func performDrop(_ info: NSDraggingInfo, row: Int, operation: NSTableView.DropOperation) -> Bool {
        let urls = Self.droppedURLs(from: info.draggingPasteboard)
        guard !model.isVirtual else { return false }
        let target = dropFolder(forRow: row, operation: operation)
        let localPoint = view.convert(info.draggingLocation, from: nil)
        return performResolvedDrop(urls: urls, into: target, modifiers: NSEvent.modifierFlags,
                                   sourceMask: info.draggingSourceOperationMask, anchorView: view, anchorPoint: localPoint)
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                   proposedRow tableRow: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let (row, dropOperation) = dropTarget(forTableRow: tableRow, operation: dropOperation)
        guard !Self.droppedURLs(from: info.draggingPasteboard).isEmpty, !model.isVirtual, !model.isInArchive else { springLoader.cancel(); return [] }
        // hold the files over a folder and it opens (whether or not they could be dropped into it)
        if dropOperation == .on, rows.indices.contains(row), rows[row].isNavigable {
            let folder = rows[row].url
            springLoader.hover(folder) { [weak self] in self?.model.navigate(to: folder) }
        } else {
            springLoader.cancel()
        }
        if self.dropFolder(forRow: row, operation: dropOperation) == model.url {
            tableView.setDropRow(-1, dropOperation: .on)        // highlight the whole table
        } else {
            tableView.setDropRow(self.tableRow(forRow: row), dropOperation: .on)       // highlight the folder row
        }
        return self.dropOperation(for: info, row: row, operation: dropOperation)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                   row tableRow: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        springLoader.cancel()
        let (row, operation) = dropTarget(forTableRow: tableRow, operation: dropOperation)
        return performDrop(info, row: row, operation: operation)
    }

    // Cell construction

    private func reusableCell(_ id: String, in tableView: NSTableView,
                              make: (NSUserInterfaceItemIdentifier) -> NSTableCellView) -> NSTableCellView {
        let identifier = NSUserInterfaceItemIdentifier(id)
        return tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? make(identifier)
    }

    private func makeNameCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        for v in [icon, text] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        cell.imageView = icon
        cell.textField = text
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func makeUsageCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = UsageCell()
        cell.identifier = identifier
        return cell
    }

    private func makeTextCell(_ identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let text = NSTextField(labelWithString: "")
        text.alignment = alignment
        text.textColor = .secondaryLabelColor
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

// MARK: - Quick Look data

extension ListerViewController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { quickLookURLs.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let urls = quickLookURLs
        return urls.indices.contains(index) ? urls[index] as NSURL : nil
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.keyCode {
        case 125, 126, 123, 124:        // arrows: move the table selection while the panel is key
            listView.keyDown(with: event)
            return true
        case 49:                        // Space closes the panel again
            panel.orderOut(nil)
            return true
        default:
            return false
        }
    }

    /// Source rect for the zoom animation.
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let url = item.previewItemURL,
              let row = rows.firstIndex(where: { $0.url == url }),
              let window = view.window, let rect = rowRectInWindow(row) else { return .zero }
        return window.convertToScreen(rect)
    }
}

// MARK: - Button actions

extension ListerViewController {
    func perform(_ button: ListerButton) {
        switch button.action {
        case .newFolder:      promptNewFolder()
        case .terminalHere:   openTerminal()
        case .delete:         confirmTrash()
        case .parent:         model.goParent()
        case .back:           model.goBack()
        case .refresh:        model.reload()
        case .toggleHidden:   model.toggleHidden()
        case .open:           openSelection()
        case .newLister:      ListerManager.shared.openLister(directory: model.url, anchor: .cascade(from: view.window))
        case .revealInFinder: revealInFinder()
        case .shell:          runShell(button.command)
        case .copy:           startTransfer(.copy)
        case .move:           startTransfer(.move)
        case .copyAs:         startTransferAs(.copy)
        case .moveAs:         startTransferAs(.move)
        case .setSource:      toggleRole(.source)
        case .setDestination: toggleRole(.destination)
        case .swapSourceDestination: ListerManager.shared.swapRoles()
        case .extract:        extractSelection()
        case .separator:      break
        case .batchRename:    promptBatchRename()
        case .attributes:     promptAttributes()
        case .connectToServer: connectToServer()
        case .makeAlias:      makeLinks(symbolic: false)
        case .makeSymlink:    makeLinks(symbolic: true)
        case .selectByAttributes: promptSelectByAttributes()
        case .toggleRoleLock: if let c = windowController { ListerManager.shared.toggleRoleLock(for: c) }
        case .bringAllToFront: ListerManager.shared.bringAllToFront()
        case .duplicateLister: duplicateLister()
        case .nameLister:     promptLabel()
        case .showRecents:    model.navigate(to: VirtualPlace.recents.url)
        case .showShared:     model.navigate(to: VirtualPlace.shared.url)
        case .showDevices:    model.navigate(to: VirtualPlace.devices.url)
        case .goToFolder:     goToFolder(button.command)
        case .toggleIconView: model.setShowAsIcons(!model.showAsIcons)
        case .groupBy:        showGroupMenu()
        case .eject:          ejectSelection()
        case .rename:         renameSelection()
        case .undo:           undoLastOperation()
        case .showLog:        OperationLogWindow.show()
        case .nextLister:     ListerManager.shared.focusNeighbour(of: windowController, forward: true)
        case .gatherListers:  ListerManager.shared.gatherOnThisDesktop()
        case .previousLister: ListerManager.shared.focusNeighbour(of: windowController, forward: false)
        case .newTab:         newTab()
        case .nextTab:        selectNeighbourTab(forward: true)
        case .previousTab:    selectNeighbourTab(forward: false)
        case .moveTabToNewLister: if let c = windowController { ListerManager.shared.moveTabToNewLister(c) }
        case .mergeListers:   if let c = windowController { ListerManager.shared.mergeAllListers(into: c) }
        case .newTwoPanel:    ListerManager.shared.openDual(left: model.url, anchor: .cascade(from: view.window))
        case .joinTwoPanel:   if let c = windowController { ListerManager.shared.joinIntoTwoPanel(c) }
        case .splitTwoPanel:  splitTwoPanel()
        case .expandToTwoPanel: if let c = windowController { ListerManager.shared.expandToTwoPanel(c) }
        case .collapseToSinglePanel: collapseToSinglePanel()
        case .toggleSyncBrowsing: if let c = windowController { ListerManager.shared.toggleSyncBrowsing(for: c) }
        case .duplicateFile:  duplicateSelection()
        case .selectPattern:  promptPattern(select: true)
        case .deselectPattern: promptPattern(select: false)
        case .selectAll:      selectAllRows()
        case .selectNone:     selectNoRows()
        case .invertSelection: invertSelection()
        case .filter:         promptFilter()
        case .clearFilter:    model.setFilter("")
        case .calcSizes:      calculateFolderSizes()
        case .find:           promptFind()
        case .toggleTree:     toggleTree()
        case .snapshot:       snapshotFolder()
        case .forgetSnapshot: forgetSnapshot()
        case .newTextFile:    createTextFile()
        case .checksums:      showChecksums(for: model.selectedURLs)
        case .findDuplicates: promptDuplicates()
        case .flatView:       toggleFlatView()
        case .compare:        compareWithDestination()
        case .synchronize:    promptSynchronize()
        case .info:           showInfo()
        case .showInDestination: showInDestination()
        case .destinationHere: destinationHere()
        case .addBookmark:    addBookmark()
        }
    }

    // MARK: Source / destination

    func toggleRole(_ role: ListerRole) {
        guard let controller = windowController else { return }
        ListerManager.shared.toggleRole(role, for: controller)
    }

    /// ⌥-click / right-click on SRC or DST: the lister takes that role if it does not hold it yet, then the lock is
    /// toggled. A role locked on another lister (or this one holding the other role, locked) is left alone.
    func toggleRoleLock(_ role: ListerRole) {
        guard let controller = windowController else { return }
        let manager = ListerManager.shared
        if controller.model.role != role { manager.toggleRole(role, for: controller) }
        if controller.model.role == role { manager.toggleRoleLock(for: controller) }
    }

    /// Copy / Move: selection of the source lister → folder of the destination lister.
    /// The source is the lister marked SRC, or, if none is marked, the one whose button was pressed.
    func startTransfer(_ kind: TransferKind) {
        let manager = ListerManager.shared
        guard let destination = manager.destinationController else {
            model.errorMessage = tr("No destination lister: press DST in the lister that should receive the files")
            return
        }
        let sourceModel = manager.sourceController?.model ?? model
        let destinationModel = destination.model

        guard !destinationModel.isVirtual else {
            model.errorMessage = tr("Cannot copy or move into “%@”: choose a folder as the destination", destinationModel.displayName)
            return
        }
        guard sourceModel !== destinationModel else {
            model.errorMessage = tr("Source and destination are the same lister: mark another one as DST")
            return
        }
        let items = sourceModel.selectedURLs
        guard !items.isEmpty else {
            model.errorMessage = tr("Nothing selected in the source lister")
            return
        }
        guard items.allSatisfy({ $0.scheme != VirtualPlace.scheme }) else {
            model.errorMessage = tr("Servers and computers in the Shared list cannot be copied: open them first")
            return
        }
        guard ListerModel.comparisonKey(sourceModel.url) != ListerModel.comparisonKey(destinationModel.url) else {
            model.errorMessage = tr("Source and destination show the same folder")
            return
        }
        if kind == .move, refuseIfBusy(items) { return }
        if archiveBlocksTransfer(kind, items: items, destination: destinationModel.url) { return }
        model.errorMessage = nil

        if sourceModel.isRemote || destinationModel.isRemote {
            let sizes = Dictionary(sourceModel.items.compactMap { item in item.size.map { (item.url, $0) } }, uniquingKeysWith: { first, _ in first })
            beginRemoteTransfer(kind, items: items, into: destinationModel.url, showingIn: [sourceModel, destinationModel], knownSizes: sizes)
            return
        }
        beginTransfer(kind, items: items, into: destinationModel.url, showingIn: [sourceModel, destinationModel])
    }

    /// Extract: archives selected in the source lister → new sub-folders in the destination
    /// lister's folder (or beside the archives when no destination is set).
    func extractSelection() {
        if remoteUnavailable(tr("Extract")) { return }
        let manager = ListerManager.shared
        let sourceModel = manager.sourceController?.model ?? model
        let archives = sourceModel.selectedURLs.filter(ArchiveExtractor.isArchive)
        guard !archives.isEmpty else {
            model.errorMessage = sourceModel.selectedURLs.isEmpty
                ? tr("Nothing selected in the source lister")
                : tr("The selection contains no supported archive (zip, tar, tgz, 7z, rar, gz, bz2…)")
            return
        }
        extractArchives(archives, from: sourceModel)
    }

    /// Unpacks the given archives into sub-folders of the destination lister's folder, or of the
    /// folder of `sourceModel` when no destination is set.
    func extractArchives(_ archives: [URL], from sourceModel: ListerModel, into destinationFolder: URL? = nil) {
        let manager = ListerManager.shared
        // an archive inside an archive has to come out of the outer one first
        if ArchiveBrowser.shared.needsMaterialization(archives) {
            materialized(archives) { [weak self] in self?.extractArchives(archives, from: sourceModel, into: destinationFolder) }
            return
        }
        model.errorMessage = nil
        let targetModel = manager.destinationController?.model ?? sourceModel
        // Archives are unpacked with local tools into a local folder: not from or onto a server, nor into a list.
        if sourceModel.isRemote || (destinationFolder == nil && targetModel.isRemote) {
            flash(tr("Not available on a server yet: %@", tr("Extract")))
            return
        }
        if destinationFolder == nil, let place = targetModel.virtualPlace {
            flash(tr("%@ is not available in “%@”: open a folder first", tr("Extract"), place.title))
            return
        }
        if destinationFolder.map({ ArchiveBrowser.shared.location(of: $0) != nil }) ?? (ArchiveBrowser.shared.location(of: targetModel.url) != nil) {
            flash(tr("“%@” is not available inside an archive: it is read-only. Copy the files out first.", tr("Extract")))
            return
        }
        let target = destinationFolder ?? targetModel.url
        let message = archives.count == 1 ? tr("Extracting 1 archive…") : trCount("Extracting %d archives…", archives.count)

        let job = ExtractJob(archives: archives, into: target)
        let verb = tr("Extracting")
        let cancel: () -> Void = { [weak job] in job?.cancel() }
        let monitor = TransferMonitor(title: verb, from: Self.placeName(archives.first?.deletingLastPathComponent()), to: Self.placeName(target))
        monitor.onCancel = cancel
        monitor.onPause = { [weak job] in job?.pause() }
        monitor.onResume = { [weak job] in job?.resume() }
        // Each lister says where the other end is: the destination shows which lister and folder the archives
        // come from, the source shows where they go.
        let sameLister = sourceModel === targetModel
        let fromText = sameLister ? nil : tr("from %@", Self.listerName(sourceModel))
        let toText = sameLister ? nil : tr("to %@", Self.listerName(targetModel))
        let place: (TransferProgress, String?) -> TransferStatus = { progress, peer in
            // the status line shows just the file name, so a deep path never pushes it out; the details window has the path
            var shown = progress
            shown.current = (progress.current as NSString).lastPathComponent
            return TransferStatus(text: Self.progressText(verb: verb, progress: shown, speed: monitor.speed, paused: monitor.isPaused, peer: peer),
                           fraction: progress.bytesTotal > 0 || progress.itemsTotal > 0 ? progress.fraction : nil,
                           cancel: cancel, details: monitor)
        }
        job.onProgress = { progress in
            monitor.update(progress)
            sourceModel.progress = place(progress, toText)
            targetModel.progress = place(progress, fromText)
        }
        for (m, peer) in [(sourceModel, toText), (targetModel, fromText)] {
            m.statusMessage = nil
            m.progress = TransferStatus(text: [message, peer].compactMap { $0 }.joined(separator: " · "), fraction: nil, cancel: cancel, details: monitor)
        }

        job.start { [weak self] result in
            monitor.finish(result.cancelled ? .cancelled : (result.failures.isEmpty ? .finished : .failed))
            sourceModel.progress = nil
            targetModel.progress = nil
            var selection: [ObjectIdentifier: URL] = [:]
            if let first = result.outputs.first {
                let shown = manager.destinationController ?? manager.sourceController
                if let shown { selection[ObjectIdentifier(shown)] = first }
            }
            manager.reloadListers(showing: [target, sourceModel.url], selecting: selection)
            guard let self else { return }
            if !result.failures.isEmpty { self.model.errorMessage = result.failures.joined(separator: "; ") }
            if let incomplete = result.incomplete {
                self.askAboutIncompleteExtraction(incomplete) {
                    manager.reloadListers(showing: [target, sourceModel.url])
                }
            } else if result.cancelled {
                self.flash(tr("Extraction cancelled"))
            }
        }
    }

    private func openTerminal() {
        if remoteUnavailable(tr("Terminal Here")) { return }
        if refuseInList(tr("Terminal Here")) { return }
        let configuration = NSWorkspace.OpenConfiguration()
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Settings.terminalBundleID) else {
            model.errorMessage = tr("Terminal app not found (%@): choose another under the menu-bar icon → Terminal App", Settings.terminalBundleID)
            return
        }
        // Handing a folder to a terminal app opens a new window/tab already cd'd there.
        NSWorkspace.shared.open([model.url], withApplicationAt: app, configuration: configuration) { [weak model] _, error in
            if let error { DispatchQueue.main.async { model?.errorMessage = error.localizedDescription } }
        }
    }

    private func revealInFinder() {
        if remoteUnavailable(tr("Reveal in Finder")) { return }
        let urls = model.selectedURLs
        if urls.isEmpty {
            NSWorkspace.shared.open(model.url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    private func promptNewFolder() {
        if refuseInList(tr("New Folder")) { return }
        if refuseInArchive(tr("New Folder")) { return }
        guard let window = view.window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = uniqueName(tr("untitled folder"))

        let alert = NSAlert()
        alert.messageText = tr("New Folder")
        alert.informativeText = tr("Name of the new folder in “%@”:", model.url.lastPathComponent)
        alert.accessoryView = field
        alert.addButton(withTitle: tr("Create"))
        alert.addButton(withTitle: tr("Cancel"))
        alert.window.initialFirstResponder = field

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains("/"), !name.contains(":") else {
                self.model.errorMessage = tr("Invalid folder name")
                return
            }
            if self.isRemote { self.remoteMakeDirectory(name); return }
            let target = self.model.url.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                self.model.reload(selecting: target)
            } catch {
                self.model.errorMessage = error.localizedDescription
            }
        }
        // Select the whole default name so typing replaces it.
        field.selectText(nil)
    }

    /// New Text File: an empty "untitled.txt" in this folder, selected, and opened in the text editor of the settings.
    func createTextFile() {
        if remoteUnavailable(tr("New Text File")) { return }
        if refuseInList(tr("New Text File")) { return }
        if refuseInArchive(tr("New Text File")) { return }
        guard let target = makeTextFile() else {
            model.errorMessage = tr("Cannot create a file in “%@”", model.url.lastPathComponent)
            return
        }
        model.reload(selecting: target)
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Settings.textEditorBundleID) {
            NSWorkspace.shared.open([target], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { [weak model] _, error in
                if let error { DispatchQueue.main.async { model?.errorMessage = error.localizedDescription } }
            }
        } else {
            NSWorkspace.shared.open(target)         // the chosen editor is gone: the system's choice for .txt
            flash(tr("Text editor not found (%@): opened with the default app. Choose another in Settings.", Settings.textEditorBundleID))
        }
    }

    /// An empty "untitled.txt" (or "untitled 2.txt" …) in this folder; an existing file is never overwritten.
    func makeTextFile() -> URL? {
        let stem = uniqueName(tr("untitled"), extension: "txt")
        let target = model.url.appendingPathComponent(stem + ".txt")
        do {
            try Data().write(to: target, options: .withoutOverwriting)
            return target
        } catch {
            return nil
        }
    }

    /// `base`, or "base 2", "base 3" … the first name that is free; with an extension the full name is checked.
    private func uniqueName(_ base: String, extension ext: String = "") -> String {
        func taken(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: model.url.appendingPathComponent(ext.isEmpty ? name : name + "." + ext).path)
        }
        var candidate = base
        var n = 2
        while taken(candidate) {
            candidate = "\(base) \(n)"
            n += 1
        }
        return candidate
    }

    private static func isNetworkVolume(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
    }

    private func confirmTrash() {
        if isRemote { confirmRemoteDelete(); return }
        if refuseInArchive(tr("Move to Trash")) { return }
        let urls = model.selectedURLs
        if refuseIfBusy(urls) { return }
        guard !urls.isEmpty, let window = view.window else { NSSound.beep(); return }

        let permanent = urls.contains { Self.isNetworkVolume($0) }
        let alert = NSAlert()
        alert.alertStyle = permanent ? .critical : .warning
        if permanent {
            alert.messageText = urls.count == 1
                ? tr("Delete “%@” permanently?", urls[0].lastPathComponent)
                : trCount("Delete %d items permanently?", urls.count)
            alert.informativeText = tr("Items on network shares are deleted immediately and cannot be undone.")
        } else {
            alert.messageText = urls.count == 1
                ? tr("Move “%@” to the Trash?", urls[0].lastPathComponent)
                : trCount("Move %d items to the Trash?", urls.count)
            alert.informativeText = tr("You can restore them from the Trash.")
        }
        let actionButton = alert.addButton(withTitle: permanent ? tr("Delete") : tr("Move to Trash"))
        actionButton.hasDestructiveAction = true
        actionButton.keyEquivalent = "\r"
        let cancel = alert.addButton(withTitle: tr("Cancel"))
        cancel.keyEquivalent = "\u{1b}"

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            var result = TransferResult()
            for url in urls {
                do {
                    if permanent {
                        try FileManager.default.removeItem(at: url)
                        result.done.append(url)
                    } else {
                        var landed: NSURL?
                        try FileManager.default.trashItem(at: url, resultingItemURL: &landed)
                        result.done.append(url)
                        if let landed { result.pairs.append(TransferPair(source: url, target: landed as URL)) }
                    }
                } catch { result.failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
            }
            let failures = result.failures
            OperationLog.shared.record(kind: .trash, items: urls, result: result,
                                       from: Self.placeName(urls.first?.deletingLastPathComponent()),
                                       to: permanent ? tr("Deleted permanently") : tr("Trash"))
            self.model.reload()
            if !failures.isEmpty { self.model.errorMessage = failures.joined(separator: "; ") }
        }
    }

    /// A Home / Desktop / Downloads button: the lister goes to the folder named in `path` (~ for the home folder).
    /// When `path` is nil or empty, path editing is activated.
    func goToFolder(_ path: String?) {
        guard let path, !path.trimmingCharacters(in: .whitespaces).isEmpty else {
            model.editingPath = true
            return
        }
        let typed = path.trimmingCharacters(in: .whitespaces)
        let expanded = (typed as NSString).expandingTildeInPath
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isFolder), isFolder.boolValue else {
            model.errorMessage = tr("Cannot find the folder “%@”", typed)
            return
        }
        model.navigate(to: URL(fileURLWithPath: expanded, isDirectory: true))
    }

    func runShell(_ command: String?) {
        if remoteUnavailable(tr("Shell commands")) { return }
        if refuseInList(tr("Shell commands")) { return }          // a list has no folder to run in
        guard let command, !command.isEmpty else {
            model.errorMessage = tr("Button has no \"command\"")
            return
        }
        // {f}, {F}, {o}, {O}, {d}, {s} … stand for the files and folders (see FiletypeCommand), as in a filetype
        if FiletypeCommand.hasCodes(command) { runFiletypeCommand(command, on: model.selectedURLs); return }
        runShellCommands([command], directory: model.url, selection: model.selectedURLs)
    }

    /// Runs the commands one after the other with /bin/zsh in `directory`. LISTER_DIR is that folder, LISTER_SELECTION
    /// the selected paths (newline separated).
    func runShellCommands(_ commands: [String], directory: URL, selection: [URL]) {
        let selected = selection.map(\.path).joined(separator: "\n")

        DispatchQueue.global(qos: .userInitiated).async { [weak model] in
            var failure: String?
            for command in commands {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-c", command]
                process.currentDirectoryURL = directory
                var environment = ProcessInfo.processInfo.environment
                environment["LISTER_DIR"] = directory.path
                environment["LISTER_SELECTION"] = selected
                process.environment = environment
                let errorPipe = Pipe()
                process.standardError = errorPipe
                process.standardOutput = FileHandle.nullDevice

                do {
                    try process.run()
                    let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if process.terminationStatus != 0 {
                        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        failure = "exit \(process.terminationStatus)" + (text.isEmpty ? "" : ": \(text)")
                    }
                } catch {
                    failure = error.localizedDescription
                }
                if failure != nil { break }
            }
            DispatchQueue.main.async {
                model?.reload()
                if let failure { model?.errorMessage = failure }
            }
        }
    }
}

// MARK: - Context menu (right click / ctrl-click)

/// Holds the closure of a context-menu item (NSMenuItem has no block API).
private final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

extension ListerViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === columnMenu { populateColumnMenu(menu); return }
        let row = clickedRowIndex
        if rows.indices.contains(row) {
            // Like Finder: right-clicking an unselected row selects just that row.
            if !selectedRowIndexes.contains(row) {
                selectRows([row])
            }
            populate(menu, selection: selectedItems)
        } else {
            populate(menu, selection: [])    // empty area: folder-level commands only
        }
    }

    private static var menuSymbolCache: [String: NSImage] = [:]

    private static func menuSymbol(_ name: String) -> NSImage? {
        if let cached = menuSymbolCache[name] { return cached }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        menuSymbolCache[name] = image
        return image
    }

    static func applyMenuImage(_ image: NSImage?, to item: NSMenuItem) {
        item.image = image
        if #available(macOS 27.0, *), image != nil {
            item.preferredImageVisibility = .visible
        }
    }

    /// Builds the menu for the given selection (internal so the self-test can inspect it).
    func populate(_ menu: NSMenu, selection items: [FileItem]) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        // the Devices list, and any folder that holds disks (/Volumes, the sidebar of a tree …): a disk is not a file
        if model.virtualPlace == .devices || (!items.isEmpty && !isRemote && items.allSatisfy { DeviceList.isVolume($0.url) }) {
            populateDevicesMenu(menu, selection: items)
            return
        }

        func make(_ title: String, symbol: String? = nil, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(contextMenuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuAction(run)
            if let symbol { Self.applyMenuImage(Self.menuSymbol(symbol), to: item) }
            return item
        }
        func add(_ title: String, symbol: String? = nil, to target: NSMenu? = nil, _ run: @escaping () -> Void) {
            (target ?? menu).addItem(make(title, symbol: symbol, run))
        }
        /// A submenu that rarely used commands live in; it only appears when it got an item.
        func submenu(_ title: String, symbol: String? = nil) -> NSMenu {
            let sub = NSMenu(title: title)
            sub.autoenablesItems = false
            return sub
        }
        func attach(_ sub: NSMenu, symbol: String? = nil) {
            guard sub.numberOfItems > 0 else { return }
            let parent = NSMenuItem(title: sub.title, action: nil, keyEquivalent: "")
            parent.submenu = sub
            if let symbol { Self.applyMenuImage(Self.menuSymbol(symbol), to: parent) }
            menu.addItem(parent)
        }
        func hiddenItem() -> NSMenuItem {
            let hidden = make(tr("Show Hidden Files"), symbol: model.showHidden ? "eye" : "eye.slash") { [weak self] in self?.model.toggleHidden() }
            hidden.state = model.showHidden ? .on : .off
            return hidden
        }
        func syncItem() -> NSMenuItem {
            let sync = make(tr("Synchronize Browsing"), symbol: "arrow.triangle.2.circlepath") { [weak self] in
                guard let self, let c = self.windowController else { return }
                ListerManager.shared.toggleSyncBrowsing(for: c)
            }
            sync.state = model.syncBrowsing ? .on : .off
            return sync
        }

        /// Commands about this lister, not about the selection.
        let lister = submenu(tr("This Lister"))

        if !items.isEmpty {
            let local = !isRemote
            let urls = items.map(\.url)

            // Open — like Finder: Open, Open With
            add(items.count == 1 ? tr("Open") : trCount("Open %d Items", items.count), symbol: "arrow.up.forward.app") { [weak self] in self?.openSelection() }
            if local { addOpenWith(to: menu, items: items) }
            if local, items.contains(where: { ArchiveExtractor.isArchive($0.url) }) {
                add(tr("Extract"), symbol: "archivebox") { [weak self] in self?.extractSelection() }
            }
            if local { addFiletypeEntries(to: menu, items: items) }
            menu.addItem(.separator())

            // Our own: copy / move to the destination lister
            if let destination = ListerManager.shared.destinationController, destination.model !== model {
                let name = destination.model.displayName
                add(tr("Copy to “%@”", name), symbol: "doc.on.doc") { [weak self] in self?.startTransfer(.copy) }
                add(tr("Move to “%@”", name), symbol: "arrowshape.turn.up.right") { [weak self] in self?.startTransfer(.move) }
                menu.addItem(.separator())
            }

            // Move to Trash (with its icon)
            let writable = !model.isInArchive
            if writable {
                addTrashItem(to: menu, title: local ? tr("Move to Trash") : tr("Delete from Server…")) { [weak self] in self?.confirmTrash() }
                menu.addItem(.separator())
            }

            // The everyday commands stay on top; the rest is in Details and Make.
            if local { add(tr("Info"), symbol: "info.circle") { [weak self] in self?.showInfo() } }
            if writable {
                if items.count == 1 {
                    add(tr("Rename…"), symbol: "pencil") { [weak self] in self?.promptRename(items[0]) }
                } else if local {
                    add(trCount("Rename %d Items…", items.count), symbol: "pencil") { [weak self] in self?.promptBatchRename() }
                }
            }
            add(tr("Quick Look"), symbol: "eye") { [weak self] in self?.toggleQuickLook() }
            if local {
                add(tr("Copy"), symbol: "doc.on.doc") { [weak self] in self?.copyFilesToPasteboard() }
                if writable { add(tr("Cut"), symbol: "scissors") { [weak self] in self?.copyFilesToPasteboard(cut: true) } }
            }
            if local, canPaste { add(tr("Paste"), symbol: "doc.on.clipboard") { [weak self] in self?.pasteFiles() } }
            add(tr("Copy Path"), symbol: "link") { [weak self] in self?.copyPaths(items.map(\.url)) }

            let details = submenu(tr("Details"))
            let make = submenu(tr("Make"))
            if local {
                if writable { add(tr("Attributes…"), symbol: "slider.horizontal.3", to: details) { [weak self] in self?.promptAttributes() } }
                if items.contains(where: { !$0.isDirectory }) {
                    add(tr("Checksums…"), symbol: "number", to: details) { [weak self] in self?.showChecksums(for: urls) }
                }
                if items.contains(where: \.isDirectory) {
                    add(items.count == 1 ? tr("Calculate Folder Size") : tr("Calculate Folder Sizes"), symbol: "internaldrive", to: details) { [weak self] in self?.calculateFolderSizes() }
                }
                if writable {
                    add(items.count == 1 ? tr("Compress “%@”", items[0].name) : trCount("Compress %d Items", items.count), symbol: "archivebox", to: make) { [weak self] in self?.compressSelection() }
                    add(tr("Duplicate"), symbol: "plus.square.on.square", to: make) { [weak self] in self?.duplicateSelection() }
                    add(tr("Make Alias"), symbol: "arrow.uturn.forward", to: make) { [weak self] in self?.makeLinks(symbolic: false) }
                    add(tr("Make Symbolic Link"), symbol: "link.circle", to: make) { [weak self] in self?.makeLinks(symbolic: true) }
                    make.addItem(.separator())
                }
                add(tr("Copy As…"), symbol: "doc.on.doc", to: make) { [weak self] in self?.startTransferAs(.copy) }
                if writable { add(tr("Move As…"), symbol: "arrowshape.turn.up.right", to: make) { [weak self] in self?.startTransferAs(.move) } }
            }
            if local {
                attach(details, symbol: "info.circle")
                attach(make, symbol: "plus.square.on.square")
            }
            menu.addItem(.separator())

            if local {
                // Share, tag colours (Tags… is in Details), Quick Actions and Services
                if writable {
                    addShareItem(to: menu, urls: urls)
                    addTagItems(to: menu, urls: urls, tagsMenu: details)
                    addQuickActions(to: menu, urls: urls)
                    addServicesItem(to: menu)
                    menu.addItem(.separator())
                }
            }

            if items.count == 1, items[0].isNavigable, local, !model.isInArchive {
                add(tr("Open in New Lister"), symbol: "macwindow.badge.plus") { [weak self] in self?.openFolderInNewLister() }
                if Settings.listerTabs { add(tr("Open in New Tab"), symbol: "plus.square.on.square") { [weak self] in self?.openFolderInNewTab() } }
            }
            if items.count == 1, items[0].isNavigable, let dst = ListerManager.shared.destinationController, dst.model !== model {
                add(tr("Open in Destination"), symbol: "arrow.right.square") { [weak self] in self?.showInDestination() }
            }
            if local, writable { add(tr("Reveal in Finder"), symbol: "magnifyingglass.circle") { [weak self] in self?.revealInFinder() } }
            menu.addItem(.separator())

            // Folder-level commands are one step further when files are selected.
            if writable { add(tr("New Folder…"), symbol: "folder.badge.plus", to: lister) { [weak self] in self?.promptNewFolder() } }
            if local, writable { add(tr("New Text File"), symbol: "doc.badge.plus", to: lister) { [weak self] in self?.createTextFile() } }
            if local { add(tr("Terminal Here"), symbol: "terminal", to: lister) { [weak self] in self?.openTerminal() } }
            lister.addItem(hiddenItem())
            add(tr("Refresh"), symbol: "arrow.clockwise", to: lister) { [weak self] in self?.model.reload() }
            lister.addItem(.separator())
        } else {
            // Nothing under the pointer: selecting, finding and the folder's own commands.
            let select = submenu(tr("Select"))
            add(tr("Select by Pattern…"), symbol: "text.magnifyingglass", to: select) { [weak self] in self?.promptPattern(select: true) }
            add(tr("Select by Attributes…"), symbol: "slider.horizontal.3", to: select) { [weak self] in self?.promptSelectByAttributes() }
            add(tr("Select All"), symbol: "checkmark.square", to: select) { [weak self] in self?.selectAllRows() }
            add(tr("Invert Selection"), symbol: "arrow.left.arrow.right", to: select) { [weak self] in self?.invertSelection() }
            attach(select, symbol: "checkmark.circle")
            add(tr("Filter…"), symbol: "line.3.horizontal.decrease.circle") { [weak self] in self?.promptFilter() }
            if !model.filter.isEmpty { add(tr("Clear Filter (%@)", model.filter), symbol: "xmark.circle") { [weak self] in self?.model.setFilter("") } }
            if !isRemote { add(tr("Find…"), symbol: "magnifyingglass") { [weak self] in self?.promptFind() } }
            if !isRemote { add(tr("Find Duplicates…"), symbol: "square.on.square") { [weak self] in self?.promptDuplicates() } }
            if !isRemote { add(flatViewMenuTitle, symbol: "list.bullet.indent") { [weak self] in self?.toggleFlatView() } }
            if !isRemote { add(tr("Calculate Folder Sizes"), symbol: "internaldrive") { [weak self] in self?.calculateFolderSizes() } }
            if ListerManager.shared.destinationController != nil {
                add(tr("Compare with Destination"), symbol: "arrow.left.arrow.right.circle") { [weak self] in self?.compareWithDestination() }
                if !isRemote { add(tr("Synchronize…"), symbol: "arrow.triangle.2.circlepath.circle") { [weak self] in self?.promptSynchronize() } }
            }
            menu.addItem(.separator())
            if !model.isInArchive { add(tr("New Folder…"), symbol: "folder.badge.plus") { [weak self] in self?.promptNewFolder() } }
            if canPaste { add(tr("Paste"), symbol: "doc.on.clipboard") { [weak self] in self?.pasteFiles() } }
            if !isRemote, !model.isInArchive { add(tr("New Text File"), symbol: "doc.badge.plus") { [weak self] in self?.createTextFile() } }
            if !isRemote { add(tr("Terminal Here"), symbol: "terminal") { [weak self] in self?.openTerminal() } }
            add(tr("Copy Folder Path"), symbol: "link") { [weak self] in self.map { $0.copyPaths([$0.model.url]) } }
            menu.addItem(hiddenItem())
            add(tr("Refresh"), symbol: "arrow.clockwise") { [weak self] in self?.model.reload() }
            menu.addItem(.separator())
        }

        if !model.isVirtual && !isRemote && !model.isInArchive {
            add(tr("Snapshot This Folder"), symbol: "camera", to: lister) { [weak self] in self?.snapshotFolder() }
            if hasSnapshot { add(tr("Forget Snapshot"), symbol: "trash.slash", to: lister) { [weak self] in self?.forgetSnapshot() } }
            add(tr("Add to Dock…"), symbol: "dock.rectangle", to: lister) { [weak self] in self?.addToDock() }
        }
        addViewMenu(to: lister, make: { title, run in make(title, symbol: nil, run) })         // inside This Lister: the first level of the menu stays short
        add(treeMenuTitle, symbol: "sidebar.left", to: lister) { [weak self] in self?.toggleTree() }
        lister.addItem(syncItem())
        add(tr("Duplicate Lister"), symbol: "macwindow.badge.plus", to: lister) { [weak self] in self?.duplicateLister() }
        if Settings.listerTabs { add(tr("New Tab"), symbol: "plus.square.on.square", to: lister) { [weak self] in self?.newTab() } }
        add(nameMenuTitle, symbol: "tag", to: lister) { [weak self] in self?.promptLabel() }
        add(tr("Add Bookmark"), symbol: "bookmark", to: lister) { [weak self] in self?.addBookmark() }
        attach(lister, symbol: "macwindow")
        // no trailing separator
        if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.numberOfItems - 1) }
    }

    @objc private func contextMenuItemChosen(_ sender: NSMenuItem) {
        (sender.representedObject as? MenuAction)?.run()
    }

    /// The menu of the Devices and Places list. Disks and the usual folders are not files: they cannot be trashed,
    /// renamed, compressed, copied or tagged, so what a file menu offers for those is left out. A disk can be
    /// unmounted (ejected); a folder keeps what is useful for folders.
    func populateDevicesMenu(_ menu: NSMenu, selection items: [FileItem]) {
        func add(_ title: String, symbol: String? = nil, to target: NSMenu? = nil, _ run: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(contextMenuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuAction(run)
            if let symbol { Self.applyMenuImage(Self.menuSymbol(symbol), to: item) }
            (target ?? menu).addItem(item)
        }
        if !items.isEmpty {
            let disks = items.filter { DeviceList.isVolume($0.url) }
            let places = items.filter { !DeviceList.isVolume($0.url) }
            add(items.count == 1 ? tr("Open") : trCount("Open %d Items", items.count)) { [weak self] in self?.openSelection() }
            if items.count == 1 {
                add(tr("Open in New Lister")) { [weak self] in self?.openFolderInNewLister() }
                if Settings.listerTabs { add(tr("Open in New Tab")) { [weak self] in self?.openFolderInNewTab() } }
                if let dst = ListerManager.shared.destinationController, dst.model !== model {
                    add(tr("Open in Destination")) { [weak self] in self?.showInDestination() }
                }
            }
            if items.count == 1, let disk = disks.first, DeviceList.canRename(disk.url) {
                add(tr("Rename…")) { [weak self] in self?.promptRename(disk) }
            }
            let ejectable = disks.filter { DeviceList.canEject($0.url) }
            if !ejectable.isEmpty {
                menu.addItem(.separator())
                let title = ejectable.count == 1 ? DeviceList.ejectTitle(for: ejectable[0].url, name: ejectable[0].name)
                                                 : tr("Eject %d Disks", ejectable.count)
                add(title, symbol: "eject") { [weak self] in self?.eject(ejectable.map(\.url)) }
            }
            menu.addItem(.separator())
            add(tr("Info")) { [weak self] in self?.showInfo() }
            add(tr("Reveal in Finder")) { [weak self] in self?.revealInFinder() }
            add(tr("Copy Path")) { [weak self] in self?.copyPaths(items.map(\.url)) }
            if !places.isEmpty, disks.isEmpty {
                add(items.count == 1 ? tr("Calculate Folder Size") : tr("Calculate Folder Sizes")) { [weak self] in self?.calculateFolderSizes() }
            }
            addFiletypeEntries(to: menu, items: items)          // entries of the Disk and Folder filetypes
            menu.addItem(.separator())
        } else {
            if !model.filter.isEmpty { add(tr("Clear Filter (%@)", model.filter)) { [weak self] in self?.model.setFilter("") } }
            add(tr("Filter…")) { [weak self] in self?.promptFilter() }
            add(tr("Refresh")) { [weak self] in self?.model.reload() }
            menu.addItem(.separator())
        }
        let lister = NSMenu(title: tr("This Lister"))
        lister.autoenablesItems = false
        if !items.isEmpty { add(tr("Refresh"), to: lister) { [weak self] in self?.model.reload() } }
        add(tr("Duplicate Lister"), to: lister) { [weak self] in self?.duplicateLister() }
        if Settings.listerTabs { add(tr("New Tab"), to: lister) { [weak self] in self?.newTab() } }
        add(nameMenuTitle, to: lister) { [weak self] in self?.promptLabel() }
        let parent = NSMenuItem(title: lister.title, action: nil, keyEquivalent: "")
        parent.submenu = lister
        Self.applyMenuImage(Self.menuSymbol("macwindow"), to: parent)
        menu.addItem(parent)
    }

    /// F2 and the Rename action: one item is renamed in its row, several go to Batch Rename.
    func renameSelection() {
        let items = selectedItems
        if items.count == 1 { promptRename(items[0]) } else if items.isEmpty { NSSound.beep() } else { promptBatchRename() }
    }

    /// The Eject action: the selected disks (the startup disk and ordinary folders are left out).
    func ejectSelection() {
        let disks = selectedItems.map(\.url).filter(DeviceList.canEject)
        if disks.isEmpty { flash(tr("Select a disk to eject")); return }
        eject(disks)
    }

    /// Unmounts and ejects disks (a disk image is detached, a network volume disconnected). A busy disk says why it stays.
    func eject(_ volumes: [URL]) {
        for volume in volumes {
            let name = FileManager.default.displayName(atPath: volume.path)
            model.statusMessage = tr("Ejecting “%@”…", name)
            DeviceList.eject(volume) { [weak self] error in
                guard let self else { return }
                self.model.statusMessage = nil
                if let error {
                    self.model.errorMessage = tr("Cannot eject “%@”: %@", name, error.localizedDescription)
                } else {
                    ListerManager.shared.leaveVolume(volume)
                    self.flash(tr("Ejected “%@”", name))
                }
            }
        }
    }

    private func copyPaths(_ urls: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.map(ListerModel.displayPath).joined(separator: "\n"), forType: .string)
    }

    // MARK: Rename

    /// Rename: the name turns into a text field in the row (Return renames, Esc cancels). A disk is renamed too, when
    /// the volume allows it. The old question in a sheet remains for an item whose row is not on screen.
    func promptRename(_ item: FileItem) {
        if item.url.scheme == VirtualPlace.scheme { NSSound.beep(); return }
        if model.virtualPlace == .devices {
            guard DeviceList.canRename(item.url) else { NSSound.beep(); return }
        } else {
            if refuseInArchive(tr("Rename")) { return }
            if refuseIfBusy([item.url]) { return }
        }
        if beginInlineRename(item) { return }
        if isRemote { promptRemoteRename(item); return }
        guard let window = view.window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = item.name

        let alert = NSAlert()
        alert.messageText = tr("Rename “%@”", item.name)
        alert.accessoryView = field
        alert.addButton(withTitle: tr("Rename"))
        alert.addButton(withTitle: tr("Cancel"))
        alert.window.initialFirstResponder = field

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.commitRename(item, to: field.stringValue)
        }
        field.selectText(nil)
    }

    /// Puts the name of the row into edit mode. False when the row is not there (scrolled away, filtered out).
    @discardableResult
    func beginInlineRename(_ item: FileItem) -> Bool {
        guard let row = rows.firstIndex(where: { $0.url == item.url }), let window = view.window else { return false }
        if inlineRename != nil { return false }
        scrollRowToVisible(row)
        guard let field = nameField(ofRow: row) else { return false }
        field.isEditable = true
        field.isSelectable = true
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.textColor = .labelColor
        field.stringValue = item.name
        field.delegate = self
        inlineRename = (item, field, false)
        guard window.makeFirstResponder(field) else { endInlineRename(restoring: item); return false }
        // like Finder: the name without its extension is selected
        let base = item.isDirectory ? item.name : (item.name as NSString).deletingPathExtension
        (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: (base.isEmpty ? item.name : base).utf16.count))
        return true
    }

    private func endInlineRename(restoring item: FileItem) {
        guard let edit = inlineRename else { return }
        inlineRename = nil
        edit.field.isEditable = false
        edit.field.isSelectable = false
        edit.field.drawsBackground = false
        edit.field.delegate = nil
        edit.field.stringValue = item.name
        view.window?.makeFirstResponder(listView)
    }

    /// Renames after the user typed a new name: a file or folder here, on a server, or a disk.
    func commitRename(_ item: FileItem, to newName: String) {
        if model.virtualPlace == .devices { renameVolume(item, to: newName); return }
        if isRemote { remoteRename(item, to: newName); return }
        if case .failure(let error) = rename(item, to: newName) { model.errorMessage = error.message }
    }

    /// A disk keeps its mount point in step with its name (/Volumes/Old becomes /Volumes/New); the list notices by itself.
    private func renameVolume(_ item: FileItem, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains(":") else { model.errorMessage = tr("Invalid name"); return }
        guard name != item.name else { return }
        var url = item.url
        var values = URLResourceValues()
        values.name = name
        do {
            try url.setResourceValues(values)
            flash(tr("Renamed “%@” to “%@”", item.name, name))
            model.reload()
        } catch {
            model.errorMessage = tr("Cannot rename “%@”: %@", item.name, error.localizedDescription)
        }
    }

    struct RenameError: Error { let message: String }

    /// Renames in place and reselects the item. Internal for the self-test.
    func rename(_ item: FileItem, to newName: String) -> Result<URL, RenameError> {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains(":") else {
            return .failure(RenameError(message: tr("Invalid name")))
        }
        guard name != item.name else { return .success(item.url) }
        let target = item.url.deletingLastPathComponent().appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            return .failure(RenameError(message: tr("“%@” already exists", name)))
        }
        do {
            try FileManager.default.moveItem(at: item.url, to: target)
            var selecting: [ObjectIdentifier: URL] = [:]
            if let controller = windowController { selecting[ObjectIdentifier(controller)] = target }
            ListerManager.shared.reloadListers(showing: [item.url.deletingLastPathComponent()], selecting: selecting)
            return .success(target)
        } catch {
            return .failure(RenameError(message: error.localizedDescription))
        }
    }
}

// MARK: - Title-bar menu (right-click on the window's title bar)

extension ListerViewController {
    /// Lister-level commands, like the lister menu of Directory Opus Magellan.
    /// The menu under a right-click on the title bar. About half of it is in submenus (View, Search, Source and
    /// Destination, Lister, All Listers) so it stays short; every command is still there.
    func makeTitleBarMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let manager = ListerManager.shared
        let controller = windowController

        /// A submenu whose items run closures; `build` receives the submenu and an item adder.
        func addSubmenu(_ title: String, symbol: String? = nil, to parent: NSMenu, _ build: (NSMenu, (String, Bool, @escaping () -> Void) -> Void) -> Void) {
            let sub = NSMenu(title: title)
            sub.autoenablesItems = false
            build(sub) { itemTitle, enabled, run in
                let item = NSMenuItem(title: itemTitle, action: #selector(self.contextMenuItemChosen(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = MenuAction(run)
                item.isEnabled = enabled
                sub.addItem(item)
            }
            let parentItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            parentItem.submenu = sub
            if let symbol { Self.applyMenuImage(Self.menuSymbol(symbol), to: parentItem) }
            parent.addItem(parentItem)
        }

        /// An empty submenu to fill with `add(…, to:)`; call `attach` when done.
        func submenu(_ title: String) -> NSMenu {
            let sub = NSMenu(title: title)
            sub.autoenablesItems = false
            return sub
        }
        func attach(_ sub: NSMenu, symbol: String? = nil) {
            let parentItem = NSMenuItem(title: sub.title, action: nil, keyEquivalent: "")
            parentItem.submenu = sub
            if let symbol { Self.applyMenuImage(Self.menuSymbol(symbol), to: parentItem) }
            menu.addItem(parentItem)
        }

        @discardableResult
        func add(_ title: String, symbol: String? = nil, to target: NSMenu? = nil, key: String = "", mask: NSEvent.ModifierFlags = [.command],
                 checked: Bool = false, enabled: Bool = true, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(contextMenuItemChosen(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = mask
            item.target = self
            item.representedObject = MenuAction(run)
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            if let symbol { Self.applyMenuImage(Self.menuSymbol(symbol), to: item) }
            (target ?? menu).addItem(item)
            return item
        }

        // moving around
        add(tr("Parent"), symbol: "arrow.up", enabled: model.canGoParent) { [weak self] in self?.model.goParent() }
        add(tr("Back"), symbol: "chevron.left", enabled: model.canGoBack) { [weak self] in self?.model.goBack() }
        add(tr("Refresh"), symbol: "arrow.clockwise") { [weak self] in self?.model.reload() }
        addSubmenu(tr("Bookmarks"), symbol: "bookmark", to: menu) { sub, addItem in
            let bookmarks = BookmarkStore.shared.paths
            if bookmarks.isEmpty { addItem(tr("No bookmarks"), false) { } }
            for path in bookmarks {
                addItem(PathText.short(path), true) { [weak self] in self?.model.navigate(to: BookmarkStore.url(forKey: path)) }
            }
            sub.addItem(.separator())
            addItem(tr("Add This Folder"), !BookmarkStore.shared.contains(model.url)) { [weak self] in self?.addBookmark() }
            addItem(tr("Remove This Folder"), BookmarkStore.shared.contains(model.url)) { [weak self] in
                guard let self else { return }
                BookmarkStore.shared.remove(BookmarkStore.key(for: self.model.url))
            }
        }
        addSubmenu(tr("Recent Folders"), symbol: "clock", to: menu) { sub, addItem in
            let recent = PathHistory.shared.recent
            if recent.isEmpty { addItem(tr("No recent folders"), false) { } }
            for path in recent {
                addItem(PathText.short(path), true) { [weak self] in self?.model.navigate(to: BookmarkStore.url(forKey: path)) }
            }
            if !recent.isEmpty {
                sub.addItem(.separator())
                addItem(tr("Clear Recent Folders…"), true) { HistoryClearing.confirmAndClear(.recentFolders) }
            }
        }

        // what the list shows, and looking for files
        let view = submenu(tr("View"))
        add(tr("Show Hidden Files"), symbol: model.showHidden ? "eye" : "eye.slash", to: view, checked: model.showHidden) { [weak self] in self?.model.toggleHidden() }
        add(model.filter.isEmpty ? tr("Filter…") : tr("Filter… (%@)", model.filter), symbol: "line.3.horizontal.decrease.circle", to: view, key: "f") { [weak self] in self?.promptFilter() }
        add(flatViewMenuTitle, symbol: "list.bullet.indent", to: view, enabled: !isRemote) { [weak self] in self?.toggleFlatView() }
        add(treeMenuTitle, symbol: "sidebar.left", to: view) { [weak self] in self?.toggleTree() }
        attach(view, symbol: "eye")
        let search = submenu(tr("Search"))
        add(tr("Find…"), symbol: "magnifyingglass", to: search, key: "f", mask: [.command, .shift]) { [weak self] in self?.promptFind() }
        add(tr("Find Duplicates…"), symbol: "square.on.square", to: search, enabled: !isRemote) { [weak self] in self?.promptDuplicates() }
        attach(search, symbol: "magnifyingglass")
        let roles = submenu(tr("Source and Destination"))
        add(tr("Set as Source"), symbol: "arrow.right.circle", to: roles, checked: model.role == .source) { [weak self] in self?.toggleRole(.source) }
        add(tr("Set as Destination"), symbol: "arrow.left.circle", to: roles, checked: model.role == .destination) { [weak self] in self?.toggleRole(.destination) }
        add(model.roleLocked ? tr("Unlock Role") : tr("Lock Role"), symbol: model.roleLocked ? "lock.open" : "lock", to: roles, enabled: model.role != .none) {
            if let controller { manager.toggleRoleLock(for: controller) }
        }
        add(tr("Swap Source and Destination"), symbol: "arrow.left.arrow.right", to: roles, enabled: manager.sourceController != nil || manager.destinationController != nil) {
            manager.swapRoles()
        }
        roles.addItem(.separator())
        add(tr("Synchronize Browsing"), symbol: "arrow.triangle.2.circlepath", to: roles, checked: model.syncBrowsing) { [weak self] in
            guard let self, let controller = self.windowController else { return }
            manager.toggleSyncBrowsing(for: controller)
        }
        attach(roles, symbol: "arrow.left.arrow.right.circle")
        menu.addItem(.separator())

        // history and tools
        add(OperationLog.shared.undoMenuTitle, symbol: "arrow.uturn.backward", key: "z", enabled: OperationLog.shared.lastUndoable != nil) { [weak self] in self?.undoLastOperation() }
        add(tr("Operation Log…"), symbol: "list.bullet.rectangle") { OperationLogWindow.show() }
        add(tr("Connect to Server…"), symbol: "network", key: "k") { [weak self] in self?.connectToServer() }
        if isRemote { add(tr("Disconnect from %@", RemoteURL.serverLabel(of: model.url)), symbol: "eject") { [weak self] in self?.disconnectCurrent() } }
        add(tr("Terminal Here"), symbol: "terminal", enabled: !isRemote) { [weak self] in self?.openTerminal() }
        menu.addItem(.separator())

        // this lister, and all of them
        let lister = submenu(tr("Lister"))
        add(tr("Duplicate Lister"), symbol: "macwindow.badge.plus", to: lister, key: "d", mask: [.command, .option]) { [weak self] in self?.duplicateLister() }
        add(nameMenuTitle, symbol: "tag", to: lister) { [weak self] in self?.promptLabel() }
        add(tr("Go to Folder…"), symbol: "folder", to: lister, key: "g", mask: [.command, .shift]) { [weak self] in self?.model.editingPath = true }
        add(tr("New Lister"), symbol: "plus.rectangle", to: lister) {
            manager.openLister(directory: Settings.startDirectory, anchor: .cascade(from: controller?.window))
        }
        add(tr("New Two-Panel Window"), symbol: "rectangle.split.2x1", to: lister, key: "n", mask: [.command, .option]) {
            manager.openDual(left: Settings.startDirectory, anchor: .cascade(from: controller?.window))
        }
        if controller?.isPane == true {
            add(tr("Split into Two Listers"), symbol: "rectangle.on.rectangle", to: lister) { [weak self] in self?.splitTwoPanel() }
            add(tr("Collapse to Single Lister (Keep SRC)"), symbol: "rectangle", to: lister) { [weak self] in self?.collapseToSinglePanel() }
        } else {
            add(tr("Expand into Two-Panel Window"), symbol: "rectangle.split.2x1", to: lister) { if let controller { manager.expandToTwoPanel(controller) } }
            // which lister it joins with: the usual partner (the destination of a source…) first, the others below
            let candidates = controller.map { manager.joinCandidates(for: $0) } ?? []
            let join = submenu(tr("Join into Two-Panel Window With"))
            if candidates.isEmpty { add(tr("No other listers"), to: join, enabled: false) { } }
            for (index, partner) in candidates.enumerated() {
                if index == 1 { join.addItem(.separator()) }
                add(partner.menuTitle, to: join) { if let controller { manager.joinIntoTwoPanel(controller, with: partner) } }
            }
            let joinItem = NSMenuItem(title: join.title, action: nil, keyEquivalent: "")
            Self.applyMenuImage(Self.menuSymbol("rectangle.split.2x1.fill"), to: joinItem)
            joinItem.submenu = join
            lister.addItem(joinItem)
        }
        add(tr("Lister Title…"), symbol: "textformat", to: lister) { TitleFormatWindow.show() }
        add(tr("Snapshot This Folder"), symbol: "camera", to: lister, enabled: !isRemote && !model.isVirtual && !model.isInArchive) { [weak self] in self?.snapshotFolder() }
        if hasSnapshot { add(tr("Forget Snapshot"), symbol: "trash.slash", to: lister) { [weak self] in self?.forgetSnapshot() } }
        add(tr("Add to Dock…"), symbol: "dock.rectangle", to: lister, enabled: canAddToDock) { [weak self] in self?.addToDock() }
        add(tr("Keyboard Shortcuts…"), symbol: "keyboard", to: lister) { ShortcutsWindowController.shared.show() }
        attach(lister, symbol: "macwindow")
        let tabCount = controller.map { manager.tabs(of: $0).count } ?? 1
        let isPane = controller?.isPane == true
        if Settings.listerTabs, !isPane {          // a two-panel window takes no tabs
            let tabs = submenu(tr("Tabs"))
            add(tr("New Tab"), symbol: "plus.square.on.square", to: tabs, key: "t") { [weak self] in self?.newTab() }
            add(model.label.isEmpty ? tr("Name This Tab…") : tr("Rename This Tab…"), symbol: "tag", to: tabs) { [weak self] in self?.promptLabel() }
            tabs.addItem(.separator())
            add(tr("Next Tab"), symbol: "chevron.right.square", to: tabs, key: "\t", mask: [.control], enabled: tabCount > 1) { [weak self] in self?.selectNeighbourTab(forward: true) }
            add(tr("Previous Tab"), symbol: "chevron.left.square", to: tabs, key: "\t", mask: [.control, .shift], enabled: tabCount > 1) { [weak self] in self?.selectNeighbourTab(forward: false) }
            tabs.addItem(.separator())
            add(tr("Move Tab to New Lister"), symbol: "macwindow.on.rectangle", to: tabs, enabled: tabCount > 1) {
                if let controller { manager.moveTabToNewLister(controller) }
            }
            add(tr("Merge All Listers into Tabs"), symbol: "square.stack", to: tabs, enabled: manager.openCount > tabCount) {
                if let controller { manager.mergeAllListers(into: controller) }
            }
            add(tr("Close Other Tabs"), symbol: "xmark.square", to: tabs, enabled: tabCount > 1) {
                if let controller { manager.closeOtherTabs(than: controller) }
            }
            attach(tabs, symbol: "rectangle.stack")
        }
        let all = submenu(tr("All Listers"))
        add(tr("Bring All Listers to Front"), symbol: "rectangle.on.rectangle", to: all, enabled: manager.openCount > 1) { manager.bringAllToFront() }
        add(tr("Move All Listers to This Desktop"), symbol: "macwindow.on.rectangle", to: all) { manager.gatherOnThisDesktop() }
        add(tr("Close All Listers"), symbol: "xmark.rectangle", to: all, enabled: manager.openCount > 1) { manager.closeAll() }
        all.addItem(.separator())
        add(tr("Save Layout"), symbol: "square.and.arrow.down", to: all) { LayoutStore.save(from: manager) }
        add(tr("Restore Layout"), symbol: "square.and.arrow.up", to: all) { LayoutStore.restore(into: manager) }
        all.addItem(.separator())
        let workspaces = submenu(tr("Workspaces"))
        WorkspaceActions.shared.populate(workspaces)
        let workspacesItem = NSMenuItem(title: workspaces.title, action: nil, keyEquivalent: "")
        Self.applyMenuImage(Self.menuSymbol("square.grid.2x2"), to: workspacesItem)
        workspacesItem.submenu = workspaces
        all.addItem(workspacesItem)
        attach(all, symbol: "rectangle.on.rectangle")
        let closeTitle = isPane ? tr("Close Two-Panel Window") : tabCount > 1 ? tr("Close Tab") : tr("Close Lister")
        add(closeTitle, symbol: "xmark.circle", key: "w") { [weak self] in self?.view.window?.performClose(nil) }
        return menu
    }
}

// MARK: - Open With

extension ListerViewController {
    /// "Open With" submenu: the applications that can open the first selected file, default first.
    fileprivate func addOpenWith(to menu: NSMenu, items: [FileItem]) {
        guard let first = items.first, !first.isNavigable else { return }
        let urls = items.filter { !$0.isNavigable }.map(\.url)
        let sub = NSMenu(title: tr("Open With"))
        sub.autoenablesItems = false

        func appItem(_ title: String, _ appURL: URL?, in submenu: NSMenu? = nil, _ run: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(contextMenuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuAction(run)
            if let appURL, let icon = NSWorkspace.shared.icon(forFile: appURL.path).copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                Self.applyMenuImage(icon, to: item)
            }
            (submenu ?? sub).addItem(item)
        }

        let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: first.url)
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: first.url)
        if let defaultApp { apps.removeAll { $0 == defaultApp }; apps.insert(defaultApp, at: 0) }
        func name(of app: URL) -> String { FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "") }
        for app in apps.prefix(15) {
            appItem(app == defaultApp ? tr("%@ (default)", name(of: app)) : name(of: app), app) { [weak self] in self?.open(urls, with: app) }
        }
        if !apps.isEmpty { sub.addItem(.separator()) }
        appItem(tr("Other…"), nil) { [weak self] in self?.chooseApplication(for: urls) }

        let parent = NSMenuItem(title: tr("Open With"), action: nil, keyEquivalent: "")
        parent.submenu = sub
        menu.addItem(parent)

        // Finder's "Change All…": the application becomes the system's choice for every file of this kind
        let always = NSMenu(title: tr("Always Open With"))
        always.autoenablesItems = false
        for app in apps.prefix(15) where app != defaultApp {
            appItem(name(of: app), app, in: always) { [weak self] in self?.makeDefault(app, for: first.url) }
        }
        if always.items.isEmpty == false { always.addItem(.separator()) }
        appItem(tr("Other…"), nil, in: always) { [weak self] in self?.chooseApplication(for: [first.url], alwaysFor: first.url) }
        let alwaysParent = NSMenuItem(title: tr("Always Open With"), action: nil, keyEquivalent: "")
        alwaysParent.submenu = always
        menu.addItem(alwaysParent)
    }

    /// The entries the user gave the filetype of these files (filetypes.json, "menu"), after Open With.
    fileprivate func addFiletypeEntries(to menu: NSMenu, items: [FileItem]) {
        guard model.virtualPlace == nil || model.virtualPlace == .devices else { return }
        if model.isInArchive, items.contains(where: { $0.isNavigable }) { return }       // folders inside an archive are not real folders
        let steps = FiletypeStore.shared.menuSteps(for: items.map(\.url))
        guard steps.contains(where: { $0.action != .separator }) else { return }

        // many entries go into a submenu named after the type, so that the menu stays short
        let entries = steps.filter { $0.action != .separator }.count
        let sub: NSMenu? = entries > 6 ? NSMenu(title: FiletypeStore.shared.rules(for: items[0].url).compactMap(\.name).first ?? tr("Filetype Actions")) : nil
        sub?.autoenablesItems = false
        let target = sub ?? menu

        menu.addItem(.separator())
        for step in steps {
            if step.action == .separator {
                if target.items.last?.isSeparatorItem == false { target.addItem(.separator()) }
                continue
            }
            let item = NSMenuItem(title: Self.title(of: step), action: #selector(contextMenuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuAction { [weak self] in
                guard let self else { return }
                if !self.runFiletypeStep(step, on: items) {      // "open", or "extract" on something that is no archive
                    let urls = items.map(\.url)
                    self.materialized(urls) { urls.forEach { NSWorkspace.shared.open($0) } }
                }
            }
            if step.action == .app, let spec = step.app, let app = Self.applicationURL(spec),
               let icon = NSWorkspace.shared.icon(forFile: app.path).copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                Self.applyMenuImage(icon, to: item)
            }
            target.addItem(item)
        }
        if target.items.last?.isSeparatorItem == true { target.removeItem(at: target.numberOfItems - 1) }
        if let sub {
            let parent = NSMenuItem(title: sub.title, action: nil, keyEquivalent: "")
            parent.submenu = sub
            menu.addItem(parent)
        }
    }

    /// The text of a menu entry: the one the user gave, else made from what it does.
    static func title(of step: FiletypeStep) -> String {
        if let title = step.title, !title.isEmpty { return title }
        switch step.action {
        case .open, .separator: return tr("Open")
        case .extract: return tr("Extract")
        case .quicklook: return tr("Quick Look")
        case .app:
            guard let spec = step.app, let app = applicationURL(spec) else { return step.app ?? tr("Open With") }
            return tr("Open in %@", FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: ""))
        case .shell: return step.command.map { String($0.prefix(32)) } ?? tr("Run Command")
        case .lister: return step.lister.flatMap(ListerAction.init(rawValue:))?.title ?? tr("Run Command")
        case .copy: return tr("Copy")
        case .move: return tr("Move")
        case .makeAlias: return tr("Make Alias")
        case .makeSymlink: return tr("Make Symbolic Link")
        case .ask: return tr("Show action menu")
        }
    }

    func open(_ urls: [URL], with app: URL) {
        materialized(urls) {
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Asks first, as Finder does, then makes `app` the application macOS opens files of this kind with (Open With,
    /// double-click in Finder and everywhere else, not only in MacLister).
    /// `completion`: whether the application was changed (false when the user said no, or the system refused).
    func makeDefault(_ app: URL, for file: URL, completion: ((Bool) -> Void)? = nil) {
        guard let window = view.window else { completion?(false); return }
        guard let type = (try? file.resourceValues(forKeys: [.contentTypeKey]))?.contentType else {
            model.errorMessage = tr("Cannot tell the kind of “%@”", file.lastPathComponent)
            completion?(false)
            return
        }
        let described = (try? file.resourceValues(forKeys: [.localizedTypeDescriptionKey]))?.localizedTypeDescription
        let kind = described ?? type.localizedDescription ?? type.identifier
        let appName = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        let alert = NSAlert()
        alert.messageText = tr("Always open “%@” files with %@?", kind, appName)
        alert.informativeText = tr("This changes the application for all files of this kind, in Finder and in every other application, not only in MacLister.")
        alert.addButton(withTitle: tr("Change All"))
        alert.addButton(withTitle: tr("Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { completion?(false); return }
            NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type) { error in
                DispatchQueue.main.async {
                    guard let self else { completion?(false); return }
                    if let error { self.model.errorMessage = tr("Cannot change the application: %@", error.localizedDescription) }
                    else { self.flash(tr("%@ now opens “%@” files", appName, kind)) }
                    completion?(error == nil)
                }
            }
        }
    }

    /// `alwaysFor`: the application chosen also becomes the default for the kind of that file (after the question).
    /// `completion` (with `alwaysFor`): the application that became the default, nil when none did.
    func chooseApplication(for urls: [URL], alwaysFor file: URL? = nil, completion: ((URL?) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.title = tr("Choose an Application")
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let app = panel.url else { completion?(nil); return }
            if let file { self?.makeDefault(app, for: file) { completion?($0 ? app : nil) } } else { self?.open(urls, with: app) }
        }
    }
}

// MARK: - Column chooser (header menu)

extension ListerViewController {
    fileprivate func populateColumnMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        // The ticks say what the table shows: a list always has Where, the Devices list has its disk columns.
        let shown = activeColumns
        for column in ListerColumn.allCases where column != .name && (!column.isForDevicesOnly || model.virtualPlace == .devices)
            && !(model.virtualPlace == .devices && (column == .date || column == .created)) {
            let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = column.rawValue
            item.state = shown.contains(column) ? .on : .off
            if column == .folder, model.isVirtual { item.action = nil }       // a list always shows where its items are
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let folders = NSMenuItem(title: tr("Folders Above Files"), action: #selector(toggleFoldersFirst), keyEquivalent: "")
        folders.target = self
        folders.state = Settings.foldersFirst ? .on : .off
        menu.addItem(folders)
        let relative = NSMenuItem(title: tr("Relative Dates (Today, Yesterday)"), action: #selector(toggleRelativeDates), keyEquivalent: "")
        relative.target = self
        relative.state = Settings.relativeDates ? .on : .off
        menu.addItem(relative)
        let reset = NSMenuItem(title: tr("Reset Columns"), action: #selector(resetColumns), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
    }

    @objc fileprivate func toggleColumn(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let column = ListerColumn(rawValue: raw) else { return }
        ColumnSettings.set(column, visible: sender.state != .on)
    }

    @objc fileprivate func resetColumns() { ColumnSettings.reset() }

    @objc fileprivate func toggleFoldersFirst() {
        Settings.foldersFirst.toggle()
        NotificationCenter.default.post(name: .columnsChanged, object: nil)
    }

    @objc fileprivate func toggleRelativeDates() {
        Settings.relativeDates.toggle()
        NotificationCenter.default.post(name: .columnsChanged, object: nil)
    }
}

extension ListerViewController: NSSplitViewDelegate {
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === treeController.paneView
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, 120)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, max(160, splitView.bounds.width - 300))
    }

    func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool { !treeVisible }

    /// The width you drag the divider to is the width of every tree from now on; dragging all the way left hides it.
    func splitViewDidResizeSubviews(_ notification: Notification) {
        // only when the divider itself is dragged, not when the window is resized
        guard treeVisible, didPlaceTree, view.window?.inLiveResize != true, NSApp.currentEvent?.type == .leftMouseDragged else { return }
        if splitView?.isSubviewCollapsed(treeController.paneView) == true {
            DispatchQueue.main.async { [weak self] in self?.setTree(visible: false, remember: true) }
            return
        }
        let width = treeController.paneView.frame.width
        if width >= 120 { Settings.folderTreeWidth = width }
    }
}

/// Tree and file list side by side. A hidden tree keeps its old frame, so the stock split view would still draw
/// the divider there (the list is translucent) — a stray vertical line. No tree, no divider.
final class TreeSplitView: NSSplitView {
    override var dividerColor: NSColor { .separatorColor }

    override func drawDivider(in rect: NSRect) {
        guard arrangedSubviews.first?.isHidden != true else { return }
        super.drawDivider(in: rect)
    }
}


// MARK: - Editing a name in the row

extension ListerViewController: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let edit = inlineRename, notification.object as? NSTextField === edit.field else { return }
        let movement = notification.userInfo?["NSTextMovement"] as? Int ?? NSOtherTextMovement
        let text = edit.field.stringValue
        let keep = !edit.cancelled && movement != NSCancelTextMovement
        endInlineRename(restoring: edit.item)
        if keep { commitRename(edit.item, to: text) }
    }

    /// Esc cancels (the field editor would otherwise only complete a word).
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), inlineRename?.field === control else { return false }
        inlineRename?.cancelled = true
        view.window?.makeFirstResponder(listView)
        return true
    }
}
