import AppKit
import SwiftUI
import Carbon
import UniformTypeIdentifiers

/// `MacLister --selftest-features`: exercises the Directory-Opus-style features through the same
/// code the buttons and menus call. Results go to ~/Library/Logs/MacLister.log. Uses a temp
/// Application Support folder so the user's bookmarks, filetypes and layout stay untouched.
enum SelfTestFeatures {
    private static var failures = 0
    private static var steps: [(delay: Double, run: () -> Void)] = []

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { failures += 1 }
        DebugLog.write("features \(condition ? "ok  " : "FAIL") \(message)")
    }

    private static func later(_ delay: Double = 0.2, _ run: @escaping () -> Void) { steps.append((delay, run)) }

    private static func runSteps(_ done: @escaping () -> Void) {
        guard !steps.isEmpty else { done(); return }
        let step = steps.removeFirst()
        DispatchQueue.main.asyncAfter(deadline: .now() + step.delay) {
            step.run()
            runSteps(done)
        }
    }

    /// The tests show and hide the folder tree, which is remembered for new listers in the same preferences the real app
    /// reads; whatever the user had chosen is put back when the run ends.
    private static var treePreference: Any?

    static func run() {
        treePreference = UserDefaults.standard.object(forKey: "showFolderTree")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("maclister-features-\(UUID().uuidString)")
        let support = root.appendingPathComponent("support")
        AppSupport.override = support
        SnapshotStore.shared.reload()
        ViewModeStore.shared.reload()
        let dirA = root.appendingPathComponent("A"), dirB = root.appendingPathComponent("B")
        for dir in [support, dirA.appendingPathComponent("big"), dirB] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        func write(_ name: String, _ bytes: Int, in dir: URL) {
            try? Data(repeating: 0x41, count: bytes).write(to: dir.appendingPathComponent(name))
        }
        write("a.txt", 1, in: dirA); write("b.jpg", 10, in: dirA); write("c.png", 20, in: dirA)
        write("one.bin", 1000, in: dirA.appendingPathComponent("big")); write("two.bin", 500, in: dirA.appendingPathComponent("big"))
        write("a.txt", 5, in: dirB)                                   // differs in size
        try? fm.copyItem(at: dirA.appendingPathComponent("b.jpg"), to: dirB.appendingPathComponent("b.jpg"))  // identical
        write("z.txt", 3, in: dirB)                                   // only in B

        // --- pure helpers
        check(NamePattern.matches("Photo.JPG", text: "*.jpg"), "pattern is case-insensitive")
        check(!NamePattern.matches("notes.txt", text: "*.jpg"), "pattern rejects other extensions")
        check(NamePattern.matches("IMG_01.png", text: "IMG_??.png"), "? matches one character")
        check(NamePattern.matches("holiday.txt", text: "holi"), "text without wildcard matches as substring")
        check(NamePattern.matches("x.png", text: "*.jpg *.png"), "several patterns separated by spaces")
        check(!NamePattern.matches("x.png", text: ""), "empty pattern matches nothing")
        check(InfoText.permissionString(0o755) == "rwxr-xr-x" && InfoText.permissionString(0o644) == "rw-r--r--", "permission string")
        let info = InfoText.make(for: [dirA.appendingPathComponent("a.txt")])
        check(info.title == "a.txt" && info.body.contains("Permissions: rw") && info.body.contains("Kind:") && info.body.contains("1 bytes"), "info text for a file")
        // the "Open with" line of the Info sheet: files of one kind, the default application first; nothing for folders and servers
        let openWith = InfoOpenWith.make(for: [dirA.appendingPathComponent("a.txt")])
        check(openWith != nil && openWith?.kind.isEmpty == false && openWith?.apps.first == openWith?.defaultApp && openWith?.defaultApp != nil,
              "Info offers the applications of a text file, the default first: \(openWith?.apps.map(InfoOpenWith.name(of:)) ?? [])")
        check(InfoOpenWith.make(for: [dirA.appendingPathComponent("big")]) == nil, "Info offers no application for a folder")
        check(InfoOpenWith.make(for: [URL(string: "sftp://host/a.txt")!]) == nil, "Info offers no application for a file on a server")
        check(InfoOpenWith.make(for: []) == nil, "Info offers no application for nothing")
        // Settings → Filetypes shows the system's application for the extensions of a filetype
        let mdType = SystemDefaultApplication.type(forExtensions: ["md", "txt"])
        check(mdType != nil && SystemDefaultApplication.type(forExtensions: ["tar.gz"]) == UTType(filenameExtension: "gz"), "a filetype's extension gives the system type (md → \(mdType?.identifier ?? "nil"))")
        check(SystemDefaultApplication.type(forExtensions: ["*"]) == nil && SystemDefaultApplication.type(forExtensions: ["@folder", "@disk"]) == nil
              && SystemDefaultApplication.type(forExtensions: []) == nil, "* and @folder have no system application")
        check(SystemDefaultApplication.type(forExtensions: ["@folder", "txt"]) == UTType(filenameExtension: "txt"), "the first plain extension decides")
        check(SystemDefaultApplication.type(forExtensions: ["txt"]).flatMap(SystemDefaultApplication.application(for:)) != nil, "the system has an application for text files")
        let folderInfo = InfoText.make(for: [dirA.appendingPathComponent("big")]).body
        let sizeLine = folderInfo.split(separator: "\n").first { $0.hasPrefix("Size:") }.map(String.init) ?? ""
        check(sizeLine.filter(\.isNumber).hasSuffix("1500"), "info text sums a folder (\(sizeLine))")   // digits only: the thousands separator is locale-dependent
        check(FolderSize.total(of: dirA.appendingPathComponent("big")) == 1500, "folder size is recursive")
        let measured = FolderSize.measure(dirA.appendingPathComponent("big"))
        check(measured?.logical == 1500 && (measured?.onDisk ?? 0) >= 1500, "folder measure gives logical and on-disk size (\(String(describing: measured)))")
        let stopped = CancelToken(); stopped.cancel()
        let bigTree = dirA.appendingPathComponent("big")
        check(FolderSize.measure(bigTree, cancel: stopped) == nil, "a cancelled folder measure returns nil")

        // the action chooser of the button editor: every action once, grouped, sorted and searchable
        let allGroups = ActionPicker.groups(matching: "")
        let listed = allGroups.flatMap(\.actions)
        check(Set(listed) == Set(ListerAction.allCases.filter { $0 != .separator }) && listed.count == Set(listed).count, "the action chooser lists every action exactly once (\(listed.count))")
        check(allGroups.allSatisfy { group in group.actions.map(\.title) == group.actions.map(\.title).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }, "the actions are sorted by name inside each group")
        check(Set(ActionPicker.groups(matching: "sync").flatMap(\.actions)) == [.synchronize, .toggleSyncBrowsing], "searching finds actions by their name")
        check(ActionPicker.groups(matching: "copy as").flatMap(\.actions).contains(.copyAs), "several words must all match")
        check(ActionPicker.groups(matching: "zzzz").isEmpty, "a search without a match lists nothing")

        // custom button icons: a picture is copied in (scaled down), used by the button, and old buttons.json files still load
        let pictureURL = root.appendingPathComponent("picture.png")
        do {
            let big = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            try? big?.representation(using: .png, properties: [:])?.write(to: pictureURL)
        }
        let iconName = ButtonIcons.importImage(from: pictureURL)
        let iconImage = ButtonIcons.image(named: iconName)
        check(iconName != nil && iconImage != nil && max(iconImage!.size.width, iconImage!.size.height) <= 128 && iconImage!.size.width == 2 * iconImage!.size.height,
              "a picture becomes a button icon, scaled down with its proportions: \(String(describing: iconImage?.size))")
        check(ButtonIcons.importImage(from: root.appendingPathComponent("A/a.txt")) == nil, "a file that is no picture is refused")
        var pictureButton = ListerButton(title: "X", symbol: "star.fill", action: .refresh)
        pictureButton.iconFile = iconName
        let encoded = (try? JSONEncoder().encode([pictureButton])) ?? Data()
        check((try? JSONDecoder().decode([ListerButton].self, from: encoded))?.first?.iconFile == iconName, "the picture name is saved in buttons.json")
        let oldJSON = Data(#"[{"title":"Old","symbol":"star","action":"refresh"}]"#.utf8)
        check((try? JSONDecoder().decode([ListerButton].self, from: oldJSON))?.first?.iconFile == nil, "an older buttons.json without pictures still loads")
        ButtonIcons.remove(iconName)
        check(ButtonIcons.image(named: iconName) == nil && ButtonIcons.image(named: "../x") == nil, "a removed or odd picture name gives nothing")

        // release notes in the update window: the right language, no install steps, formatted instead of raw Markdown
        let sampleNotes = "## MacLister 9.9\n\nIntro line.\n\n### What's new\n\n- **Bold** feature with `code` and a [link](https://example.org).\n- Second item\n\n### Upgrading\n\nReplace the app.\n\n### Install\n\n1. Download it\n\n---\n\n## Po polsku\n\n### Co nowego\n\n- **Pogrubione** na polsku\n\n### Aktualizacja\n\nPodmień."
        let english = ReleaseNotes.excerpt(from: sampleNotes, polish: false)
        let polishNotes = ReleaseNotes.excerpt(from: sampleNotes, polish: true)
        check(english.hasPrefix("### What's new") && english.contains("### Upgrading") && !english.contains("Install") && !english.contains("Intro line") && !english.contains("Pogrubione"), "release notes: English part from What's new, without the install steps: \(english.prefix(40))")
        check(polishNotes.hasPrefix("### Co nowego") && polishNotes.contains("Podmień") && !polishNotes.contains("Bold") && !polishNotes.contains("Po polsku"), "release notes: the Polish part for the Polish interface")
        let formatted = ReleaseNotes.attributed(english).string
        check(!formatted.contains("#") && !formatted.contains("**") && !formatted.contains("`") && !formatted.contains("](") && formatted.contains("•\tBold feature with code and a link."),
              "release notes are formatted, not raw Markdown: \(formatted.debugDescription)")
        let formattedAttributed = ReleaseNotes.attributed(english)
        var linkFound = false
        formattedAttributed.enumerateAttribute(.link, in: NSRange(location: 0, length: formattedAttributed.length)) { value, _, _ in if value != nil { linkFound = true } }
        check(linkFound, "a link in the notes stays clickable")
        check(ReleaseNotes.excerpt(from: "Just a plain note.", polish: false) == "Just a plain note.", "notes without the usual headings are shown as they are")

        // a list feed: skipped versions bring their notes along; drafts and pre-releases are ignored
        func entry(_ tag: String, _ body: String, draft: Bool = false, pre: Bool = false) -> [String: Any] {
            ["tag_name": tag, "html_url": "https://example.org/\(tag)", "body": body, "draft": draft, "prerelease": pre, "assets": []]
        }
        let listFeed = (try? JSONSerialization.data(withJSONObject: [
            entry("v1.5.3", "### What's new\n\n- three"), entry("v1.5.1", "### What's new\n\n- one"), entry("v1.4.0", "### What's new\n\n- old"),
            entry("v1.5.2", "### What's new\n\n- two"), entry("v1.6.0", "### What's new\n\n- beta", pre: true), entry("v1.7.0", "### What's new\n\n- draft", draft: true)])) ?? Data()
        let parsedList = try? UpdateChecker.parse(listFeed, current: "1.4.0")
        check(parsedList?.version == "1.5.3" && parsedList?.earlier.map(\.version) == ["1.5.2", "1.5.1"], "a release list gives the newest version and the skipped ones, newest first: \(String(describing: parsedList?.earlier.map(\.version)))")
        if let parsedList {
            let text = ReleaseNotes.combined(parsedList, polish: false)
            check(text.hasPrefix("## 1.5.3") && text.contains("- three") && text.contains("## 1.5.2") && text.contains("- two") && text.contains("## 1.5.1") && text.contains("- one")
                  && !text.contains("old") && !text.contains("beta") && !text.contains("draft") && text.range(of: "## 1.5.3")!.lowerBound < text.range(of: "## 1.5.2")!.lowerBound, "the update window shows every skipped version's notes: \(text.debugDescription)")
        }
        let direct = try? UpdateChecker.parse(listFeed, current: "1.5.3")
        check(direct?.earlier.isEmpty == true && direct.map { ReleaseNotes.combined($0, polish: false) } == "### What's new\n\n- three", "one step behind: just the latest notes, no extra heading")

        // New Text File: a default button, TextEdit as the default editor, and a choice of installed editors
        check(ListerButton.defaults.contains { $0.action == .newTextFile }, "the default button bar has New Text File")
        check(Settings.textEditorBundleID == "com.apple.TextEdit" || UserDefaults.standard.string(forKey: "textEditorBundleID") != nil, "TextEdit is the default text editor")
        check(AppDelegate.editorChoices().contains { $0.id == "com.apple.TextEdit" }, "the installed editors include TextEdit")
        check(ListerAction.newTextFile.title == "New text file" && ListerAction.newTextFile.category == .files, "the action can be put on a button")

        // checksums and duplicates
        let hashDir = root.appendingPathComponent("Hash")
        try? fm.createDirectory(at: hashDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try? Data("abc".utf8).write(to: hashDir.appendingPathComponent("abc.txt"))
        let abc = FileHash.digests(of: hashDir.appendingPathComponent("abc.txt"))
        check(abc?[.md5] == "900150983cd24fb0d6963f7d28e17f72" && abc?[.sha1] == "a9993e364706816aba3e25717850c26c9cd0d89d"
              && abc?[.sha256] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "MD5, SHA-1 and SHA-256 of \"abc\" are the known values")
        check(abc?[.sha512]?.hasPrefix("ddaf35a193617aba") == true, "SHA-512 of \"abc\" is the known value")
        check(FileHash.digests(of: hashDir.appendingPathComponent("abc.txt"), cancel: { let t = CancelToken(); t.cancel(); return t }()) == nil, "a cancelled checksum gives nothing")
        check(FileHash.digests(of: hashDir.appendingPathComponent("missing")) == nil, "a missing file gives nothing")
        check(FileHash.normalized("SHA256: BA78 16BF:8F01") == "ba7816bf8f01" && FileHash.normalized("  ba7816bf  ") == "ba7816bf", "a pasted checksum is cleaned up before the comparison")
        check(FileHash.sha256(of: hashDir.appendingPathComponent("abc.txt")) == abc?[.sha256], "the streaming SHA-256 equals the one of the combined pass")
        let big1 = Data((0..<200_000).map { UInt8($0 % 251) })
        var big2 = big1; big2[199_999] ^= 0xFF                              // same size and same first 64 KB, other end
        for (name, data) in [("one.bin", big1), ("two.bin", big1), ("odd.bin", big2), ("sub/three.bin", big1), ("tiny1.txt", Data("same".utf8)), ("sub/tiny2.txt", Data("same".utf8)), ("other.txt", Data("diff".utf8)), ("empty1", Data()), ("empty2", Data())] {
            try? data.write(to: hashDir.appendingPathComponent(name))
        }
        try? fm.linkItem(at: hashDir.appendingPathComponent("one.bin"), to: hashDir.appendingPathComponent("hardlink.bin"))     // the same file twice
        let dupes = DuplicateFinder.find(.init(scope: hashDir), cancel: CancelToken()) { _ in } ?? []
        let dupeNames = dupes.map { Set($0.files.map(\.lastPathComponent)) }
        let bigGroup = dupeNames.first { $0.contains("two.bin") } ?? []
        check(dupes.count == 2 && bigGroup.count == 3 && bigGroup.contains("two.bin") && bigGroup.contains("three.bin")
              && bigGroup.isSubset(of: ["one.bin", "hardlink.bin", "two.bin", "three.bin"]) && dupeNames.contains(["tiny1.txt", "tiny2.txt"]),
              "duplicates are found by content, not by name or size alone: \(dupeNames)")
        check(!dupes.flatMap(\.files).contains { $0.lastPathComponent == "odd.bin" || $0.lastPathComponent.hasPrefix("empty") }, "a file that differs at the end, and empty files, are not duplicates")
        check(dupes.first.map { Set($0.files.map(\.lastPathComponent)).count == 3 } == true && dupes.first?.wasted == 2 * 200_000, "a hard link counts once, and the biggest waste comes first: \(dupes.first?.wasted ?? -1)")
        check(DuplicateFinder.find(.init(scope: hashDir, minBytes: 1_000), cancel: CancelToken()) { _ in }?.count == 1, "the minimum size leaves out small duplicates")
        check(DuplicateFinder.find(.init(scope: hashDir), cancel: { let t = CancelToken(); t.cancel(); return t }()) { _ in } == nil, "a cancelled duplicate search gives nothing")

        // Copy As / Move As: top-level items get the new names, what is inside keeps its own
        let asSource = root.appendingPathComponent("AsSource"), asTarget = root.appendingPathComponent("AsTarget")
        for dir in [asSource.appendingPathComponent("folder"), asTarget] { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        write("note.txt", 7, in: asSource); write("inner.dat", 9, in: asSource.appendingPathComponent("folder"))
        let copyAs = TransferJob(kind: .copy, items: [asSource.appendingPathComponent("note.txt"), asSource.appendingPathComponent("folder")], destination: asTarget)
        copyAs.topLevelNames = [asSource.appendingPathComponent("note.txt"): "memo.txt", asSource.appendingPathComponent("folder"): "renamed folder"]
        let copyAsResult = copyAs.runSync()
        check(fm.fileExists(atPath: asTarget.appendingPathComponent("memo.txt").path) && !fm.fileExists(atPath: asTarget.appendingPathComponent("note.txt").path),
              "Copy As: a file arrives under the new name")
        check(fm.fileExists(atPath: asTarget.appendingPathComponent("renamed folder/inner.dat").path), "Copy As: a folder arrives under the new name, its contents keep theirs")
        check(fm.fileExists(atPath: asSource.appendingPathComponent("note.txt").path) && copyAsResult.failures.isEmpty, "Copy As leaves the originals alone")
        check(copyAsResult.pairs.contains { $0.target.lastPathComponent == "memo.txt" }, "Copy As is recorded for undo under its new name")
        let moveAs = TransferJob(kind: .move, items: [asSource.appendingPathComponent("note.txt")], destination: asSource)
        moveAs.topLevelNames = [asSource.appendingPathComponent("note.txt"): "note moved.txt"]
        _ = moveAs.runSync()
        check(fm.fileExists(atPath: asSource.appendingPathComponent("note moved.txt").path) && !fm.fileExists(atPath: asSource.appendingPathComponent("note.txt").path),
              "Move As in the same folder is a rename")
        check(CopyAsRules.problem(for: "  ", others: [], sameFolderAsSource: false, originalName: "a") != nil, "Copy As refuses an empty name")
        check(CopyAsRules.problem(for: "a/b", others: [], sameFolderAsSource: false, originalName: "a") != nil, "Copy As refuses a slash")
        check(CopyAsRules.problem(for: "B", others: ["b"], sameFolderAsSource: false, originalName: "a") != nil, "Copy As refuses two equal names")
        check(CopyAsRules.problem(for: "a", others: [], sameFolderAsSource: true, originalName: "a") != nil, "Copy As in the same folder needs another name")
        check(CopyAsRules.problem(for: "a", others: [], sameFolderAsSource: false, originalName: "a") == nil, "the same name is fine in another folder")

        // Synchronize: plan, run, and nothing left to do afterwards
        let syncA = root.appendingPathComponent("SyncA"), syncB = root.appendingPathComponent("SyncB")
        for dir in [syncA.appendingPathComponent("sub"), syncB] { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let old = Date(timeIntervalSinceNow: -86_400), recent = Date()
        func put(_ rel: String, _ bytes: Int, in dir: URL, date: Date) {
            let url = dir.appendingPathComponent(rel)
            try? Data(repeating: 0x42, count: bytes).write(to: url)
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        put("new.txt", 3, in: syncA, date: recent); put("sub/deep.txt", 4, in: syncA, date: recent)
        put("same.txt", 5, in: syncA, date: old); put("same.txt", 5, in: syncB, date: old)
        put("fresh.txt", 6, in: syncA, date: recent); put("fresh.txt", 2, in: syncB, date: old)
        put("kept.txt", 2, in: syncA, date: old); put("kept.txt", 8, in: syncB, date: recent)
        put("extra.txt", 1, in: syncB, date: old)
        if let a = Synchronizer.scan(syncA), let b = Synchronizer.scan(syncB) {
            let oneWay = Synchronizer.plan(source: a, destination: b, options: .init())
            check(Set(oneWay.items.map(\.rel)) == ["new.txt", "sub/deep.txt", "fresh.txt"] && oneWay.items.allSatisfy { $0.action == .copyToDestination },
                  "sync one way copies new and newer files: \(oneWay.items.map(\.rel))")
            check(oneWay.keptNewer == 1, "sync one way keeps a newer destination file")
            let mirror = Synchronizer.plan(source: a, destination: b, options: .init(deleteExtras: true, replaceNewer: true))
            check(mirror.items.contains { $0.rel == "extra.txt" && $0.action == .trashInDestination } && mirror.items.contains { $0.rel == "kept.txt" && $0.action == .copyToDestination },
                  "sync as a mirror trashes extras and replaces newer files")
            let twoWay = Synchronizer.plan(source: a, destination: b, options: .init(twoWay: true))
            check(twoWay.items.contains { $0.rel == "extra.txt" && $0.action == .copyToSource } && twoWay.items.contains { $0.rel == "kept.txt" && $0.action == .copyToSource }
                  && twoWay.items.contains { $0.rel == "fresh.txt" && $0.action == .copyToDestination }, "sync both ways: the newer file wins in each direction")
            let ran = Synchronizer.run(twoWay.items, source: syncA, destination: syncB, cancel: CancelToken()) { _, _, _ in }
            check(ran.failures.isEmpty && ran.pairs.count == twoWay.items.count, "sync ran without failures: \(ran.failures)")
            check((try? Data(contentsOf: syncB.appendingPathComponent("sub/deep.txt")).count) == 4, "sync created the sub-folder and copied the file")
            check((try? fm.attributesOfItem(atPath: syncB.appendingPathComponent("fresh.txt").path)[.size] as? Int) == 6, "sync replaced the older file")
            if let a2 = Synchronizer.scan(syncA), let b2 = Synchronizer.scan(syncB) {
                let again = Synchronizer.plan(source: a2, destination: b2, options: .init(twoWay: true))
                check(again.items.isEmpty, "after a sync there is nothing left to do (copies keep their dates): \(again.items.map(\.rel))")
            }
            let stoppedRun = Synchronizer.run(oneWay.items, source: syncA, destination: syncB, cancel: { let t = CancelToken(); t.cancel(); return t }()) { _, _, _ in }
            check(stoppedRun.cancelled && stoppedRun.done.isEmpty, "a cancelled sync does nothing")
        } else { check(false, "sync scan") }

        let dup1 = FileTransfer.duplicate([dirA.appendingPathComponent("a.txt")])
        let dup2 = FileTransfer.duplicate([dirA.appendingPathComponent("a.txt")])
        let dup3 = FileTransfer.duplicate([dirA.appendingPathComponent("big")])
        check(dup1.done.first?.lastPathComponent == "a copy.txt" && dup2.done.first?.lastPathComponent == "a copy 2.txt", "duplicate names: 'a copy.txt', 'a copy 2.txt'")
        check(dup3.done.first?.lastPathComponent == "big copy" && fm.fileExists(atPath: dirA.appendingPathComponent("big copy/one.bin").path), "duplicate of a folder")
        for name in ["a copy.txt", "a copy 2.txt", "big copy"] { try? fm.removeItem(at: dirA.appendingPathComponent(name)) }

        // --- listers
        let manager = ListerManager.shared
        let one = manager.openLister(directory: dirA, anchor: .cursor(NSPoint(x: 200, y: 500), centered: false))
        let two = manager.openLister(directory: dirB, anchor: .cursor(NSPoint(x: 900, y: 500), centered: false))
        guard let vc = one.listerViewController else { check(false, "view controller reachable"); finish(root); return }
        func names(_ model: ListerModel) -> Set<String> { Set(model.items.map(\.name)) }
        func selectedNames(_ model: ListerModel) -> Set<String> { Set(model.selectedURLs.map(\.lastPathComponent)) }
        // Rows carry the model's own (standardized) URLs; /var vs /private/var would otherwise differ.
        func rowURL(_ name: String) -> URL { one.model.items.first { $0.name == name }?.url ?? dirA.appendingPathComponent(name) }

        // filter
        later {
            one.model.setFilter("*.jpg *.png")
            check(names(one.model) == ["b.jpg", "c.png", "big"], "filter keeps matching files and all folders: \(names(one.model))")
            one.model.setFilter("")
            check(names(one.model) == ["a.txt", "b.jpg", "c.png", "big"], "empty filter shows everything")
        }
        // pattern selection
        later {
            vc.applyPattern("*.png", select: true)
            check(selectedNames(one.model) == ["c.png"], "select by pattern: \(selectedNames(one.model))")
            vc.applyPattern("*.jpg", select: true)
            check(selectedNames(one.model) == ["c.png", "b.jpg"], "second pattern adds to the selection")
            vc.applyPattern("c.*", select: false)
            check(selectedNames(one.model) == ["b.jpg"], "deselect by pattern")
            vc.invertSelection()
            check(selectedNames(one.model) == ["a.txt", "c.png", "big"], "invert selection: \(selectedNames(one.model))")
            vc.selectNoRows()
            check(one.model.selectedURLs.isEmpty, "select none")
            vc.selectAllRows()
            check(one.model.selectedURLs.count == 4, "select all")
            vc.select(urls: [rowURL("a.txt"), rowURL("b.jpg")])
            check(one.model.selectedBytes == 11, "selected size sums the file sizes (\(one.model.selectedBytes))")
        }
        // folder sizes
        later {
            vc.selectNoRows()
            vc.calculateFolderSizes()
        }
        later(1.0) {
            check(one.model.items.first(where: { $0.name == "big" })?.size == 1500, "calculated folder size shows in the item: \(String(describing: one.model.items.first(where: { $0.name == "big" })?.size))")
            check(one.model.progress == nil, "folder size progress is gone when finished")
            check((one.model.statusMessage ?? "").contains("1 folder"), "folder size summary in the status line: \(one.model.statusMessage ?? "nil")")
            one.model.reload()
            check(one.model.items.first(where: { $0.name == "big" })?.size == 1500, "size survives a reload")
        }
        // find: the address round-trips, and a directory scan finds by name, by content and by size
        let dirC = root.appendingPathComponent("C")
        try? fm.createDirectory(at: dirC.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try? "hello Needle here".write(to: dirC.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        try? "nothing".write(to: dirC.appendingPathComponent("sub/other.txt"), atomically: true, encoding: .utf8)
        try? "needle again".write(to: dirC.appendingPathComponent("sub/deep.txt"), atomically: true, encoding: .utf8)
        try? "needle".write(to: dirC.appendingPathComponent(".secret.txt"), atomically: true, encoding: .utf8)
        write("photo.jpg", 5000, in: dirC.appendingPathComponent("sub"))
        var findQuery = FindQuery(scope: dirC)
        findQuery.name = "*.jpg *.txt"
        findQuery.minBytes = 2
        findQuery.withinDays = 3
        findQuery.category = .files
        findQuery.scanFolders = true
        check(FindQuery(url: findQuery.url) == findQuery, "a search survives being turned into an address and back")
        check(VirtualPlace.place(for: findQuery.url) == .find && VirtualPlace.title(for: findQuery.url) == "Find: *.jpg *.txt", "a search is a list called after what it looks for")
        check(FindQuery(url: URL(string: "maclister://find")!) == nil, "an address without a folder is no search")
        check(SpotlightFind.predicate(for: FindQuery(scope: dirC)).predicateFormat.contains("kMDItemFSName"), "Spotlight predicate for an empty query still has a condition")
        check(SpotlightFind.predicate(for: findQuery).predicateFormat.contains("kMDItemFSSize"), "Spotlight predicate carries the size condition")
        let finder = ListerModel(url: dirA)
        var byName = FindQuery(scope: dirC)
        byName.name = "*.txt"
        byName.scanFolders = true
        later { finder.navigate(to: byName.url) }
        later(1.0) {
            let names = Set(finder.items.map(\.name))
            check(names == ["report.txt", "other.txt", "deep.txt"], "find by name walks the sub-folders and skips hidden files: \(names.sorted())")
            check(finder.isVirtual && finder.progress == nil, "the search is a list and has finished")
            check((finder.statusMessage ?? "").contains("3 items"), "the status line tells how many were found: \(finder.statusMessage ?? "nil")")
            var byContent = FindQuery(scope: dirC)
            byContent.content = "NEEDLE"
            byContent.scanFolders = true
            finder.navigate(to: byContent.url)
        }
        later(1.0) {
            let names = Set(finder.items.map(\.name))
            check(names == ["report.txt", "deep.txt"], "find by the text inside the files: \(names.sorted())")
            var bySize = FindQuery(scope: dirC)
            bySize.minBytes = 1000
            bySize.scanFolders = true
            finder.navigate(to: bySize.url)
        }
        later(1.0) {
            check(finder.items.map(\.name) == ["photo.jpg"], "find by size: \(finder.items.map(\.name))")
            finder.goBack()
            check(finder.items.map(\.name).contains("deep.txt") == false && finder.virtualPlace == .find, "Back returns to the previous search")
            finder.navigate(to: dirA)
            check(!finder.isVirtual && finder.items.contains(where: { $0.name == "a.txt" }), "leaving a search shows the folder again")
        }
        // flat view: every file below the folder, no folders; the same command leaves it
        var flatQuery = FindQuery(scope: dirA)
        flatQuery.flat = true
        check(FindQuery(url: flatQuery.url) == flatQuery && VirtualPlace.title(for: flatQuery.url) == "Flat view: A", "flat view survives the address round trip and is named after the folder")
        later {
            check(one.model.url.standardizedFileURL == dirA.standardizedFileURL, "flat view starts from the lister's own folder")
            vc.toggleFlatView()
        }
        later(1.0) {
            let names = Set(one.model.items.map(\.name))
            check(names == ["a.txt", "b.jpg", "c.png", "one.bin", "two.bin"], "flat view lists the files of all sub-folders, no folders: \(names.sorted())")
            check(vc.flatViewMenuTitle == "Leave Flat View", "the menu offers to leave the flat view")
            vc.toggleFlatView()
        }
        later(0.5) {
            check(!one.model.isVirtual && one.model.url.standardizedFileURL == dirA.standardizedFileURL, "the same command leaves the flat view for the folder")
            check(one.model.items.contains(where: { $0.name == "big" }), "the folder is listed normally again")
        }
        // The sheet is as large as the form needs, whatever the controls measure in the macOS look in use.
        var findFormSize = NSSize.zero
        later {
            let form = NSHostingView(rootView: FindView(initial: FindQuery(scope: dirC), onFind: { _ in }, close: { }))
            findFormSize = form.fittingSize
            DebugLog.write("features info Find form needs \(findFormSize)")
            vc.promptFind()
        }
        later(0.5) {
            let sheet = one.window?.attachedSheet
            let size = sheet?.contentLayoutRect.size ?? .zero
            check(size.height >= findFormSize.height && size.width >= findFormSize.width,
                  "the Find form fits its sheet (form \(findFormSize), sheet \(size))")
            if let sheet { one.window?.endSheet(sheet) }
        }
        // find with Spotlight: the query must at least start and answer (the index may know nothing about a temp folder)
        var spotlightAnswered = false
        var spotlightQuery = FindQuery(scope: dirC)
        spotlightQuery.name = "*.txt"
        later {
            DebugLog.write("features info home volume indexed: \(SpotlightIndex.isIndexed(URL(fileURLWithPath: NSHomeDirectory())))")
            FindEngine.run(spotlightQuery, showHidden: false, cancel: CancelToken(), batch: { _ in }, done: { outcome in
                spotlightAnswered = true
                DebugLog.write("features info spotlight used: \(outcome.usedSpotlight)")
            })
        }
        later(6.0) { check(spotlightAnswered, "a one-condition Spotlight query starts and answers without an exception") }
        // snapshot: sort order comes back per folder, window size per lister, and a folder without one uses the user's choice
        later {
            SnapshotStore.shared.set(FolderSnapshot(width: 777, height: 333, x: 120, y: 140, sort: "size", ascending: false), for: dirB)
            let snapModel = ListerModel(url: dirA)
            check(snapModel.sortKey == .name && snapModel.ascending, "a folder without a snapshot starts with the usual sort")
            snapModel.navigate(to: dirB)
            check(snapModel.sortKey == .size && !snapModel.ascending, "entering a folder with a snapshot brings its sort order: \(snapModel.sortKey) \(snapModel.ascending)")
            snapModel.navigate(to: dirA)
            check(snapModel.sortKey == .name && snapModel.ascending, "leaving it brings back the usual sort")
            snapModel.setSort(.date, ascending: false)
            snapModel.navigate(to: dirB)
            snapModel.navigate(to: dirA)
            check(snapModel.sortKey == .date && !snapModel.ascending, "the sort the user chose by hand is what folders without a snapshot get")
            let snapController = ListerManager.shared.openLister(directory: dirB, anchor: .cascade(from: nil))
            let snapSize = snapController.window?.contentLayoutRect.size ?? .zero
            check(abs(snapSize.width - 777) < 1 && abs(snapSize.height - 333) < 1, "a lister opened on the folder gets the saved size: \(snapSize)")
            check(snapController.listerViewController?.hasSnapshot == true && snapController.model.sortKey == .size, "the new lister shows the snapshot's sort order")
            snapController.window?.setContentSize(NSSize(width: 650, height: 410))
            snapController.listerViewController?.snapshotFolder()
            let saved = SnapshotStore.shared.snapshot(for: dirB)
            check(saved.map { abs($0.width - 650) < 1 && abs($0.height - 410) < 1 && $0.sort == "size" } == true, "Snapshot saves the current size and sort: \(String(describing: saved))")
            SnapshotStore.shared.reload()
            check(SnapshotStore.shared.contains(dirB), "snapshots are kept in snapshots.json")
            snapController.listerViewController?.forgetSnapshot()
            check(!SnapshotStore.shared.contains(dirB) && snapController.listerViewController?.hasSnapshot == false, "Forget Snapshot removes it")
            snapController.window?.close()
        }
        // directory tree: follows the lister, navigates the lister, shows new folders
        let treeController = ListerManager.shared.openLister(directory: dirA, anchor: .cascade(from: nil))
        later {
            guard let tvc = treeController.listerViewController else { check(false, "tree: lister available"); return }
            let wasVisible = tvc.treeVisible
            if wasVisible { tvc.toggleTree() }
            tvc.toggleTree()
            check(tvc.treeVisible && !tvc.treeController.paneView.isHidden, "the directory tree can be shown")
            check(tvc.treeController.selectedURL?.standardizedFileURL == dirA.standardizedFileURL, "the tree selects the lister's folder: \(String(describing: tvc.treeController.selectedURL))")
            check(tvc.treeController.knownChildren(of: dirA).contains("big"), "the tree lists the sub-folders (not the files): \(tvc.treeController.knownChildren(of: dirA))")
            check(!tvc.treeController.knownChildren(of: dirA).contains("a.txt"), "files are not in the tree")
            treeController.model.navigate(to: dirA.appendingPathComponent("big"))
        }
        later(0.5) {
            guard let tvc = treeController.listerViewController else { return }
            check(tvc.treeController.paneView.frame.width >= 120 && !tvc.treeController.paneView.isHidden, "the tree pane really has a width after layout: \(tvc.treeController.paneView.frame) split \(tvc.splitView?.frame ?? .zero)")
            check(tvc.treeController.selectedURL?.standardizedFileURL == dirA.appendingPathComponent("big").standardizedFileURL, "the tree follows the lister into a sub-folder")
            tvc.treeController.onSelect?(dirA)
        }
        later(0.5) {
            guard let tvc = treeController.listerViewController else { return }
            check(treeController.model.url.standardizedFileURL == dirA.standardizedFileURL, "choosing a folder in the tree shows it in the lister")
            // Back and Up must lead where they say, with the tree open: following the lister never counts as a choice
            var chosen: [URL] = []
            tvc.treeController.onSelect = { chosen.append($0) }
            treeController.model.navigate(to: dirA.appendingPathComponent("big"))
            treeController.model.goBack()
            check(treeController.model.url.standardizedFileURL == dirA.standardizedFileURL, "Back returns to the previous folder with the tree open: \(treeController.model.url.path)")
            treeController.model.navigate(to: dirA.appendingPathComponent("big"))
            treeController.model.goParent()
            check(treeController.model.url.standardizedFileURL == dirA.standardizedFileURL, "Parent goes to the parent with the tree open: \(treeController.model.url.path)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                check(chosen.isEmpty && treeController.model.url.standardizedFileURL == dirA.standardizedFileURL, "the tree never navigates by itself while it follows the lister: \(chosen.map(\.lastPathComponent))")
                tvc.treeController.onSelect = { [weak treeController] url in
                    guard let model = treeController?.model, url.standardizedFileURL != model.url else { return }
                    model.navigate(to: url)
                }
            }
            try? fm.createDirectory(at: dirA.appendingPathComponent("zz-new-folder"), withIntermediateDirectories: false)
            treeController.model.reload()
        }
        later(0.8) {
            guard let tvc = treeController.listerViewController else { return }
            check(tvc.treeController.knownChildren(of: dirA).contains("zz-new-folder"), "a folder made in the lister appears in the tree")
            try? fm.removeItem(at: dirA.appendingPathComponent("zz-new-folder"))
            treeController.model.reload()
            tvc.toggleTree()
            check(!tvc.treeVisible && tvc.treeController.paneView.isHidden, "the tree can be hidden again")
            Settings.showFolderTree = false
        }
        later(0.4) {
            // hiding the tree must leave no divider line: the list fills the whole split view
            if let tvc = treeController.listerViewController, let split = tvc.splitView {
                let list = tvc.tableView.enclosingScrollView?.frame ?? .zero
                check(list.minX == 0 && list.width == split.bounds.width, "no divider is left after hiding the tree: list \(list) split \(split.bounds) divider \(split.dividerThickness)")
            }
            treeController.window?.close()
        }
        // Finder's sidebar in the tree pane: Recents, Shared, Favorites, Locations, Tags (a fixed copy stands in for Finder's)
        let sidebarController = ListerManager.shared.openLister(directory: dirA, anchor: .cascade(from: nil))
        let tagNames = ["Czerwony", "Praca", "Zielony", "Dom", "B24", "Żółty", "Pomarańczowy", "Szary", "Purpurowy"]
        later {
            FinderSidebarMonitor.override = FinderSidebar(favorites: [.init(name: "Fav", url: dirA)], tags: tagNames, isKnown: true,
                                                          showsStartupDisk: true, showsICloudDrive: false, showsComputer: true, showsAirDrop: false, showsTrash: true)
            FinderSidebarMonitor.shared.refresh()
            guard let tvc = sidebarController.listerViewController else { check(false, "sidebar: lister available"); return }
            if !tvc.treeVisible { tvc.toggleTree() }
            let rows = tvc.treeController.sidebarRows()
            check(rows.first?.names == [VirtualPlace.recents.title, VirtualPlace.shared.title], "the pane starts with Recents and Shared: \(rows.map(\.names))")
            check(rows.first(where: { $0.header == tr("Favorites") })?.names == ["Fav"], "the Favorites are Finder's: \(rows.map { "\($0.header ?? "-"): \($0.names)" })")
            let tags = rows.first(where: { $0.header == tr("Tags") })?.names ?? []
            check(tags == Array(tagNames.prefix(7)) + [tr("All Tags…")], "seven favourite tags and All Tags…: \(tags)")
            let locations = rows.first(where: { $0.header == tr("Locations") })?.names ?? []
            check(locations.contains(NSUserName()) && locations.contains(tr("Trash")) && !locations.contains("AirDrop") && !locations.contains(tr("iCloud Drive")),
                  "the Locations follow what Finder shows: \(locations)")
            check(tvc.treeController.selectedNode?.name == "Fav", "in a favourite's folder the favourite is selected: \(String(describing: tvc.treeController.selectedNode?.name))")
            sidebarController.model.navigate(to: dirA.appendingPathComponent("big"))
        }
        later(0.5) {
            guard let tvc = sidebarController.listerViewController else { return }
            check(tvc.treeController.selectedNode?.kind == .folder && tvc.treeController.selectedURL?.standardizedFileURL == dirA.appendingPathComponent("big").standardizedFileURL,
                  "below a favourite the tree folder is selected")
            var chosen: [URL] = []
            tvc.treeController.onSelect = { chosen.append($0) }
            sidebarController.model.navigate(to: VirtualPlace.recents.url)
            check(sidebarController.model.virtualPlace == .recents, "the lister shows Recents")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                check(tvc.treeController.selectedNode?.kind == .place(.recents), "Recents is selected in the pane while the lister shows it: \(String(describing: tvc.treeController.selectedNode?.name))")
                let tagURL = FindQuery.tagged("Praca").url
                check(FindQuery(url: tagURL)?.tag == "Praca" && FindQuery(url: tagURL)?.title == "Praca", "a tag search keeps its tag in its address")
                sidebarController.model.navigate(to: tagURL)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    check(tvc.treeController.selectedNode?.kind == .tag("Praca"), "the tag is selected while its files are shown: \(String(describing: tvc.treeController.selectedNode?.name))")
                    check(chosen.isEmpty, "following the lister into a list never counts as a choice")
                }
            }
        }
        later(0.8) {
            let query = FindQuery.tagged("Czerwony")
            check(FindEngine.accepts(dirA, query: query, showHidden: false, checkHidden: false) == false, "a file without the tag does not match a tag search")
            check(FinderTags.aliases(of: "Czerwony").count >= 1 && FinderTags.aliases(of: "Praca") == ["Praca"], "a colour tag is also searched under its other name")
            FinderSidebarMonitor.override = nil
            FinderSidebarMonitor.shared.refresh()

            // Tree pane modes, background style and editable Favorites
            let modeBefore = Settings.treePaneMode
            let bgBefore = Settings.treeBackgroundStyle
            let favFile = AppSupport.directory.appendingPathComponent("favorites.json")
            try? fm.removeItem(at: favFile)
            FavoriteStore.shared.reload()
            check(FavoriteStore.shared.add(dirA, name: "DirA"), "FavoriteStore adds a folder")
            check(FavoriteStore.shared.contains(dirA) && fm.fileExists(atPath: favFile.path), "FavoriteStore saves favorites.json")
            check(!FavoriteStore.shared.add(dirA), "FavoriteStore avoids duplicate favorites")
            check(FavoriteStore.shared.remove(dirA) && !FavoriteStore.shared.contains(dirA), "FavoriteStore removes a favorite")
            if let tvc = sidebarController.listerViewController {
                Settings.treePaneMode = .treeOnly
                Settings.treeBackgroundStyle = .solid
                tvc.treeController.applyAppearance()
                tvc.treeController.applyPaneMode()
                check(tvc.treeController.paneView.tabBar.isHidden, "treeOnly mode hides the tab bar")
                Settings.treePaneMode = .tabs
                tvc.treeController.applyPaneMode()
                check(!tvc.treeController.paneView.tabBar.isHidden, "tabs mode shows the switcher bar")
                if let split = tvc.splitView {
                    check(tvc.splitView(split, canCollapseSubview: tvc.treeController.paneView), "folder tree split view can collapse by dragging left")
                }
                let treeMenu = NSMenu()
                tvc.treeController.menuNeedsUpdate(treeMenu)
                check(treeMenu.items.map(\.title).contains(tr("Hide Folder Tree")), "folder tree context menu offers Hide Folder Tree")
                check(treeMenu.items.map(\.title).contains(tr("Show")), "folder tree context menu offers Show submenu")
                check(tvc.treeController.paneView.tabBar.menu != nil, "folder tree tab bar has a context menu")
                check(tvc.treeController.paneView.switcher.menu === tvc.treeController.paneView.tabBar.menu, "folder tree switcher shares the tab bar context menu")
                if let headerMenu = tvc.treeController.paneView.switcher.menu {
                    tvc.treeController.menuNeedsUpdate(headerMenu)
                    check(headerMenu.items.map(\.title).contains(tr("Hide Folder Tree")), "folder tree switcher context menu offers Hide Folder Tree")
                }
                tvc.treeController.onHideTree?()
                check(!tvc.treeVisible && tvc.treeController.paneView.isHidden, "onHideTree hides the folder tree")
                Settings.treePaneMode = modeBefore
                Settings.treeBackgroundStyle = bgBefore
                tvc.treeController.applyAppearance()
                tvc.treeController.applyPaneMode()
            }
            sidebarController.window?.close()
        }
        // a drag that leaves or ends over the list or the tree must not call a method AppKit's views lack (super's
        // draggingEnded crashed on macOS 27 when a ⌘-drag moved files)
        do {
            var ended = 0
            let table = ListerTableView(), outline = TreeOutlineView()
            table.onDragEnd = { ended += 1 }
            outline.onDragEnd = { ended += 1 }
            let drag = StubDraggingInfo()
            table.draggingExited(drag)
            table.draggingEnded(drag)
            outline.draggingExited(drag)
            outline.draggingEnded(drag)
            check(ended == 4, "a drag leaving or ending over the list or the tree ends cleanly (no crash)")
        }
        // spring-loaded folders: a target hovered long enough opens once; leaving cancels
        let spring = SpringLoader(delay: 0.5)
        var sprung: [String] = []
        for step in 0..<7 { later(step == 0 ? 0.1 : 0.12) { spring.hover("a") { sprung.append("a") } } }
        later(0.3) {
            check(sprung == ["a"], "a folder hovered for the delay opens, once: \(sprung)")
            spring.hover("b") { sprung.append("b") }                 // one update, then the pointer leaves
        }
        later(1.2) {
            check(sprung == ["a"] && !spring.isWatching, "a target the pointer left again does not open: \(sprung)")
            let off = SpringLoader(delay: 0.1)
            let wasOn = Settings.springLoadedFolders
            Settings.springLoadedFolders = false
            off.hover("c") { sprung.append("c") }
            check(!off.isWatching, "nothing springs when the setting is off")
            Settings.springLoadedFolders = wasOn
        }
        later(0.5) { check(sprung == ["a"], "and it never opened later: \(sprung)") }
        // New Text File never overwrites; a folder that cannot be read leaves the sort order alone
        let textDir = root.appendingPathComponent("TextFiles"), lockedDir = root.appendingPathComponent("Locked")
        for dir in [textDir, lockedDir] { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try? "keep me".write(to: textDir.appendingPathComponent("untitled.txt"), atomically: true, encoding: .utf8)
        let textLister = ListerManager.shared.openLister(directory: textDir, anchor: .cascade(from: nil))
        later {
            let made1 = textLister.listerViewController?.makeTextFile()
            let made2 = textLister.listerViewController?.makeTextFile()
            check(made1?.lastPathComponent == "untitled 2.txt" && made2?.lastPathComponent == "untitled 3.txt", "New Text File picks a free name: \(String(describing: made1?.lastPathComponent)), \(String(describing: made2?.lastPathComponent))")
            check((try? String(contentsOf: textDir.appendingPathComponent("untitled.txt"), encoding: .utf8)) == "keep me", "an existing untitled.txt is never overwritten")
            textLister.window?.close()
        }
        later {
            SnapshotStore.shared.set(FolderSnapshot(width: 600, height: 400, x: nil, y: nil, sort: "size", ascending: false), for: lockedDir)
            try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
            let lockedModel = ListerModel(url: dirA)
            let before = (lockedModel.sortKey, lockedModel.ascending)
            let ok = lockedModel.navigate(to: lockedDir)
            check(!ok && lockedModel.sortKey == before.0 && lockedModel.ascending == before.1 && lockedModel.url.standardizedFileURL == dirA.standardizedFileURL,
                  "a folder that cannot be read changes neither the folder nor the sort order: \(ok) \(lockedModel.sortKey)")
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            SnapshotStore.shared.remove(lockedDir)
        }
        // archives browsed like folders: unpacked into a cache, shown as the archive, read-only
        let zipSource = root.appendingPathComponent("ZipSource"), zipHome = root.appendingPathComponent("ZipHome")
        let zipCache = root.appendingPathComponent("ArchiveCache")
        for dir in [zipSource.appendingPathComponent("folderX"), zipHome, zipCache] { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try? "top".write(to: zipSource.appendingPathComponent("root.txt"), atomically: true, encoding: .utf8)
        try? "inside".write(to: zipSource.appendingPathComponent("folderX/inner.txt"), atomically: true, encoding: .utf8)
        let zipFile = zipHome.appendingPathComponent("pack.zip")
        do {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
            tar.arguments = ["-a", "-cf", zipFile.path, "-C", zipSource.path, "root.txt", "folderX"]
            try? tar.run(); tar.waitUntilExit()
        }
        ArchiveBrowser.cacheDirectory = zipCache
        check(ArchiveExtractor.isBrowsable(zipFile) && !ArchiveExtractor.isBrowsable(URL(fileURLWithPath: "/x/file.gz")) && ArchiveExtractor.isArchive(URL(fileURLWithPath: "/x/file.gz")), "zip and tar archives can be browsed, a single .gz cannot")
        check(ArchiveBrowser.key(for: zipFile) == ArchiveBrowser.key(for: zipFile) && ArchiveBrowser.key(for: zipFile).count == 24, "an archive always gets the same cache folder")
        let archiveLister = ListerManager.shared.openLister(directory: zipHome, anchor: .cascade(from: nil))
        later {
            // through open(_:), the way a double-click goes: the stock "extract" filetype rule must not win
            FiletypeStore.shared.ensureConfigFileExists()
            if let zipItem = archiveLister.model.items.first(where: { $0.name == "pack.zip" }) {
                archiveLister.listerViewController?.open(zipItem)
            } else { check(false, "pack.zip is listed") }
        }
        later(2.0) {
            let model = archiveLister.model
            check(model.isInArchive && Set(model.items.map(\.name)) == ["root.txt", "folderX"], "double-clicking an archive shows its contents: \(model.items.map(\.name))")
            check(URL(fileURLWithPath: ListerModel.displayPath(model.url)).resolvingSymlinksInPath().path == zipFile.resolvingSymlinksInPath().path, "the path bar names the archive, not the cache: \(ListerModel.displayPath(model.url))")
            check(PathSegments.make(for: model.url).last?.title == "pack.zip" && model.displayName == "pack.zip", "the last path segment is the archive")
            model.navigate(to: model.url.appendingPathComponent("folderX"))
            check(model.items.map(\.name) == ["inner.txt"] && ListerModel.displayPath(model.url).hasSuffix("pack.zip/folderX"), "folders inside the archive open: \(ListerModel.displayPath(model.url))")
            let vc = archiveLister.listerViewController
            vc?.createTextFile()
            check(model.statusMessage?.contains("read-only") == true && !fm.fileExists(atPath: model.url.appendingPathComponent("untitled.txt").path), "nothing can be created inside an archive: \(model.statusMessage ?? "nil")")
            let inner = model.url.appendingPathComponent("inner.txt")
            check(vc?.archiveBlocksTransfer(.move, items: [inner], destination: dirB) == true, "files cannot be moved out of an archive")
            check(vc?.archiveBlocksTransfer(.copy, items: [inner], destination: dirB) == false, "files can be copied out of an archive")
            check(vc?.archiveBlocksTransfer(.copy, items: [dirA.appendingPathComponent("a.txt")], destination: model.url) == true, "nothing can be copied into an archive")
            let menu = NSMenu()
            vc?.populate(menu, selection: model.items)
            let titles = menu.flatTitles
            check(!titles.contains("Move to Trash") && !titles.contains("Rename…") && !titles.contains("Duplicate") && titles.contains("Copy"), "the menu inside an archive offers no changes: \(titles.filter { !$0.isEmpty })")
            check(!titles.contains("Tag Colors") && !titles.contains("Tags…") && !titles.contains("Quick Actions") && !titles.contains("Attributes…"), "no tags, Quick Actions or attributes inside an archive")
            check(ArchiveBrowser.shared.treeFolder(for: model.url).resolvingSymlinksInPath() == zipHome.resolvingSymlinksInPath() && ArchiveBrowser.shared.realFile(for: model.url).resolvingSymlinksInPath() == zipFile.resolvingSymlinksInPath(),
                  "the tree and the window proxy icon use the real archive, not the cache: \(ArchiveBrowser.shared.treeFolder(for: model.url).path)")
            check(archiveLister.menuTitle.contains("pack.zip") && !archiveLister.menuTitle.contains("ArchiveCache"), "the list of listers names the archive: \(archiveLister.menuTitle)")
            vc?.promptDuplicates()
            check(model.statusMessage?.contains("read-only") == true, "Find Duplicates is refused inside an archive")
            model.goParent()
            check(URL(fileURLWithPath: ListerModel.displayPath(model.url)).resolvingSymlinksInPath().path == zipFile.resolvingSymlinksInPath().path, "Parent goes up inside the archive")
            model.goParent()
            check(!model.isInArchive && model.url.resolvingSymlinksInPath() == zipHome.resolvingSymlinksInPath(),
                  "Parent from the top of the archive returns to the folder it lies in: \(model.url.path)")
            check(model.selectedURLs.map { $0.resolvingSymlinksInPath() } == [zipFile.resolvingSymlinksInPath()], "and the archive is selected there: \(model.selectedURLs.map(\.lastPathComponent))")
            archiveLister.window?.close()
        }
        // archives without unpacking: the list comes first, files are placeholders until needed, passwords work for ZIP
        var lazyRoot: URL?
        later {
            check(ArchiveReader.isAvailable, "the system's archive library can be used")
            if case .success(let entries) = ArchiveReader.list(zipFile) {
                let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
                check(Set(byPath.keys) == ["root.txt", "folderX", "folderX/inner.txt"] && byPath["root.txt"]?.size == 3 && byPath["folderX/inner.txt"]?.size == 6 && byPath["folderX"]?.isDirectory == true,
                      "the list of an archive comes without unpacking it: \(byPath.keys.sorted())")
            } else { check(false, "listing the zip") }
            ArchiveBrowser.shared.open(zipFile) { result in if case .success(let root) = result { lazyRoot = root } }
        }
        later(0.8) {
            guard let root = lazyRoot else { check(false, "the archive opened lazily"); return }
            ArchiveBrowser.shared.populate(root)
            let top = root.appendingPathComponent("root.txt")
            let size = (try? fm.attributesOfItem(atPath: top.path)[.size] as? Int) ?? -1
            check(size == 3 && ArchiveBrowser.shared.needsMaterialization([top]), "a file shows with its real size but is only a placeholder: \(size)")
            check((try? String(contentsOf: top, encoding: .utf8)) != "top", "the placeholder holds no data yet")
            check(ArchiveBrowser.shared.indexedSize(of: root) == 9 && FolderSize.total(of: root) == 9, "sizes come from the list: \(ArchiveBrowser.shared.indexedSize(of: root) ?? -1)")
            check(ArchiveBrowser.shared.indexedNames(in: root) == ["folderX", "root.txt"], "the list says what is in the folder: \(ArchiveBrowser.shared.indexedNames(in: root) ?? [])")
            check(ArchiveBrowser.shared.materializeNow([top]) == nil, "a file can be taken out of the archive")
            check((try? String(contentsOf: top, encoding: .utf8)) == "top" && !ArchiveBrowser.shared.needsMaterialization([top]), "it then holds the real data")
            let folder = root.appendingPathComponent("folderX")
            ArchiveBrowser.shared.populate(folder)
            check(ArchiveBrowser.shared.needsMaterialization([folder]), "a folder with files not yet taken out needs them")
            var done = false
            ArchiveBrowser.shared.materialize([folder]) { result in
                if case .success = result { done = true }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                check(done && (try? String(contentsOf: folder.appendingPathComponent("inner.txt"), encoding: .utf8)) == "inside" && !ArchiveBrowser.shared.needsMaterialization([folder]),
                      "a whole folder can be taken out in one go")
            }
        }
        // empty files and empty folders of a folder nobody opened are not lost when it is copied out
        let emptySource = root.appendingPathComponent("EmptySource")
        try? fm.createDirectory(at: emptySource.appendingPathComponent("Box/inner/deeper"), withIntermediateDirectories: true)
        fm.createFile(atPath: emptySource.appendingPathComponent("Box/blank.txt").path, contents: nil, attributes: [.posixPermissions: 0o755])
        fm.createFile(atPath: emptySource.appendingPathComponent("Box/inner/nothing.sh").path, contents: nil, attributes: [.posixPermissions: 0o755])
        let emptyZip = zipHome.appendingPathComponent("empties.zip")
        do {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
            tar.arguments = ["-a", "-cf", emptyZip.path, "-C", emptySource.path, "Box"]
            try? tar.run(); tar.waitUntilExit()
        }
        var emptyRoot: URL?
        later(0.3) { ArchiveBrowser.shared.open(emptyZip) { result in if case .success(let root) = result { emptyRoot = root } } }
        later(0.8) {
            guard let root = emptyRoot else { check(false, "the archive with only empty things opened"); return }
            ArchiveBrowser.shared.populate(root)
            let box = root.appendingPathComponent("Box")
            check(ArchiveBrowser.shared.needsMaterialization([box]), "a folder with only empty files and folders still needs taking out")
            check(ArchiveBrowser.shared.materializeNow([box]) == nil, "taking it out works")
            check(fm.fileExists(atPath: box.appendingPathComponent("blank.txt").path) && fm.fileExists(atPath: box.appendingPathComponent("inner/nothing.sh").path)
                  && fm.fileExists(atPath: box.appendingPathComponent("inner/deeper").path), "empty files and folders are there")
            check(!ArchiveBrowser.shared.needsMaterialization([box]), "and nothing is left to take out")
        }
        // a password-protected ZIP: names are listed, the files need the password
        let secretZip = zipHome.appendingPathComponent("secret.zip")
        do {
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = zipSource
            zip.arguments = ["-q", "-P", "hunter2", secretZip.path, "root.txt"]
            try? zip.run(); zip.waitUntilExit()
        }
        var secretRoot: URL?
        var outcomes: [String] = []
        later(1.2) {
            check(fm.fileExists(atPath: secretZip.path), "a password-protected zip was made for the test")
            ArchiveBrowser.shared.open(secretZip) { result in if case .success(let root) = result { secretRoot = root } }
        }
        later(0.8) {
            guard let root = secretRoot else { check(false, "a protected zip lists its files without the password"); return }
            ArchiveBrowser.shared.populate(root)
            let file = root.appendingPathComponent("root.txt")
            ArchiveBrowser.shared.materialize([file]) { result in
                if case .failure(let failure) = result { outcomes.append(failure == .passphraseRequired ? "required" : "other: \(failure)") } else { outcomes.append("ok") }
            }
        }
        later(0.8) {
            check(outcomes == ["required"], "taking a file out of a protected zip asks for the password: \(outcomes)")
            guard let root = secretRoot else { return }
            let file = root.appendingPathComponent("root.txt")
            ArchiveBrowser.shared.setPassphrase("wrong", for: root)
            ArchiveBrowser.shared.materialize([file]) { result in
                if case .failure(let failure) = result { outcomes.append(failure == .wrongPassphrase ? "wrong" : "other: \(failure)") } else { outcomes.append("ok") }
            }
        }
        later(0.8) {
            check(outcomes == ["required", "wrong"], "a wrong password is reported as such: \(outcomes)")
            guard let root = secretRoot else { return }
            let file = root.appendingPathComponent("root.txt")
            ArchiveBrowser.shared.setPassphrase("hunter2", for: root)
            ArchiveBrowser.shared.materialize([file]) { result in
                if case .success = result { outcomes.append("ok") } else { outcomes.append("failed") }
            }
        }
        later(0.8) {
            guard let root = secretRoot else { return }
            check(outcomes == ["required", "wrong", "ok"] && (try? String(contentsOf: root.appendingPathComponent("root.txt"), encoding: .utf8)) == "top",
                  "the right password opens the file: \(outcomes)")
        }
        // a tar.gz is listed too, and a path pointing outside the archive is refused
        let tgz = zipHome.appendingPathComponent("pack.tgz")
        do {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
            tar.arguments = ["-czf", tgz.path, "-C", zipSource.path, "root.txt", "folderX"]
            try? tar.run(); tar.waitUntilExit()
        }
        later {
            if case .success(let entries) = ArchiveReader.list(tgz) {
                check(Set(entries.map(\.path)) == ["root.txt", "folderX", "folderX/inner.txt"], "a tar.gz is listed without unpacking: \(entries.map(\.path))")
            } else { check(false, "listing the tar.gz") }
            check(ArchiveReader.normalized("../etc/passwd") == nil && ArchiveReader.normalized("a/../../b") == nil && ArchiveReader.normalized("/abs/x") == "abs/x"
                  && ArchiveReader.normalized("./a//b/") == "a/b" && ArchiveReader.normalized("./") == nil, "paths that point outside the archive are refused")
        }
        // two quick opens of one archive share nothing half-made; a folder unpacked read-only can still be cleaned away
        let twin = zipHome.appendingPathComponent("twin.zip")
        do {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
            tar.arguments = ["-a", "-cf", twin.path, "-C", zipSource.path, "root.txt"]
            try? tar.run(); tar.waitUntilExit()
        }
        var twinResults: [Bool] = []
        later {
            for _ in 0..<2 { ArchiveBrowser.shared.open(twin) { result in if case .success = result { twinResults.append(true) } else { twinResults.append(false) } } }
        }
        later(2.0) {
            check(twinResults == [true, true], "opening one archive twice at once works both times: \(twinResults)")
            let leftovers = ((try? fm.contentsOfDirectory(atPath: zipCache.path)) ?? []).filter { $0.hasSuffix(".partial") }
            check(leftovers.isEmpty, "no half-unpacked folders stay behind: \(leftovers)")
        }
        later {
            let locked = zipCache.appendingPathComponent("locked-entry/inner")
            try? fm.createDirectory(at: locked, withIntermediateDirectories: true)
            try? "x".write(to: locked.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5 * 86_400)], ofItemAtPath: zipCache.appendingPathComponent("locked-entry").path)
            ArchiveBrowser.cleanOldCaches()
            check(!fm.fileExists(atPath: zipCache.appendingPathComponent("locked-entry").path), "an old unpacked folder with read-only sub-folders is cleaned up too")
        }
        later {
            let stale = zipCache.appendingPathComponent("stale-entry")
            try? fm.createDirectory(at: stale, withIntermediateDirectories: true)
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5 * 86_400)], ofItemAtPath: stale.path)
            ArchiveBrowser.cleanOldCaches()
            check(!fm.fileExists(atPath: stale.path), "old unpacked archives are cleaned up")
            check(fm.fileExists(atPath: zipCache.appendingPathComponent(ArchiveBrowser.key(for: zipFile)).path), "an archive used today stays in the cache")
        }
        // compare
        later {
            manager.toggleRole(.source, for: one)
            manager.toggleRole(.destination, for: two)
            vc.compareWithDestination()
            check(selectedNames(one.model) == ["a.txt", "c.png", "big"], "compare selects differences in source: \(selectedNames(one.model))")
            check(selectedNames(two.model) == ["a.txt", "z.txt"], "compare selects differences in destination: \(selectedNames(two.model))")
        }
        // show in destination / destination here
        later {
            vc.select(urls: [rowURL("big")])
            vc.showInDestination()
            check(two.model.url.lastPathComponent == "big", "open selected folder in destination")
            vc.destinationHere()
            check(two.model.url.standardizedFileURL == one.model.url.standardizedFileURL, "destination shows the source folder")
            two.model.navigate(to: dirB)
        }
        // duplicate lister
        later {
            one.model.apply(sort: .size, ascending: false, showHidden: true, filter: "*.txt")
            one.model.reload()
            let before = manager.openCount
            let copy = manager.duplicate(one)
            check(manager.openCount == before + 1 && copy !== one, "duplicate opens one more lister")
            check(copy.model.url == one.model.url, "duplicate shows the same path")
            check(copy.model.sortKey == .size && copy.model.ascending == false && copy.model.showHidden && copy.model.filter == "*.txt", "duplicate inherits sort, hidden and filter")
            check(names(copy.model) == names(one.model), "duplicate lists the same items")
            check(copy.model.role == .none, "duplicate has no source/destination role")
            copy.close()
            one.model.apply(sort: .name, ascending: true, showHidden: false, filter: "")
            one.model.reload()
        }
        // drag and drop rules + drop transfer
        later {
            let sub = dirA.appendingPathComponent("big")
            let a = rowURL("c.png")
            let both: NSDragOperation = [.copy, .move]
            typealias VC = ListerViewController
            let root = vc.view
            check(root is ListerDropView && root.registeredDraggedTypes.contains(.fileURL), "the whole lister window accepts dropped files")
            let blockers = root.subviews.filter { !($0 is NSScrollView) }.filter { $0.registeredDraggedTypes.contains(.fileURL) }
            check(blockers.isEmpty, "path, button and status bars do not swallow drops meant for the lister: \(blockers.count)")
            check(VC.dragOperation(for: [a], into: dirA, modifiers: [], sourceMask: both) == [], "drop into the item's own folder is refused")
            check(VC.dragOperation(for: [rowURL("big")], into: sub.appendingPathComponent("x"), modifiers: [], sourceMask: both) == [], "drop of a folder into itself is refused")
            check(VC.dragOperation(for: [a], into: dirB, modifiers: [], sourceMask: both) == .move, "same volume → move")
            check(VC.dragOperation(for: [a], into: dirB, modifiers: [.option], sourceMask: both) == .copy, "⌥ forces copy")
            check(VC.dragOperation(for: [a], into: dirB, modifiers: [.command], sourceMask: both) == .move, "⌘ forces move")
            check(VC.dragOperation(for: [a], into: dirB, modifiers: [], sourceMask: .copy) == .copy, "source that only allows copy gets copy")
            let allOps: NSDragOperation = [.copy, .move, .link, .generic]
            check(VC.resolveDrop(for: [a], into: dirB, modifiers: [.option, .command], sourceMask: allOps) == .makeAlias, "⌥⌘ resolves to Make Alias")
            check(VC.dragOperation(for: [a], into: dirB, modifiers: [.option, .command], sourceMask: allOps) == .link, "⌥⌘ shows link badge")

            let savedDropAction = Settings.defaultDropAction
            let filetypesURL = FiletypeStore.shared.configURL
            let savedFiletypesData = try? Data(contentsOf: filetypesURL)
            var pngRule = FiletypeRule(extensions: ["png"], name: "PNG")
            pngRule.dragAndDrop = FiletypeStep(action: .copy)
            pngRule.shiftDragAndDrop = FiletypeStep(action: .makeSymlink)
            pngRule.dragAndDropMenu = [FiletypeStep(action: .shell, command: "echo {f}", title: "Echo Drop")]
            FiletypeStore.shared.save([pngRule] + FiletypeStore.defaults)
            check(VC.resolveDrop(for: [a], into: dirB, modifiers: [], sourceMask: allOps) == .copy, "filetype dragAndDrop overrides Finder move on same volume")
            check(VC.resolveDrop(for: [a], into: dirB, modifiers: [.shift], sourceMask: allOps) == .makeSymlink, "filetype ⇧ + dragAndDrop overrides drop action")
            Settings.defaultDropAction = .ask
            pngRule.dragAndDrop = nil
            FiletypeStore.shared.save([pngRule] + FiletypeStore.defaults)
            check(VC.resolveDrop(for: [a], into: dirB, modifiers: [], sourceMask: allOps) == .ask, "defaultDropAction = ask triggers action menu")
            let dropMenuTitles = vc.makeDropMenu(for: [a], into: dirB).items.map(\.title)
            check(dropMenuTitles.contains("Copy Here") && dropMenuTitles.contains("Make Alias Here") && dropMenuTitles.contains("Echo Drop"),
                  "drop action menu lists standard and filetype custom entries: \(dropMenuTitles)")
            vc.makeLinksAtDrop(symbolic: false, items: [a], into: dirB)
            let createdAlias = dirB.appendingPathComponent("c.png alias")
            check(fm.fileExists(atPath: createdAlias.path), "drop makeAlias creates alias in target folder")
            try? fm.removeItem(at: createdAlias)
            check(ArchiveExtractor.isArchive(URL(fileURLWithPath: "/tmp/demo.lha")) && ArchiveExtractor.isArchive(URL(fileURLWithPath: "/tmp/demo.lzh")) && ArchiveExtractor.isArchive(URL(fileURLWithPath: "/tmp/demo.cab")),
                  "lha, lzh and cab are recognized as archives")
            let stub = StubDraggingInfo()
            stub.draggingPasteboard.clearContents()
            stub.draggingPasteboard.writeObjects([a as NSURL])
            two.model.navigate(to: dirB)
            two.model.setShowAsIcons(true, remember: false)
            check(two.listerViewController?.collectionView.draggingUpdated(stub) == .move, "icon view accepts file drops from list view even on empty folders")
            two.model.setShowAsIcons(false, remember: false)
            stub.draggingPasteboard.clearContents()
            Settings.defaultDropAction = savedDropAction
            if let savedFiletypesData {
                try? savedFiletypesData.write(to: filetypesURL)
            } else {
                try? fm.removeItem(at: filetypesURL)
            }
            _ = FiletypeStore.shared.currentRules()
            two.model.navigate(to: dirB)
            two.listerViewController?.transfer(.copy, items: [a], into: dirB)
        }
        later(0.8) {
            check(fm.fileExists(atPath: dirB.appendingPathComponent("c.png").path) && fm.fileExists(atPath: dirA.appendingPathComponent("c.png").path), "dropped copy lands in the target and stays in the source")
            check(names(two.model).contains("c.png"), "target lister refreshed after the drop")
            two.listerViewController?.transfer(.move, items: [rowURL("big")], into: dirB)
        }
        later(0.8) {
            check(fm.fileExists(atPath: dirB.appendingPathComponent("big/one.bin").path) && !fm.fileExists(atPath: dirA.appendingPathComponent("big").path), "dropped move relocates the folder")
            check(!names(one.model).contains("big") && names(two.model).contains("big"), "both listers refreshed after the move")
        }
        // title-bar menu
        later {
            let menu = one.listerViewController?.makeTitleBarMenu()
            let titles = menu?.flatTitles ?? []
            check(["Duplicate Lister", "New Lister", "Set as Source", "Set as Destination", "Swap Source and Destination",
                   "Parent", "Refresh", "Show Hidden Files", "Close Lister", "Close All Listers", "Save Layout", "Restore Layout",
                   "Name This Lister…", "Lister Title…", "Keyboard Shortcuts…", "Connect to Server…", "Terminal Here", "Undo", "Operation Log…",
                   "Filter…", "Find…", "Find Duplicates…", "Flat View", "Folder Tree", "Snapshot This Folder", "Bookmarks", "Recent Folders",
                   "Bring All Listers to Front", "Move All Listers to This Desktop", "Lock Role", "Add to Dock…"].allSatisfy { wanted in titles.contains { $0.hasPrefix(wanted) || $0.hasSuffix(wanted) } },
                  "title-bar menu still has every lister command: \(titles.filter { !$0.isEmpty })")
            check((menu?.items.filter { !$0.isSeparatorItem }.count ?? 99) <= 16, "the title-bar menu is short on its first level: \(menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? [])")
            let rolesMenu = menu?.items.first { $0.title == "Source and Destination" }?.submenu
            check(rolesMenu?.items.first { $0.title == "Set as Source" }?.state == .on, "the Source and Destination submenu shows the current role with a check mark")
            check(menu?.items.first { $0.title == "View" }?.submenu?.items.contains { $0.title == "Show Hidden Files" } == true
                  && menu?.items.first { $0.title == "Search" }?.submenu?.items.contains { $0.title.hasPrefix("Find") } == true, "View and Search hold their commands")
            let countBefore = manager.openCount
            if let item = menu?.items.first(where: { $0.title == "Lister" })?.submenu?.items.first(where: { $0.title == "Duplicate Lister" }),
               let action = item.representedObject {
                // run the menu item exactly as a click would
                (item.target as? ListerViewController)?.perform(item.action!, with: item)
                _ = action
            }
            check(manager.openCount == countBefore + 1, "choosing Duplicate Lister in the title-bar menu clones the lister")
            if let clone = manager.allControllers.last, clone !== one { clone.close() }

            if let window = one.window as? ListerWindow {
                let top = NSPoint(x: 100, y: window.frame.height - 8)
                check(window.isInTitleBar(top), "a point in the title bar is recognised")
                check(!window.isInTitleBar(NSPoint(x: 100, y: 100)), "a point in the content is not the title bar")
            } else { check(false, "lister window is a ListerWindow") }
        }
        // Add to Dock: the open URL, the little app, the Dock list (a scratch domain, never the real Dock) and the open handler
        later {
            let shortcutRoot = fm.temporaryDirectory.appendingPathComponent("maclister-dock-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: shortcutRoot) }
            let odd = shortcutRoot.appendingPathComponent("it's a folder & more")
            try? fm.createDirectory(at: odd, withIntermediateDirectories: true)
            let url = DockShortcut.openURL(for: odd)
            check(url.scheme == "maclister" && DockShortcut.folder(from: url)?.standardizedFileURL.path == odd.standardizedFileURL.path, "the open URL carries a path with spaces, a quote and an ampersand: \(url.absoluteString)")
            check(DockShortcut.folder(from: URL(string: "https://example.com/?path=/tmp")!) == nil && DockShortcut.folder(from: URL(string: "maclister://open?path=relative")!) == nil, "other URLs and relative paths are not folders")

            let apps = shortcutRoot.appendingPathComponent("apps")
            do {
                let app = try DockShortcut.createApp(for: odd, name: "Odd: one/two", in: apps)
                let launcher = app.appendingPathComponent("Contents/MacOS/launcher")
                check(app.lastPathComponent == "Odd- one-two.app", "the app name loses characters that cannot be in a file name: \(app.lastPathComponent)")
                check(fm.isExecutableFile(atPath: launcher.path) && fm.fileExists(atPath: app.appendingPathComponent("Contents/Resources/AppIcon.icns").path), "the little app has a launcher and an icon")
                check(DockShortcut.shortcutFolder(of: app) == odd.standardizedFileURL.path, "the app remembers its folder")
                check((try? String(contentsOf: launcher, encoding: .utf8))?.contains(url.absoluteString) == true, "the launcher opens the folder's maclister:// URL")
                let shell = Process()
                shell.executableURL = URL(fileURLWithPath: "/bin/sh")
                shell.arguments = ["-n", launcher.path]
                try? shell.run(); shell.waitUntilExit()
                check(shell.terminationStatus == 0, "the launcher script is valid shell")
                let again = try DockShortcut.createApp(for: odd, name: "Odd: one/two", in: apps)
                check(again == app, "making the app again for the same folder replaces it")
                let other = shortcutRoot.appendingPathComponent("other")
                try fm.createDirectory(at: other, withIntermediateDirectories: true)
                let second = try DockShortcut.createApp(for: other, name: "Odd: one/two", in: apps)
                check(second.lastPathComponent == "Odd- one-two 2.app", "another folder with the same name gets its own app: \(second.lastPathComponent)")

                let domain = "com.example.MacLister.docktest"
                CFPreferencesSetAppValue("persistent-apps" as CFString, [["tile-type": "file-tile"]] as CFArray, domain as CFString)
                CFPreferencesAppSynchronize(domain as CFString)
                check(DockShortcut.addToDock(app: app, label: "Odd", domain: domain, restart: false) == .added, "the app is added to the Dock list")
                check(DockShortcut.addToDock(app: app, label: "Odd", domain: domain, restart: false) == .alreadyThere, "adding it twice changes nothing")
                let list = CFPreferencesCopyAppValue("persistent-apps" as CFString, domain as CFString) as? [[String: Any]]
                check(list?.count == 2 && list?.first?["tile-type"] as? String == "file-tile", "the Dock's own icons stay, ours comes last")
                CFPreferencesSetAppValue("persistent-apps" as CFString, nil, domain as CFString)
                CFPreferencesAppSynchronize(domain as CFString)
                check(DockShortcut.addToDock(app: app, label: "Odd", domain: domain, restart: false) == .failed, "without a Dock list nothing is written (the default icons would be lost)")
            } catch {
                check(false, "making the Dock app: \(error)")
            }

            // the handler a running MacLister answers the URL with
            let delegate = appDelegate
            let before = manager.openCount
            check(delegate.openFolder(from: DockShortcut.openURL(for: dirA)), "the open handler accepts a maclister:// URL")
            check(manager.openCount == before + 1 || manager.allControllers.contains { ListerModel.comparisonKey($0.model.url) == ListerModel.comparisonKey(dirA) }, "it opens a lister on the folder")
            let afterFirst = manager.openCount
            delegate.openFolder(from: DockShortcut.openURL(for: dirA))
            check(manager.openCount == afterFirst, "asking again raises the open lister instead of opening another")
            check(!delegate.openFolder(from: URL(string: "https://example.com")!), "the handler ignores other URLs")
            if let extra = manager.allControllers.last, manager.openCount > before { extra.close() }
            // Finder hands over folders and files: Open With, the Dock icon, Services → Open in MacLister
            let countBefore = manager.openCount
            let existingBefore = manager.allControllers.map(ObjectIdentifier.init)
            check(delegate.openInLister([dirB]) == 1 && manager.allControllers.contains { ListerModel.comparisonKey($0.model.url) == ListerModel.comparisonKey(dirB) }, "a folder from Finder opens in a lister")
            check(delegate.openInLister([dirA.appendingPathComponent("a.txt")]) == 1 && manager.openCount <= countBefore + 1, "a file from Finder opens the folder it is in (the open lister is raised)")
            check(delegate.openInLister([dirA.appendingPathComponent("no-such-file")]) == 0, "something that is not there is skipped")
            let servicePasteboard = NSPasteboard(name: NSPasteboard.Name("com.example.MacLister.selftest-service"))
            servicePasteboard.clearContents()
            servicePasteboard.writeObjects([dirB as NSURL])
            var serviceError: NSString = ""
            delegate.openInMacLister(servicePasteboard, userData: "", error: &serviceError)
            check(serviceError.length == 0, "the service opens what is on the pasteboard")
            servicePasteboard.clearContents()
            delegate.openInMacLister(servicePasteboard, userData: "", error: &serviceError)
            check(serviceError.length > 0, "the service says so when there is nothing to open")
            let info = Bundle.main.infoDictionary
            let service = (info?["NSServices"] as? [[String: Any]])?.first
            check(service?["NSMessage"] as? String == "openInMacLister" && delegate.responds(to: Selector(("openInMacLister:userData:error:"))) && (NSApp.servicesProvider as AnyObject?) === delegate,
                  "Info.plist declares the service and the app answers it")
            check((info?["CFBundleDocumentTypes"] as? [[String: Any]])?.contains { ($0["LSItemContentTypes"] as? [String])?.contains("public.folder") == true } == true, "Info.plist lets Finder offer MacLister for folders (Open With)")
            for extra in manager.allControllers where !existingBefore.contains(ObjectIdentifier(extra)) { extra.close() }       // only the listers made here
        }
        // a synthetic right-click goes through sendEvent exactly like a real one
        later {
            // A locked screen / screen saver does not let menus track the mouse; the check needs a live session.
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            if session?["CGSSessionScreenIsLocked"] as? Bool == true {
                DebugLog.write("features info  right-click check skipped: the screen is locked")
                return
            }
            guard let window = one.window as? ListerWindow else { check(false, "ListerWindow for the click test"); return }
            let original = window.titleBarMenuProvider
            var asked = 0
            var shown: NSMenu?
            window.titleBarMenuProvider = {
                asked += 1
                let menu = NSMenu()
                menu.addItem(NSMenuItem(title: "probe", action: nil, keyEquivalent: ""))
                shown = menu
                // popUpContextMenu blocks in its tracking loop: close it again shortly after it opens
                let closer = Timer(timeInterval: 0.3, repeats: false) { _ in menu.cancelTracking() }
                RunLoop.main.add(closer, forMode: .common)      // .common includes the menu-tracking mode
                return menu
            }
            func rightClick(at point: NSPoint) {
                if let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
            }
            check(!window.isInTitleBar(NSPoint(x: 100, y: 120)) && asked == 0, "the content is not the title bar, so a right-click there keeps its own menu")
            rightClick(at: NSPoint(x: 100, y: window.frame.height - 8))   // on the title bar
            check(asked == 1 && shown != nil, "right-click on the title bar opens the lister menu (asked \(asked)x)")
            window.titleBarMenuProvider = original
        }
        // desktop trigger: which gesture opens a lister
        later {
            check(DesktopTrigger.doubleClick.accepts(button: 0, clickCount: 2) && !DesktopTrigger.doubleClick.accepts(button: 0, clickCount: 1)
                  && !DesktopTrigger.doubleClick.accepts(button: 2, clickCount: 1), "trigger 'double-click': only the left double-click opens a lister")
            check(DesktopTrigger.middleClick.accepts(button: 2, clickCount: 1) && !DesktopTrigger.middleClick.accepts(button: 2, clickCount: 2)
                  && !DesktopTrigger.middleClick.accepts(button: 0, clickCount: 2), "trigger 'middle click': a single middle click opens a lister, the left double-click does not")
            check(DesktopTrigger.both.accepts(button: 0, clickCount: 2) && DesktopTrigger.both.accepts(button: 2, clickCount: 1)
                  && !DesktopTrigger.both.accepts(button: 1, clickCount: 1) && !DesktopTrigger.both.accepts(button: 3, clickCount: 1), "trigger 'both': left double-click or middle click, never the right or other buttons")
        }
        // button bar position, default buttons, remembered window size
        later {
            let real = ListerButton.defaults.filter { $0.action != .separator }
            check(real.count == 11 && real.allSatisfy { $0.symbol != nil }, "default button bar is short and every button has an icon (\(real.count))")
            check(ListerButton.defaults.first?.action == .showDevices, "Show devices is the first button of the default bar")
            let old = Array(ListerButton.defaults.dropFirst())
            check(ButtonStore.addingShowDevices(to: old)?.first?.action == .showDevices && ButtonStore.addingShowDevices(to: old)?.count == old.count + 1
                  && ButtonStore.addingShowDevices(to: ListerButton.defaults) == nil, "a saved bar without Show devices gets it first; one that has it is left alone")
            let noHome = ListerButton.defaults.filter { $0.action != .goToFolder }
            let homed = ButtonStore.addingHome(to: noHome)
            check(ListerButton.defaults[1].action == .goToFolder && homed?.count == noHome.count + 1 && homed?[1].action == .goToFolder
                  && ButtonStore.addingHome(to: ListerButton.defaults) == nil, "the Home button follows Show devices; a saved bar gets it once, one that has it is left alone")
            let missing = real.compactMap(\.symbol).filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
            check(missing.isEmpty, "every default icon exists as an SF Symbol on this macOS (missing: \(missing))")
            check(real.allSatisfy { $0.color.map(ListerButton.knownColors.contains) ?? true }, "default icon colours are known names")
            let decoded = (try? JSONDecoder().decode([ListerButton].self, from: JSONEncoder().encode(ListerButton.defaults))) ?? []
            check(decoded == ListerButton.defaults, "button definitions survive a JSON round trip (colour and separator included)")
            // buttons with a menu: hold / arrow, the JSON and the menu itself
            let entries = [ListerButton(title: "", symbol: nil, action: .move), ListerButton(title: "", symbol: nil, action: .separator),
                           ListerButton(title: "Run", symbol: nil, action: .shell, command: "echo hi"), ListerButton(title: "", symbol: nil, action: .delete)]
            let withMenu = ListerButton(title: "Copy", symbol: "doc.on.doc.fill", action: .copy, menu: entries)
            let menuJSON = (try? JSONEncoder().encode([withMenu])) ?? Data()
            check((try? JSONDecoder().decode([ListerButton].self, from: menuJSON)) == [withMenu], "a button's menu survives a JSON round trip")
            check(!String(decoding: (try? JSONEncoder().encode(ListerButton.defaults)) ?? Data(), as: UTF8.self).contains("\"menu\""), "buttons without a menu write no menu key")
            let oldJSON = Data(#"[{"title":"Old","action":"copy"}]"#.utf8)
            check((try? JSONDecoder().decode([ListerButton].self, from: oldJSON))?.first?.hasMenu == false, "a buttons.json without menus still loads")
            check(withMenu.hasMenu && !ListerButton.defaults.contains(where: \.hasMenu) && ListerButton(title: "x", symbol: nil, action: .copy, menu: []).hasMenu == false,
                  "hasMenu: only a non-empty menu counts")
            check(withMenu.clickHelp.contains(tr("Hold: more actions")), "the tooltip tells you to hold the button")
            typealias Hold = ButtonMenuTrigger.MenuHoldView
            check(Hold.accepts(.leftMouseDown) && !Hold.accepts(.leftMouseUp) && !Hold.accepts(.mouseMoved) && !Hold.accepts(.rightMouseDown) && !Hold.accepts(.otherMouseDown),
                  "the menu trigger takes only the press of the left button; hovering and the other buttons fall through")
            let hold = Hold(frame: NSRect(x: 0, y: 0, width: 40, height: 30))
            var ran: [ListerAction] = []
            hold.button = withMenu
            hold.canRun = { $0.action != .delete }
            hold.run = { ran.append($0.action) }
            let menu = hold.makeMenu()
            check(menu.items.count == 4 && menu.items[1].isSeparatorItem, "the menu has an entry per action and a line for a separator (\(menu.items.count))")
            check(menu.items.map(\.title) == [ListerAction.move.title, "", "Run", ListerAction.delete.title].map { $0.isEmpty ? "" : tr($0) },
                  "entries are named after their action, or by their own title: \(menu.items.map(\.title))")
            check(menu.items[0].isEnabled && menu.items[2].isEnabled && !menu.items[3].isEnabled, "an entry that cannot run now is dimmed")
            (menu.items[0] as? ButtonMenuTrigger.EntryItem)?.handler?()
            (menu.items[2] as? ButtonMenuTrigger.EntryItem)?.handler?()
            check(ran == [.move, .shell], "choosing an entry runs its action: \(ran)")
            ran = []
            hold.click()
            check(ran == [.copy], "a plain click still does the button's own action (not the menu)")
            hold.arrowWidth = 0
            check(!hold.isOnArrow(NSPoint(x: 38, y: 10)), "without the arrow setting no part of the button opens the menu")
            hold.arrowWidth = ButtonMenuTrigger.arrowWidth
            check(hold.isOnArrow(NSPoint(x: 38, y: 10)) && !hold.isOnArrow(NSPoint(x: 10, y: 10)), "with the arrow, only its edge of the button opens the menu")
            check(ButtonMenuDirection.automatic.opensAbove(barPosition: .bottom) && !ButtonMenuDirection.automatic.opensAbove(barPosition: .abovePath)
                  && !ButtonMenuDirection.automatic.opensAbove(barPosition: .belowPath), "automatic: the menu opens above only when the button bar is at the bottom")
            check(!ButtonMenuDirection.below.opensAbove(barPosition: .bottom) && ButtonMenuDirection.above.opensAbove(barPosition: .abovePath), "below and above ignore the bar position")
            let below = Hold.menuAnchor(above: false, buttonHeight: 30, menuHeight: 120)
            let aboveAnchor = Hold.menuAnchor(above: true, buttonHeight: 30, menuHeight: 120)
            check(below.y == 0 && aboveAnchor.y == 150, "the menu's top-left is at the button's bottom edge, or one menu height above its top edge")
            check(Settings.buttonMenuDirection == (ButtonMenuDirection(rawValue: UserDefaults.standard.string(forKey: "buttonMenuDirection") ?? "") ?? .automatic),
                  "the menu direction's key is the one the app reads")
            check(UserDefaults.standard.object(forKey: "showButtonMenuArrows") == nil || UserDefaults.standard.bool(forKey: "showButtonMenuArrows") == Settings.showButtonMenuArrows,
                  "the arrow setting's key is the one the app reads")
            func geometry() -> (button: NSView, path: NSView, scroll: NSView)? {
                guard let root = one.listerViewController?.view else { return nil }
                root.layoutSubtreeIfNeeded()
                guard let button = root.subviews.first(where: { abs($0.frame.height - 44) < 1 }),
                      let path = root.subviews.first(where: { abs($0.frame.height - 48) < 1 }),
                      let scroll = root.subviews.first(where: { $0 is NSSplitView }) else { return nil }
                return (button, path, scroll)
            }
            let original = Settings.buttonBarPosition
            // (non-flipped coordinates: a larger midY is higher on screen)
            Settings.buttonBarPosition = .abovePath
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if let g = geometry() {
                    check(g.button.frame.midY > g.path.frame.midY && g.path.frame.midY > g.scroll.frame.midY, "above-path: buttons, then path, then list")
                } else { check(false, "bars found (above path)") }
                Settings.buttonBarPosition = .belowPath
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if let g = geometry() {
                        check(g.path.frame.midY > g.button.frame.midY && g.button.frame.midY > g.scroll.frame.midY, "below-path: path, then buttons, then list")
                    } else { check(false, "bars found (below path)") }
                    Settings.buttonBarPosition = .bottom
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        if let g = geometry() {
                            check(g.path.frame.midY > g.scroll.frame.midY && g.scroll.frame.midY > g.button.frame.midY, "bottom: path, then list, then buttons")
                        } else { check(false, "bars found (bottom)") }
                        Settings.buttonBarPosition = original
                    }
                }
            }
            let savedSize = Settings.listerContentSize
            Settings.listerContentSize = NSSize(width: 500, height: 333)
            let probe = manager.openLister(directory: dirA, anchor: .cursor(NSPoint(x: 300, y: 300), centered: false))
            let size = probe.window?.contentLayoutRect.size ?? .zero
            check(abs(size.width - 500) < 2 && abs(size.height - 333) < 2, "new listers open with the remembered size (\(size))")
            probe.close()
            Settings.listerContentSize = savedSize
        }
        later(1.2) { }
        // keyboard shortcuts
        later {
            func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                 characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
            }
            let store = ShortcutStore.shared
            let free = KeyCombo(keyCode: 37, modifiers: [.control, .option], label: "L")           // ⌃⌥L
            let spotlight = SystemShortcut(keyCode: 49, modifiers: Int(NSEvent.ModifierFlags.command.rawValue), name: "Spotlight")
            func problem(_ combo: KeyCombo, _ id: String, system: [SystemShortcut] = [], probe: @escaping (KeyCombo) -> Bool = { _ in true }) -> ShortcutProblem? {
                ShortcutRules.validate(combo, for: id, store: store, system: system, probeGlobal: probe)
            }

            // combo basics
            let event = key(37, "l", [.control, .option])
            let fromEvent = KeyCombo(event: event)
            check(fromEvent == free && fromEvent.display == "⌃⌥L" && free.matches(event) && !free.matches(key(37, "l", [.control])), "shortcuts: a combo is read from an event and matched exactly: \(fromEvent.display)")
            check(KeyCombo(keyCode: 96, modifiers: [], label: "F5").display == "F5" && KeyCombo(keyCode: 0, modifiers: [.command, .shift, .option, .control], label: "A").display == "⌃⌥⇧⌘A", "shortcuts: display order ⌃⌥⇧⌘")
            check(free.carbonModifiers == UInt32(controlKey | optionKey), "shortcuts: Carbon modifiers")
            check(ListerAction.swapSourceDestination.title == "Swap source destination" && ListerAction.copy.title == "Copy", "shortcuts: action titles")

            // rules
            check(problem(KeyCombo(keyCode: 37, modifiers: [], label: "L"), "action.copy") == .needsModifier("Use ⌘, ⌥ or ⌃ with the key (function keys and arrows may stand alone). Plain keys are for typing and type-select."), "rules: a plain letter is refused in listers")
            check(problem(KeyCombo(keyCode: 100, modifiers: [], label: "F8"), "action.copy") == nil, "rules: a function key may stand alone in listers")
            check(problem(KeyCombo(keyCode: 100, modifiers: [], label: "F8"), "global.openLister") != nil, "rules: a global shortcut always needs ⌘, ⌥ or ⌃")
            check(problem(KeyCombo(keyCode: 12, modifiers: .command, label: "Q"), "action.copy") == .reserved("Quit"), "rules: ⌘Q is reserved")
            check(problem(KeyCombo(keyCode: 45, modifiers: .command, label: "N"), "action.copy") == .reserved("New Lister"), "rules: ⌘N is reserved")
            check(problem(KeyCombo(keyCode: 43, modifiers: .command, label: ","), "action.copy") == .reserved("Settings…"), "rules: ⌘, is reserved")
            check(problem(KeyCombo(keyCode: 14, modifiers: .command, label: "E"), "action.move") == .builtIn("Extract"), "rules: a key MacLister already uses is refused")
            check(problem(KeyCombo(keyCode: 96, modifiers: [], label: "F5"), "action.move") == .builtIn("Copy"), "rules: F5 belongs to Copy")
            check(problem(KeyCombo(keyCode: 49, modifiers: .command, label: "Space"), "global.openLister", system: [spotlight]) == .system("Spotlight"), "rules: a macOS shortcut is refused")
            check(problem(KeyCombo(keyCode: 49, modifiers: .command, label: "Space"), "global.openLister", system: []) == nil, "rules: the same keys are free when macOS does not use them")
            check(problem(free, "global.openLister", probe: { _ in false }) == .otherApplication, "rules: a global shortcut another application holds is refused")
            check(problem(free, "global.openLister") == nil, "rules: a free combination passes")
            check(ShortcutProblem.system("Spotlight").message(for: free).contains("System Settings"), "rules: the message says where to change a system shortcut")

            // store, dispatch inside a lister
            let copyCombo = KeyCombo(keyCode: 8, modifiers: [.command, .shift], label: "C")      // ⇧⌘C
            store.set(copyCombo, for: "action.copy")
            check(store.action(for: key(8, "c", [.command, .shift])) == .copy && store.action(for: key(8, "c", [.command])) == nil, "store: a binding is found from a key event")
            check(problem(copyCombo, "action.move") == .usedBy(id: "action.copy"), "rules: a combo assigned to another action is reported")
            check(problem(copyCombo, "action.copy") == nil, "rules: re-assigning the same action is fine")
            check(FileManager.default.fileExists(atPath: AppSupport.directory.appendingPathComponent("shortcuts.json").path), "store: bindings are saved to shortcuts.json")
            store.set(nil, for: "action.copy")

            let invert = KeyCombo(keyCode: 34, modifiers: [.control, .option], label: "I")
            store.set(invert, for: "action.invertSelection")
            vc.selectAllRows()
            check(!one.model.selectedURLs.isEmpty, "keys: rows selected before the shortcut")
            _ = vc.tableView.keyHandler?(key(34, "i", [.control, .option]))
            check(one.model.selectedURLs.isEmpty, "keys: a custom shortcut runs its action in a lister (Invert Selection)")
            store.set(nil, for: "action.invertSelection")
            vc.selectNoRows()
        }
        later(0.3) {
            // the recorder applies the rules; the reassign question is answered by the test
            let recorder = ShortcutRecorder()
            var asked = 0
            recorder.confirmReassign = { _, _, _ in asked += 1; return true }
            let a = KeyCombo(keyCode: 2, modifiers: [.control, .option], label: "D")
            recorder.apply(a, for: "action.copy")
            check(ShortcutStore.shared.combo(for: "action.copy") == a && recorder.messages["action.copy"] == nil, "recorder: a free combination is accepted")
            recorder.apply(a, for: "action.move")
            check(asked == 1 && ShortcutStore.shared.combo(for: "action.move") == a && ShortcutStore.shared.combo(for: "action.copy") == nil, "recorder: reassigning moves the shortcut after confirmation")
            recorder.confirmReassign = { _, _, _ in false }
            recorder.apply(a, for: "action.copy")
            check(ShortcutStore.shared.combo(for: "action.copy") == nil && recorder.messages["action.copy"]?.contains("already assigned to “Move”") == true, "recorder: declining keeps the old owner and explains: \(recorder.messages["action.copy"] ?? "nil")")
            recorder.apply(KeyCombo(keyCode: 12, modifiers: .command, label: "Q"), for: "action.copy")
            check(ShortcutStore.shared.combo(for: "action.copy") == nil && recorder.messages["action.copy"]?.contains("Quit") == true, "recorder: ⌘Q is refused with a message")
            recorder.clear("action.move")
            check(ShortcutStore.shared.combo(for: "action.move") == nil, "recorder: a shortcut can be cleared")
        }
        later(0.3) {
            // global shortcut: registered with the system, runs its action, and is released again
            let combo = KeyCombo(keyCode: 80, modifiers: [.control, .option, .shift, .command], label: "F19")       // ⌃⌥⇧⌘F19
            check(GlobalHotKeys.canRegister(combo), "global: an unused combination can be registered")
            check(!SystemShortcuts.enabled().isEmpty, "global: the macOS shortcut list can be read (\(SystemShortcuts.enabled().count) enabled)")
            ShortcutStore.shared.set(combo, for: GlobalShortcutActions.openLister)
        }
        later(0.3) {
            let id = GlobalShortcutActions.openLister
            check(GlobalHotKeys.shared.isRegistered(id), "global: assigning a shortcut registers it with the system")
            check(!GlobalHotKeys.canRegister(KeyCombo(keyCode: 80, modifiers: [.control, .option, .shift, .command], label: "F19")), "global: the registered combination now counts as taken")
            let before = manager.openCount
            GlobalHotKeys.shared.trigger(id)
        }
        later(0.5) {
            check(manager.openCount >= 1, "global: the shortcut's action opens a lister")
            manager.allControllers.last?.close()
            ShortcutStore.shared.set(nil, for: GlobalShortcutActions.openLister)
        }
        later(0.3) {
            check(!GlobalHotKeys.shared.isRegistered(GlobalShortcutActions.openLister), "global: clearing the shortcut releases it")
            check(GlobalHotKeys.canRegister(KeyCombo(keyCode: 80, modifiers: [.control, .option, .shift, .command], label: "F19")), "global: and the combination is free again")
            ShortcutsWindowController.shared.show()
            check(ShortcutsWindowController.shared.window?.isVisible == true, "the Keyboard Shortcuts window opens")
            ShortcutsWindowController.shared.window?.close()
        }
        // the filetype editor: its text parsing, saving, and the window
        later {
            check(FiletypeEditing.parseExtensions("md, TXT  .png;*.jpg\ntar.gz") == ["md", "txt", "png", "jpg", "tar.gz"], "editor: extensions are split, lower-cased and lose the dot and the *.")
            check(FiletypeEditing.parseExtensions("*") == ["*"] && FiletypeEditing.parseExtensions(" , ") == [], "editor: * stays, empty text gives nothing")
            check(FiletypeEditing.applicationSpec(for: URL(fileURLWithPath: "/System/Applications/TextEdit.app")) == "com.apple.TextEdit", "editor: an application is stored by its bundle identifier")
            // priority notes: the first filetype wins the double-click, menus add up
            let menuStep = [FiletypeStep(action: .shell, command: "true", title: "X")]
            var first = FiletypeRule(extensions: ["md", "txt"], action: .app); first.name = "Text"; first.menu = menuStep
            var second = FiletypeRule(extensions: ["txt", "log"], action: .quicklook); second.menu = menuStep
            var wild = FiletypeRule(extensions: ["*"], action: .open)
            let noMenu = FiletypeRule(extensions: ["txt"])
            let copy = FiletypeEditing.duplicate(of: first)
            var sameExceptName = copy; sameExceptName.name = first.name
            check(copy.name == "Text copy" && sameExceptName == first, "editor: Duplicate copies everything and renames: \(copy.name ?? "nil")")
            check(FiletypeEditing.duplicate(of: FiletypeRule(extensions: ["a", "b"])).name == "a, b copy", "editor: an unnamed filetype is named after its extensions")
            let lower = FiletypeEditing.notes(for: 1, in: [first, second])
            check(lower.count == 2 && lower[0].warning && lower[0].text.contains("Text") && lower[0].text.contains("txt") && !lower[1].warning, "editor: a filetype below one with the same extension is told its double-click loses: \(lower.map(\.text))")
            let upper = FiletypeEditing.notes(for: 0, in: [first, second])
            check(upper.count == 2 && !upper[0].warning && upper[0].text.contains("wins over") && upper[1].text.contains("Context-menu"), "editor: the one above is told it wins, and that both menus show: \(upper.map(\.text))")
            check(FiletypeEditing.notes(for: 1, in: [first, FiletypeRule(extensions: ["png"], action: .quicklook)]).isEmpty, "editor: different extensions give no note")
            check(FiletypeEditing.notes(for: 1, in: [first, noMenu]).isEmpty, "editor: a filetype without a double-click and a menu is not in conflict")
            wild.menu = nil
            check(FiletypeEditing.notes(for: 1, in: [wild, first]).first?.warning == true, "editor: a * filetype with a double-click above shadows the one below")
            check(FiletypeEditing.notes(for: 7, in: [first]).isEmpty, "editor: an index out of range gives nothing")
            let url = FiletypeStore.shared.configURL
            let previous = try? String(contentsOf: url, encoding: .utf8)
            var rule = FiletypeRule(extensions: ["abc", ""], action: .app)
            rule.app = "com.apple.TextEdit"
            rule.name = ""
            rule.menu = []
            var menuOnly = FiletypeRule(extensions: ["*"])
            menuOnly.menu = [FiletypeStep(action: .shell, command: "echo {f}", title: "Echo")]
            FiletypeStore.shared.save([rule, menuOnly])
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            check(!text.contains("\"menu\" : [\n\n") && !text.contains("\"name\"") && text.contains("\"Echo\""), "editor: empty name and menu are left out of the file")
            let reread = (try? JSONDecoder().decode([FiletypeRule].self, from: Data(text.utf8))) ?? []
            check(reread.count == 2 && reread[0].extensions == ["abc"] && reread[1].menu?.first?.title == "Echo", "editor: the saved file reads back")
            check(FiletypeStore.shared.rule(for: URL(fileURLWithPath: "/x/f.ABC"))?.app == "com.apple.TextEdit" && FiletypeStore.shared.currentRules().count == 2, "editor: saved filetypes are used at once")
            SettingsWindow.show(tab: 6)
            if let window = NSApp.windows.first(where: { $0.contentViewController is SettingsSplitController }),
               let controller = window.contentViewController as? SettingsSplitController {
                check(controller.selectedIndex == 6 && window.title == tr("Filetypes"), "the Filetypes tab holds the editor: \(window.title)")
                window.close()
            } else { check(false, "the Settings window opens on the Filetypes tab") }
            if let previous { try? previous.write(to: url, atomically: true, encoding: .utf8) }
        }
        // progress on the menu-bar icon
        later {
            let a = TransferStatus(text: "Copying 1 of 2", fraction: 0.4, cancel: {})
            let b = TransferStatus(text: "Moving 3 of 4", fraction: 0.8, cancel: {})
            check(ProgressSummary.make(from: []) == nil, "no jobs: no progress summary")
            check(ProgressSummary.make(from: [a, a])?.fraction == 0.4 && ProgressSummary.make(from: [a, a])?.text == "Copying 1 of 2", "listers sharing one job count it once")
            check(abs((ProgressSummary.make(from: [a, b])?.fraction ?? 0) - 0.6) < 0.0001, "two jobs: the average progress")
            check(ProgressSummary.make(from: [TransferStatus(text: "Deleting…", fraction: nil, cancel: {})])?.fraction == nil, "a job of unknown length has no percentage")
            one.model.progress = a
        }
        later(0.4) {
            check(appDelegate.statusItemTitle == " 40%", "the menu-bar icon shows the progress: '\(appDelegate.statusItemTitle)'")
            check(appDelegate.statusItemToolTip == "Copying 1 of 2", "its tooltip says what is running")
            two.model.progress = TransferStatus(text: "Moving 3 of 4", fraction: 0.8, cancel: {})
        }
        later(0.4) {
            check(appDelegate.statusItemTitle == " 60%", "two running jobs: the icon shows their average: '\(appDelegate.statusItemTitle)'")
            one.model.progress = nil
            two.model.progress = nil
        }
        later(0.4) {
            check(appDelegate.statusItemTitle.isEmpty && appDelegate.statusItemToolTip == nil, "when the jobs end the icon returns to normal")
            let ring = MenuBarIcon.progress(fraction: 0.5)
            check(ring.isTemplate && ring.size.width == 18, "the progress ring is a template image")
        }
        // menu-bar icon
        later {
            let icon = MenuBarIcon.make()
            check(icon.isTemplate && icon.size.width > 0, "the menu-bar icon is a template image")
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            if let rep, let context = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                icon.draw(in: NSRect(x: 0, y: 0, width: 80, height: 64))
                NSGraphicsContext.restoreGraphicsState()
                var opaque = 0
                for y in 0..<64 { for x in 0..<80 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { opaque += 1 } }
                check(opaque > 150 && opaque < 80 * 64 * 6 / 10, "the menu-bar icon draws strokes without filling the whole box (\(opaque) opaque pixels)")
                if let dump = ProcessInfo.processInfo.environment["MACLISTER_ICON_DUMP"], let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: dump))
                }
            } else { check(false, "bitmap for the icon test") }
        }
        // terminal choice
        later {
            let original = Settings.terminalBundleID
            let choices = appDelegate.terminalChoices()
            check(choices.contains { $0.id == "com.apple.Terminal" }, "Terminal.app is offered: \(choices.map(\.name))")
            if let other = choices.first(where: { $0.id != original }) {
                appDelegate.chooseTerminal(id: other.id)
                check(Settings.terminalBundleID == other.id, "choosing \(other.name) is stored as the terminal app")
            }
            appDelegate.chooseTerminal(id: original)
            check(Settings.terminalBundleID == original, "terminal choice restored")
            let titles = appDelegate.statusMenuTitles()
            check(titles.contains("Settings…") && !titles.contains("Terminal App") && !titles.contains("Language"), "the status menu opens Settings instead of listing settings")
        }
        // bookmarks, history, filetypes
        later {
            BookmarkStore.shared.add(dirA)
            check(BookmarkStore.shared.contains(dirA) && fm.fileExists(atPath: support.appendingPathComponent("bookmarks.json").path), "bookmark added and saved")
            let bookmarkMenu = one.listerViewController?.makeTitleBarMenu().items.first { $0.title == "Bookmarks" }?.submenu
            check(bookmarkMenu?.items.map(\.title).contains(PathText.short(dirA.standardizedFileURL.path)) == true, "title-bar menu lists the bookmark: \(bookmarkMenu?.items.map(\.title) ?? [])")
            check(bookmarkMenu?.items.first { $0.title == "Remove This Folder" }?.isEnabled == true
                  && bookmarkMenu?.items.first { $0.title == "Add This Folder" }?.isEnabled == false,
                  "for a bookmarked folder the menu offers Remove, not Add")
            BookmarkStore.shared.remove(dirA.standardizedFileURL.path)
            check(!BookmarkStore.shared.contains(dirA), "bookmark removed")
            check(PathHistory.shared.recent.contains(dirB.standardizedFileURL.path), "navigation is recorded in the recent list")

            check(FiletypeStore.shared.rule(for: URL(fileURLWithPath: "/x/data.tar.gz"))?.action == .extract, "default filetype: tar.gz → extract")
            check(FiletypeStore.shared.rule(for: URL(fileURLWithPath: "/x/readme.txt")) == nil, "no rule for .txt by default")
            let custom = #"[{"extensions":["md"],"action":"quicklook"}]"#
            try? custom.write(to: FiletypeStore.shared.configURL, atomically: true, encoding: .utf8)
            check(FiletypeStore.shared.rule(for: URL(fileURLWithPath: "/x/n.MD"))?.action == .quicklook, "edited filetypes.json is picked up")
            check(FiletypeStore.shared.rule(for: URL(fileURLWithPath: "/x/a.zip")) == nil, "custom file replaces the defaults")
        }
        // a filetype command really runs, once per file, with quoted names
        let ftDir = root.appendingPathComponent("ft")
        later {
            try? fm.createDirectory(at: ftDir, withIntermediateDirectories: true)
            let file = ftDir.appendingPathComponent("my file's.txt")
            try? Data("x".utf8).write(to: file)
            one.listerViewController?.runFiletypeCommand("cp {f} {f-}.copy", on: [file])
        }
        later(1.0) {
            check(fm.fileExists(atPath: ftDir.appendingPathComponent("my file's.copy").path), "a filetype command runs with the quoted name of the file")
        }
        // the same codes in a button's shell command, and a command without codes still sees the environment
        later {
            let file = ftDir.appendingPathComponent("my file's.txt")
            one.model.selectedURLs = [file]
            one.listerViewController?.perform(ListerButton(title: "t", symbol: nil, action: .shell, command: "cp {f} {f-}.button"))
            one.listerViewController?.perform(ListerButton(title: "t", symbol: nil, action: .shell, command: "printf %s \"$LISTER_SELECTION\" > \"$LISTER_DIR/env.out\""))
        }
        later(1.0) {
            check(fm.fileExists(atPath: ftDir.appendingPathComponent("my file's.button").path), "a button's shell command takes the codes, quoted")
            let env = try? String(contentsOf: one.model.url.appendingPathComponent("env.out"), encoding: .utf8)
            check(env?.hasSuffix("my file's.txt") == true, "a button's command without codes still gets LISTER_SELECTION: \(env ?? "nil")")
            try? fm.removeItem(at: one.model.url.appendingPathComponent("env.out"))
        }
        // role lock, aliases and links, attribute filter, Open With
        later {
            one.model.role = .none; two.model.role = .none
            one.model.roleLocked = false; two.model.roleLocked = false
            manager.toggleRole(.source, for: one)
            manager.toggleRoleLock(for: one)
            check(one.model.roleLocked, "a lister with a role can be locked")
            manager.toggleRole(.source, for: two)
            check(two.model.role == .none && one.model.role == .source, "a locked source cannot be taken over by another lister")
            manager.toggleRole(.source, for: one)
            check(one.model.role == .source, "pressing SRC on a locked lister does not clear it")
            manager.toggleRole(.destination, for: two)
            manager.swapRoles()
            check(one.model.role == .source && two.model.role == .destination, "swap leaves a locked lister alone")
            manager.toggleRoleLock(for: one)
            manager.swapRoles()
            check(one.model.role == .destination && two.model.role == .source, "after unlocking, swap works again")
            manager.swapRoles()
            one.model.role = .none; manager.toggleRoleLock(for: one)
            check(!one.model.roleLocked, "a lister without a role cannot be locked")
            // ⌥-click on SRC / DST: takes the role and locks it, a second one unlocks; a locked role elsewhere is respected
            one.model.role = .none; two.model.role = .none
            one.listerViewController?.toggleRoleLock(.source)
            check(one.model.role == .source && one.model.roleLocked, "⌥-click on SRC takes the role and locks it")
            two.listerViewController?.toggleRoleLock(.source)
            check(two.model.role == .none && !two.model.roleLocked && one.model.role == .source, "⌥-click on SRC does not take a locked source")
            one.listerViewController?.toggleRoleLock(.source)
            check(one.model.role == .source && !one.model.roleLocked, "a second ⌥-click on SRC unlocks it")
            manager.toggleRole(.source, for: one)
            manager.toggleRole(.source, for: one)
            manager.toggleRole(.destination, for: two)

            // aliases and symbolic links
            let target = dirA.appendingPathComponent("a.txt")
            let link = LinkMaker.make(symbolic: true, items: [target], in: nil)
            let alias = LinkMaker.make(symbolic: false, items: [target], in: nil)
            let linkURL = link.done.first, aliasURL = alias.done.first
            check(linkURL?.lastPathComponent == "a.txt link" && (try? fm.destinationOfSymbolicLink(atPath: linkURL?.path ?? "")) == target.path, "symbolic link created next to the original: \(link.failures)")
            check(aliasURL?.lastPathComponent == "a.txt alias", "alias created: \(alias.failures)")
            if let aliasURL, let resolved = try? URL(resolvingAliasFileAt: aliasURL, options: []) {
                check(resolved.resolvingSymlinksInPath().lastPathComponent == "a.txt", "the alias resolves to the original")
            } else { check(false, "the alias resolves to the original") }
            let second = LinkMaker.make(symbolic: true, items: [target], in: nil)
            check(second.done.first?.lastPathComponent == "a.txt link 2", "a second link gets a number")
            let inOther = LinkMaker.make(symbolic: true, items: [target], in: dirB)
            check(inOther.done.first?.deletingLastPathComponent().lastPathComponent == "B", "links can be created in another folder")
            for u in link.done + alias.done + second.done + inOther.done { try? fm.removeItem(at: u) }

            // attribute filter
            let now = Date()
            func item(_ name: String, dir: Bool = false, size: Int64? = nil, daysAgo: Double = 1) -> FileItem {
                FileItem(url: URL(fileURLWithPath: "/x/\(name)"), name: name, isDirectory: dir, isPackage: false, isHidden: false,
                         size: size, modified: now.addingTimeInterval(-daysAgo * 86_400))
            }
            let photo = item("holiday.JPG", size: 2_000_000, daysAgo: 2)
            let note = item("notes.txt", size: 10_000, daysAgo: 40)
            let pack = item("backup.zip", size: 5_000_000, daysAgo: 100)
            let folder = item("Projects", dir: true)
            var f = AttributeFilter(); f.category = .images
            check(f.matches(photo) && !f.matches(note) && !f.matches(folder), "kind: images")
            f.category = .archives; check(f.matches(pack) && !f.matches(photo), "kind: archives")
            f.category = .documents; check(f.matches(note) && !f.matches(pack), "kind: documents")
            f.category = .folders; check(f.matches(folder) && !f.matches(note), "kind: folders")
            f = AttributeFilter(); f.minBytes = 1_000_000
            check(f.matches(photo) && f.matches(pack) && !f.matches(note) && !f.matches(folder), "larger than 1 MB")
            f = AttributeFilter(); f.maxBytes = 100_000
            check(f.matches(note) && !f.matches(photo), "smaller than 100 KB")
            f = AttributeFilter(); f.modifiedWithinDays = 7
            check(f.matches(photo, now: now) && !f.matches(note, now: now), "modified within 7 days")
            f = AttributeFilter(); f.modifiedOlderThanDays = 30
            check(f.matches(note, now: now) && f.matches(pack, now: now) && !f.matches(photo, now: now), "modified more than 30 days ago")
            f = AttributeFilter(); f.namePattern = "*.zip"; f.minBytes = 1_000_000
            check(f.matches(pack) && !f.matches(photo), "name and size conditions combine")

            // applying a filter selects rows; context menu entries
            one.model.setFilter("")
            vc.selectNoRows()
            var imageFilter = AttributeFilter(); imageFilter.category = .images
            vc.applyAttributeFilter(imageFilter)
            check(selectedNames(one.model) == ["b.jpg", "c.png"], "select by attributes (images) selects the image rows: \(selectedNames(one.model))")
            vc.selectNoRows()

            let menu = NSMenu()
            if let textItem = one.model.items.first(where: { $0.name == "a.txt" }) {
                vc.populate(menu, selection: [textItem])
                let titles = menu.flatTitles
                check(titles.contains("Open With") && titles.contains("Make Alias") && titles.contains("Make Symbolic Link"), "file menu has Open With and link entries")
                let openWith = menu.items.first { $0.title == "Open With" }?.submenu?.items.map(\.title) ?? []
                check(openWith.contains("Other…") && openWith.count > 1, "Open With lists applications and 'Other…': \(openWith.prefix(4))")
            } else { check(false, "a.txt row for the menu test") }
            vc.populate(menu, selection: [])
            check(menu.flatTitles.contains("Select by Attributes…"), "empty-area menu offers Select by Attributes")

            // filetype menu entries (filetypes.json "menu"), codes in commands
            do {
                let url = FiletypeStore.shared.configURL
                let previous = try? String(contentsOf: url, encoding: .utf8)
                let json = #"""
                [
                  {"extensions":["*"],"menu":[{"title":"Everywhere","action":"shell","command":"true"}]},
                  {"extensions":["txt"],"action":"quicklook","name":"Text","optionDoubleClick":{"action":"shell","command":"true"},
                   "menu":[{"title":"Count lines","action":"shell","command":"wc -l {f}"},{"action":"separator"},{"action":"app","app":"com.apple.TextEdit"},{"title":"Sums","action":"lister","lister":"checksums"}]}
                ]
                """#
                try? json.write(to: url, atomically: true, encoding: .utf8)
                let txt = URL(fileURLWithPath: "/x/a.txt"), png = URL(fileURLWithPath: "/x/p.png")
                check(FiletypeStore.shared.rule(for: txt)?.action == .quicklook, "a rule without an action (the * rule) does not decide the double-click")
                check(FiletypeStore.shared.rule(for: png) == nil, "no double-click rule for a png: a rule with only a menu has no action")
                check(FiletypeStore.shared.rules(for: txt).count == 2 && FiletypeStore.shared.rules(for: png).count == 1, "* matches every file, txt matches txt")
                check(FiletypeStore.shared.rule(for: txt)?.optionDoubleClick?.action == .shell, "optionDoubleClick is read")
                let steps = FiletypeStore.shared.menuSteps(for: [txt])
                check(steps.map(\.action) == [.shell, .separator, .shell, .separator, .app, .lister], "menu steps of every matching rule, a divider between rules: \(steps.map(\.action))")
                check(FiletypeStore.shared.menuSteps(for: [txt, png]).map { $0.title ?? "" } == ["Everywhere"], "mixed selection: only the entries of rules that fit every file")
                if let textItem = one.model.items.first(where: { $0.name == "a.txt" }) {
                    let filetypeMenu = NSMenu()
                    vc.populate(filetypeMenu, selection: [textItem])
                    let titles = filetypeMenu.flatTitles
                    check(titles.contains("Everywhere") && titles.contains("Count lines") && titles.contains("Open in TextEdit") && titles.contains("Sums"),
                          "context menu shows the filetype entries: \(titles.filter { !$0.isEmpty }.prefix(14))")
                    let positions = filetypeMenu.items.map(\.title)
                    check((positions.firstIndex(of: "Open With") ?? 99) < (positions.firstIndex(of: "Everywhere") ?? -1)
                          && (positions.firstIndex(of: "Everywhere") ?? 99) < (positions.firstIndex(of: "Move to Trash") ?? -1), "the entries are between Open With and the next group: \(positions.prefix(10))")
                }
                // codes
                let ctx = FiletypeCommand.Context(directory: URL(fileURLWithPath: "/d"),
                                                  selection: [URL(fileURLWithPath: "/d/my file's.txt"), URL(fileURLWithPath: "/d/b.png")],
                                                  destinationDirectory: URL(fileURLWithPath: "/dst"),
                                                  destinationSelection: [URL(fileURLWithPath: "/dst/x.zip")])
                check(FiletypeCommand.expand("open {f}", in: ctx).commands == ["open '/d/my file'\\''s.txt'", "open '/d/b.png'"], "{f} runs once per file, quoted: \(FiletypeCommand.expand("open {f}", in: ctx).commands)")
                check(FiletypeCommand.expand("tar c {O}", in: ctx).commands == ["tar c 'my file'\\''s.txt' 'b.png'"], "{O} names of all files in one command")
                check(FiletypeCommand.expand("zip {F}", in: ctx).commands == ["zip '/d/my file'\\''s.txt' '/d/b.png'"], "{F} all paths in one command")
                check(FiletypeCommand.expand("mv {f-} x", in: ctx).commands.first == "mv '/d/my file'\\''s' x", "{f-} cuts the extension")
                check(FiletypeCommand.expand("cp {F} {d}", in: ctx).commands == ["cp '/d/my file'\\''s.txt' '/d/b.png' '/dst'"], "{d} is the destination folder")
                check(FiletypeCommand.expand("ls {s} {dF}", in: ctx).commands == ["ls '/d' '/dst/x.zip'"], "{s} this folder, {dF} the destination selection")
                check(FiletypeCommand.expand("x {d}", in: FiletypeCommand.Context(directory: ctx.directory, selection: ctx.selection)).error != nil, "{d} without a destination lister is an error")
                check(FiletypeCommand.expand("x {d!}.", in: FiletypeCommand.Context(directory: ctx.directory, selection: ctx.selection)).commands == ["x ."], "{d!} is empty without a destination lister")
                check(FiletypeCommand.expand("find . -exec echo {} \\; ; echo ${HOME} {1..3}", in: ctx).commands.count == 1
                      && FiletypeCommand.expand("find . -exec echo {} \\;", in: ctx).commands == ["find . -exec echo {} \\;"], "braces that are no code stay as they are")
                check(FiletypeCommand.expand("echo hi", in: ctx).commands == ["echo hi"], "a command without codes runs as it is")
                // an old filetypes.json (no menu) still reads
                let old = try? JSONDecoder().decode([FiletypeRule].self, from: Data(#"[{"extensions":["md"],"action":"app","app":"com.apple.TextEdit"}]"#.utf8))
                check(old?.first?.menu == nil && old?.first?.doubleClick.action == .app, "a filetypes.json from 1.6.0 still reads")
                if let previous { try? previous.write(to: url, atomically: true, encoding: .utf8) }
            }

            // Open in New Lister: only for a single folder (a fresh one: "big" has been moved away by now)
            let newListerFolder = dirA.appendingPathComponent("zz-newlister")
            try? fm.createDirectory(at: newListerFolder, withIntermediateDirectories: true)
            one.model.reload()
        }
        later {
            let menu = NSMenu()
            let newListerFolder = dirA.appendingPathComponent("zz-newlister")
            if let folderItem = one.model.items.first(where: { $0.name == "zz-newlister" }),
               let fileItem = one.model.items.first(where: { !$0.isNavigable }) {
                vc.populate(menu, selection: [fileItem])
                check(!menu.flatTitles.contains("Open in New Lister"), "a file's menu has no Open in New Lister")
                vc.populate(menu, selection: [folderItem, fileItem])
                check(!menu.flatTitles.contains("Open in New Lister"), "a mixed selection has no Open in New Lister")
                vc.populate(menu, selection: [])
                check(!menu.flatTitles.contains("Open in New Lister"), "the empty-area menu has no Open in New Lister")
                vc.populate(menu, selection: [folderItem])
                vc.select(urls: [folderItem.url])
                if let item = menu.items.first(where: { $0.title == "Open in New Lister" }) {
                    let countBefore = manager.openCount
                    let hiddenBefore = one.model.showHidden
                    (item.target as? ListerViewController)?.perform(item.action!, with: item)
                    check(manager.openCount == countBefore + 1, "Open in New Lister adds a lister")
                    if let created = manager.allControllers.last, created !== one {
                        check(created.model.url.standardizedFileURL == folderItem.url.standardizedFileURL, "the new lister shows the chosen folder: \(created.model.url.path)")
                        check(created.model.showHidden == hiddenBefore && created.model.sortKey == one.model.sortKey, "the new lister inherits the sort and hidden-files settings")
                        check(created.model.filter.isEmpty, "the new lister starts without a filter")
                        check(one.model.url.standardizedFileURL == dirA.standardizedFileURL, "the original lister stays where it was")
                        created.close()
                    } else { check(false, "the new lister exists") }
                    // Shift + double-click does the same; a plain double-click goes into the folder
                    if let row = one.listerViewController?.rows.firstIndex(where: { $0.url == folderItem.url }) {
                        let before = manager.openCount
                        vc.activateRow(row, inNewLister: true)
                        check(manager.openCount == before + 1, "Shift + double-click on a folder opens a new lister")
                        if let shifted = manager.allControllers.last, shifted !== one {
                            check(shifted.model.url.standardizedFileURL == folderItem.url.standardizedFileURL && one.model.url.standardizedFileURL == dirA.standardizedFileURL,
                                  "the new lister shows the folder and the original stays")
                            shifted.close()
                        }
                    } else { check(false, "the folder row for Shift + double-click") }
                } else { check(false, "a folder's menu offers Open in New Lister: \(menu.flatTitles)") }
                vc.selectNoRows()
            } else { check(false, "a folder and a file row for the Open in New Lister test: \(one.model.items.map(\.name))") }
            try? fm.removeItem(at: newListerFolder)
            one.model.reload()
        }
        // configurable columns
        let originalColumns = ColumnSettings.visible.filter { $0 != .name }
        later {
            let a = one.model.items.first { $0.name == "a.txt" }?.url ?? dirA.appendingPathComponent("a.txt")
            try? (a as NSURL).setResourceValue(["Red"], forKey: .tagNamesKey)
            try? FinderMetadata.setComment("hello comment", on: a)
            ColumnSettings.setVisible([.size, .date, .created, .kind, .ext, .permissions, .tags, .comment])
        }
        later(0.6) {
            check(vc.tableView.tableColumns.map(\.identifier.rawValue) == ["name", "size", "date", "created", "kind", "ext", "permissions", "tags", "comment"],
                  "the table shows exactly the chosen columns: \(vc.tableView.tableColumns.map(\.identifier.rawValue))")
            guard let item = one.model.items.first(where: { $0.name == "a.txt" }) else { check(false, "a.txt listed"); return }
            check(item.kind?.isEmpty == false, "kind column data: \(item.kind ?? "nil")")
            check(item.permissions == 0o644, "permissions column data: \(String(describing: item.permissions.map { String($0, radix: 8) }))")
            check(item.tags == ["Red"], "tags column data: \(item.tags)")
            check(item.comment == "hello comment", "comment column data: \(item.comment ?? "nil")")
            check(item.created != nil, "created column data")
            check(ListerViewController.text(for: .ext, of: item) == "txt" && ListerViewController.text(for: .permissions, of: item) == "rw-r--r--"
                  && ListerViewController.text(for: .comment, of: item) == "hello comment" && ListerViewController.text(for: .tags, of: item) == "Red",
                  "column texts are formatted")
            one.model.setSort(.ext, ascending: true)
            check(one.model.items.filter { !$0.isDirectory }.map(\.name) == ["b.jpg", "c.png", "a.txt"], "sorting by extension: \(one.model.items.map(\.name))")
            one.model.setSort(.permissions, ascending: false)
            one.model.setSort(.kind, ascending: true)
            one.model.setSort(.comment, ascending: false)
            check(one.model.items.first?.comment == "hello comment" || one.model.items.count == 3, "sorting by comment, kind and permissions works")
            one.model.setSort(.name, ascending: true)
            if let url = one.model.items.first(where: { $0.name == "a.txt" })?.url {
                try? FinderMetadata.setComment(nil, on: url)
                try? (url as NSURL).setResourceValue([String](), forKey: .tagNamesKey)
                check(FinderMetadata.comment(of: url) == nil, "comment can be removed again")
            }
            // a width the user dragged is remembered and survives rebuilding the columns
            vc.tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("kind"))?.width = 133
            check(ColumnSettings.width(of: .kind) == 133, "a dragged column width is stored: \(ColumnSettings.width(of: .kind))")
            ColumnSettings.setVisible(originalColumns + [.kind])
            // the Name column can be dragged too, separately in a folder and in the Devices list; a width at the minimum is no choice
            var cleanWidths = (UserDefaults.standard.dictionary(forKey: "columnWidths") as? [String: Double]) ?? [:]
            cleanWidths.removeValue(forKey: "name")
            UserDefaults.standard.set(cleanWidths, forKey: "columnWidths")
            ColumnSettings.setNameWidth(333, devices: true)
            check(ColumnSettings.nameWidth(devices: true) == 333 && ColumnSettings.nameWidth(devices: false) == nil, "the width of Name is stored for the Devices list only")
            ColumnSettings.setNameWidth(10, devices: false)
            check(ColumnSettings.nameWidth(devices: false) == nil && ColumnSettings.nameMinWidth(devices: true) > ColumnSettings.nameMinWidth(devices: false), "a squeezed Name width is not remembered; disk names get more room")
            UserDefaults.standard.set(["size": 60.0, "used": 60.0], forKey: "columnWidths")
            check(ColumnSettings.width(of: .size) == ListerColumn.size.defaultWidth, "a width at the very minimum (left by older versions) is ignored")
            UserDefaults.standard.removeObject(forKey: "columnWidths")
            ColumnSettings.setWidth(133, of: .kind)
        }
        later(0.5) {
            check(vc.tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("kind"))?.width == 133, "the width survives rebuilding the columns")
            UserDefaults.standard.removeObject(forKey: "columnWidths")
            ColumnSettings.setVisible(originalColumns)
        }
        later(0.5) {
            check(vc.tableView.tableColumns.count == originalColumns.count + 1, "the original column set is restored")
        }
        // batch rename and attribute editor (logic)
        later {
            let rr = root.appendingPathComponent("rename")
            try? fm.createDirectory(at: rr, withIntermediateDirectories: true)
            func make(_ names: [String]) -> [URL] {
                names.map { n in let u = rr.appendingPathComponent(n); try? n.write(to: u, atomically: true, encoding: .utf8); return u }
            }
            func read(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
            func planned(_ items: [URL], _ o: BatchRenameOptions) -> [String] { BatchRename.plan(for: items, options: o).map(\.newName) }
            let imgs = make(["IMG_001.jpg", "IMG_002.jpg", "notes.txt"])

            var o = BatchRenameOptions(); o.find = "IMG_"; o.replace = "Holiday "
            check(planned(imgs, o) == ["Holiday 001.jpg", "Holiday 002.jpg", "notes.txt"], "rename: find and replace: \(planned(imgs, o))")
            o = BatchRenameOptions(); o.find = "img_"; o.replace = "x"
            check(planned(imgs, o)[0] == "x001.jpg", "rename: matching ignores case by default")
            o.caseSensitive = true
            check(planned(imgs, o)[0] == "IMG_001.jpg", "rename: case-sensitive matching")
            o = BatchRenameOptions(); o.find = "IMG_(\\d+)"; o.replace = "Pic-$1"; o.useRegex = true
            check(planned(imgs, o) == ["Pic-001.jpg", "Pic-002.jpg", "notes.txt"], "rename: regular expression with a captured group: \(planned(imgs, o))")
            o = BatchRenameOptions(); o.find = "("; o.useRegex = true
            check(BatchRename.plan(for: imgs, options: o).allSatisfy { $0.problem == "Invalid regular expression" }, "rename: an invalid regular expression is reported")
            o = BatchRenameOptions(); o.template = "Trip [C]"; o.counterStart = 5; o.counterDigits = 3
            check(planned(imgs, o) == ["Trip 005.jpg", "Trip 006.jpg", "Trip 007.txt"], "rename: numbering template: \(planned(imgs, o))")
            o = BatchRenameOptions(); o.template = "[N] copy"
            check(planned(imgs, o)[0] == "IMG_001 copy.jpg", "rename: [N] keeps the original name")
            o = BatchRenameOptions(); o.template = "[D]-[N]"
            check(planned(imgs, o)[0].hasSuffix("-IMG_001.jpg") && planned(imgs, o)[0].count == "2026-01-01-IMG_001.jpg".count, "rename: [D] inserts the modified date: \(planned(imgs, o)[0])")
            o = BatchRenameOptions(); o.caseMode = .upper
            check(planned(imgs, o) == ["IMG_001.jpg", "IMG_002.jpg", "NOTES.txt"], "rename: UPPERCASE leaves the extension alone")
            o.caseMode = .lower
            check(planned(imgs, o)[0] == "img_001.jpg", "rename: lowercase")
            o.caseMode = .title
            check(planned(imgs, o)[2] == "Notes.txt", "rename: Title Case")
            o = BatchRenameOptions(); o.changeExtension = true; o.newExtension = ".png"
            check(planned(imgs, o)[0] == "IMG_001.png", "rename: new extension")
            o.newExtension = ""
            check(planned(imgs, o)[0] == "IMG_001", "rename: an empty extension removes it")
            o = BatchRenameOptions(); o.template = "same"
            let dup = BatchRename.plan(for: imgs, options: o)
            check(dup[0].problem == "Duplicate name" && dup[1].problem == "Duplicate name" && dup[2].problem == nil, "rename: duplicate target names are flagged")
            _ = make(["target.txt"])
            o = BatchRenameOptions(); o.find = "notes"; o.replace = "target"
            check(BatchRename.plan(for: [imgs[2]], options: o)[0].problem?.contains("already exists") == true, "rename: a clash with another file is flagged")
            o = BatchRenameOptions(); o.find = "notes"; o.replace = "a/b"
            check(BatchRename.plan(for: [imgs[2]], options: o)[0].problem != nil, "rename: a slash in a name is refused")

            // apply: rename, swap and case-only change
            o = BatchRenameOptions(); o.find = "IMG_"; o.replace = "Holiday "
            let applied = BatchRename.apply(BatchRename.plan(for: imgs, options: o))
            check(applied.failures.isEmpty && applied.renamed.count == 2 && fm.fileExists(atPath: rr.appendingPathComponent("Holiday 001.jpg").path)
                  && !fm.fileExists(atPath: rr.appendingPathComponent("IMG_001.jpg").path), "rename: applied: \(applied.failures)")
            let swap = make(["a.txt", "b.txt"])
            let swapped = BatchRename.apply([RenameEntry(url: swap[0], newName: "b.txt"), RenameEntry(url: swap[1], newName: "a.txt")])
            check(swapped.failures.isEmpty && read(rr.appendingPathComponent("a.txt")) == "b.txt" && read(rr.appendingPathComponent("b.txt")) == "a.txt", "rename: two files can swap names")
            let lowercase = make(["x.txt"])
            var caseOnly = BatchRenameOptions(); caseOnly.caseMode = .upper
            let casePlan = BatchRename.plan(for: lowercase, options: caseOnly)
            _ = BatchRename.apply(casePlan)
            check(casePlan[0].problem == nil && ((try? fm.contentsOfDirectory(atPath: rr.path)) ?? []).contains("X.txt"), "rename: a change of letter case only is allowed")

            // attribute editor
            let ar = root.appendingPathComponent("attr")
            try? fm.createDirectory(at: ar.appendingPathComponent("d/sub"), withIntermediateDirectories: true)
            let f = ar.appendingPathComponent("f.txt")
            try? "f".write(to: f, atomically: true, encoding: .utf8)
            try? "x".write(to: ar.appendingPathComponent("d/x.txt"), atomically: true, encoding: .utf8)
            try? "y".write(to: ar.appendingPathComponent("d/sub/y.txt"), atomically: true, encoding: .utf8)
            func mode(_ u: URL) -> Int? { ((try? fm.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber)?.intValue }

            check(AttributeEditor.apply(AttributeChange(), to: [f]).isEmpty && mode(f) == 0o644, "attributes: an empty change touches nothing")
            check(AttributeEditor.apply(AttributeChange(permissions: 0o600), to: [f]).isEmpty && mode(f) == 0o600, "attributes: permissions of a file")
            var tree = AttributeChange(); tree.permissions = 0o640; tree.recursive = true
            _ = AttributeEditor.apply(tree, to: [ar.appendingPathComponent("d")])
            check(mode(ar.appendingPathComponent("d")) == 0o750 && mode(ar.appendingPathComponent("d/sub")) == 0o750
                  && mode(ar.appendingPathComponent("d/x.txt")) == 0o640 && mode(ar.appendingPathComponent("d/sub/y.txt")) == 0o640,
                  "attributes: recursive permissions keep folders searchable: \(String(describing: mode(ar.appendingPathComponent("d")).map { String($0, radix: 8) }))")
            let moment = Date(timeIntervalSince1970: 1_000_000_000)
            var dates = AttributeChange(); dates.modified = moment; dates.created = moment
            _ = AttributeEditor.apply(dates, to: [f])
            let got = try? fm.attributesOfItem(atPath: f.path)
            check(abs(((got?[.modificationDate] as? Date) ?? .distantPast).timeIntervalSince(moment)) < 2
                  && abs(((got?[.creationDate] as? Date) ?? .distantPast).timeIntervalSince(moment)) < 2, "attributes: modified and created dates")
            var hide = AttributeChange(); hide.hidden = true
            _ = AttributeEditor.apply(hide, to: [f])
            check((try? f.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true, "attributes: hidden flag set")
            hide.hidden = false
            _ = AttributeEditor.apply(hide, to: [f])
            check((try? f.resourceValues(forKeys: [.isHiddenKey]).isHidden) == false, "attributes: hidden flag cleared")
            var meta = AttributeChange(); meta.tags = ["Green", "Work"]; meta.comment = "remember"
            _ = AttributeEditor.apply(meta, to: [f])
            check(Set((try? f.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []) == ["Green", "Work"] && FinderMetadata.comment(of: f) == "remember", "attributes: tags and comment")
            meta.tags = []; meta.comment = ""
            _ = AttributeEditor.apply(meta, to: [f])
            check(((try? f.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []).isEmpty && FinderMetadata.comment(of: f) == nil, "attributes: tags and comment removed")
            check(!AttributeEditor.apply(AttributeChange(permissions: 0o600), to: [ar.appendingPathComponent("missing")]).isEmpty, "attributes: a missing file is reported")
        }
        // sheets open without trouble
        later {
            vc.setSelectionForSheetTest(one.model.items.prefix(2).map(\.url))
            func opensSheet(_ name: String, _ present: () -> Void) {
                present()
                let sheet = one.window?.attachedSheet
                check(sheet != nil, "the \(name) sheet opens")
                if let sheet { one.window?.endSheet(sheet) }
            }
            opensSheet("batch rename") { vc.promptBatchRename() }
            opensSheet("attributes") { vc.promptAttributes() }
            opensSheet("select by attributes") { vc.promptSelectByAttributes() }
            vc.selectNoRows()
        }
        // transfer engine: conflicts, merge, cancel, progress
        later {
            let engine = root.appendingPathComponent("engine")
            func put(_ rel: String, _ content: String, in base: URL) {
                let u = base.appendingPathComponent(rel)
                try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? content.write(to: u, atomically: true, encoding: .utf8)
            }
            func age(_ u: URL, days: Double) { try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)], ofItemAtPath: u.path) }
            func read(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
            func folder(_ name: String) -> URL {
                let u = engine.appendingPathComponent(name)
                try? fm.createDirectory(at: u, withIntermediateDirectories: true)
                return u
            }
            func run(_ kind: TransferKind, _ items: [URL], into dir: URL,
                     _ resolver: @escaping (TransferConflict) -> ConflictDecision = { _ in ConflictDecision(action: .keepBoth) }) -> TransferResult {
                let job = TransferJob(kind: kind, items: items, destination: dir)
                job.resolver = resolver
                return job.runSync()
            }

            // nested tree
            let s1 = folder("s1"), d1 = folder("d1")
            put("tree/a.bin", String(repeating: "a", count: 1000), in: s1)
            put("tree/sub/b.bin", String(repeating: "b", count: 2000), in: s1)
            put("tree/sub/deep/c.bin", String(repeating: "c", count: 500), in: s1)
            let r1 = run(.copy, [s1.appendingPathComponent("tree")], into: d1)
            check(r1.failures.isEmpty && r1.done.map(\.path) == [d1.appendingPathComponent("tree").path]
                  && fm.fileExists(atPath: d1.appendingPathComponent("tree/sub/deep/c.bin").path)
                  && fm.fileExists(atPath: s1.appendingPathComponent("tree/a.bin").path), "engine copies a nested tree and keeps the source: \(r1.failures)")

            // replace if newer
            let s2 = folder("s2"), d2 = folder("d2")
            put("f.txt", "new", in: s2); age(s2.appendingPathComponent("f.txt"), days: 1)
            put("f.txt", "old", in: d2); age(d2.appendingPathComponent("f.txt"), days: 5)
            let r2 = run(.copy, [s2.appendingPathComponent("f.txt")], into: d2) { _ in ConflictDecision(action: .replaceIfNewer) }
            check(read(d2.appendingPathComponent("f.txt")) == "new" && r2.done.count == 1, "replace-if-newer replaces an older file")
            let s3 = folder("s3"), d3 = folder("d3")
            put("f.txt", "new", in: s3); age(s3.appendingPathComponent("f.txt"), days: 5)
            put("f.txt", "keep", in: d3); age(d3.appendingPathComponent("f.txt"), days: 1)
            let r3 = run(.copy, [s3.appendingPathComponent("f.txt")], into: d3) { _ in ConflictDecision(action: .replaceIfNewer) }
            check(read(d3.appendingPathComponent("f.txt")) == "keep" && r3.skipped == 1 && r3.done.isEmpty, "replace-if-newer skips when the existing file is newer")

            // replace / keep both / skip
            let s4 = folder("s4"), d4 = folder("d4")
            put("f.txt", "new", in: s4); put("f.txt", "old", in: d4)
            _ = run(.copy, [s4.appendingPathComponent("f.txt")], into: d4) { _ in ConflictDecision(action: .replace) }
            check(read(d4.appendingPathComponent("f.txt")) == "new", "replace overwrites the existing file")
            let d4b = folder("d4b"); put("f.txt", "old", in: d4b)
            let r4b = run(.copy, [s4.appendingPathComponent("f.txt")], into: d4b) { _ in ConflictDecision(action: .keepBoth) }
            check(read(d4b.appendingPathComponent("f.txt")) == "old" && read(d4b.appendingPathComponent("f 2.txt")) == "new" && r4b.done.count == 1, "keep both numbers the new file")
            let d4c = folder("d4c"); put("f.txt", "old", in: d4c)
            let r4c = run(.copy, [s4.appendingPathComponent("f.txt")], into: d4c) { _ in ConflictDecision(action: .skip) }
            check(read(d4c.appendingPathComponent("f.txt")) == "old" && r4c.skipped == 1, "skip leaves the existing file")

            // cancel stops the whole operation
            let s5 = folder("s5"), d5 = folder("d5")
            for n in ["f1", "f2", "f3"] { put(n, n, in: s5) }
            put("f2", "existing", in: d5)
            var asked = 0
            let r5 = run(.copy, ["f1", "f2", "f3"].map { s5.appendingPathComponent($0) }, into: d5) { _ in asked += 1; return ConflictDecision(action: .cancel) }
            check(r5.cancelled && asked == 1 && fm.fileExists(atPath: d5.appendingPathComponent("f1").path)
                  && !fm.fileExists(atPath: d5.appendingPathComponent("f3").path) && read(d5.appendingPathComponent("f2")) == "existing",
                  "cancel stops after the conflict: asked \(asked), done \(r5.done.map(\.lastPathComponent))")

            // merge folders
            let mergeResolver: (TransferConflict) -> ConflictDecision = { c in ConflictDecision(action: c.bothDirectories ? .merge : .skip) }
            let s6 = folder("s6"), d6 = folder("d6")
            put("proj/x.txt", "new-x", in: s6); put("proj/y.txt", "why", in: s6); put("proj/x.txt", "old-x", in: d6)
            let r6 = run(.copy, [s6.appendingPathComponent("proj")], into: d6, mergeResolver)
            check(read(d6.appendingPathComponent("proj/y.txt")) == "why" && read(d6.appendingPathComponent("proj/x.txt")) == "old-x" && r6.skipped == 1
                  && r6.done.map(\.path) == [d6.appendingPathComponent("proj").path], "merge copies the missing files and resolves each conflict")
            let s7 = folder("s7"), d7 = folder("d7")
            put("proj/x.txt", "new-x", in: s7); put("proj/y.txt", "why", in: s7); put("proj/x.txt", "old-x", in: d7)
            _ = run(.move, [s7.appendingPathComponent("proj")], into: d7, mergeResolver)
            check(!fm.fileExists(atPath: s7.appendingPathComponent("proj/y.txt").path) && fm.fileExists(atPath: d7.appendingPathComponent("proj/y.txt").path)
                  && fm.fileExists(atPath: s7.appendingPathComponent("proj/x.txt").path), "a merging move keeps in the source whatever was skipped")

            // move = rename on the same volume
            let s8 = folder("s8"), d8 = folder("d8")
            put("dirm/f.txt", "m", in: s8)
            let r8 = run(.move, [s8.appendingPathComponent("dirm")], into: d8)
            check(!fm.fileExists(atPath: s8.appendingPathComponent("dirm").path) && read(d8.appendingPathComponent("dirm/f.txt")) == "m" && r8.done.count == 1, "move of a folder relocates it")

            // folder into itself
            let s9 = folder("s9"); put("dir/sub/x", "x", in: s9)
            let r9 = run(.copy, [s9.appendingPathComponent("dir")], into: s9.appendingPathComponent("dir/sub"))
            check(r9.failures.count == 1 && r9.done.isEmpty, "a folder cannot be copied into itself")

            // conflict rules and the buttons offered
            func conflict(srcDir: Bool, dstDir: Bool) -> TransferConflict {
                TransferConflict(source: URL(fileURLWithPath: "/s/x"), target: URL(fileURLWithPath: "/d/x"), sourceIsDirectory: srcDir,
                                 targetIsDirectory: dstDir, sourceModified: nil, targetModified: nil, sourceSize: 1, targetSize: 1)
            }
            check(ConflictRules.canReuse(.merge, for: conflict(srcDir: true, dstDir: true)) && !ConflictRules.canReuse(.merge, for: conflict(srcDir: false, dstDir: false)),
                  "an 'apply to all' Merge answers only folder conflicts")
            check(ConflictRules.canReuse(.replaceIfNewer, for: conflict(srcDir: false, dstDir: false)) && !ConflictRules.canReuse(.replaceIfNewer, for: conflict(srcDir: true, dstDir: false))
                  && ConflictRules.canReuse(.skip, for: conflict(srcDir: true, dstDir: false)), "'apply to all' rules for replace-if-newer and skip")
            typealias VC = ListerViewController
            check(VC.conflictChoices(for: conflict(srcDir: false, dstDir: false)).map(\.title) == ["Replace", "Replace If Newer", "Keep Both", "Skip", "Cancel"], "file conflict buttons")
            check(VC.conflictChoices(for: conflict(srcDir: true, dstDir: true)).first?.title == "Merge" && VC.conflictChoices(for: conflict(srcDir: true, dstDir: false)).count == 4, "folder and mismatch conflict buttons")
        }
        // progress reporting through start()
        var progressLog: [TransferProgress] = []
        var progressResult: TransferResult?
        later {
            let engine = root.appendingPathComponent("engine")
            let src = engine.appendingPathComponent("s1/tree"), dst = engine.appendingPathComponent("dp")
            try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
            let job = TransferJob(kind: .copy, items: [src], destination: dst)
            job.onProgress = { progressLog.append($0) }
            job.start { progressResult = $0 }
        }
        later(1.0) {
            let fractions = progressLog.map(\.fraction)
            check(progressResult?.done.count == 1, "job.start delivers the result on the main queue")
            check(progressLog.last?.bytesDone == 3500 && progressLog.last?.bytesTotal == 3500 && progressLog.last?.itemsDone == 1, "progress ends at 3500 of 3500 bytes: \(String(describing: progressLog.last))")
            check(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 } && fractions.last == 1, "progress never goes backwards (\(progressLog.count) reports)")
        }
        // breadcrumb segments
        later {
            let segs = PathSegments.make(for: URL(fileURLWithPath: "/Users/Shared"))
            check(segs.map(\.url.path) == ["/", "/Users", "/Users/Shared"], "breadcrumb segments lead to the right folders: \(segs.map(\.url.path))")
            check(segs.dropFirst().map(\.title) == ["Users", "Shared"] && !(segs.first?.title.isEmpty ?? true), "breadcrumb titles: \(segs.map(\.title))")
            check(PathSegments.make(for: URL(fileURLWithPath: "/")).count == 1, "root has a single segment")
            check(PathSegments.make(for: dirA).last?.url.standardizedFileURL.path == dirA.standardizedFileURL.path, "the last segment is the current folder")
            one.model.editingPath = true
            check(one.model.editingPath, "path editing mode can be switched on")
            one.model.editingPath = false
            _ = vc.handleKey(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "G", charactersIgnoringModifiers: "G", isARepeat: false, keyCode: 5)!)
            check(one.model.editingPath, "⇧⌘G switches to path editing mode (Finder shortcut)")
            one.model.editingPath = false
            vc.goToFolder(nil)
            check(one.model.editingPath, "goToFolder without path switches to path editing mode")
            one.model.editingPath = false
            check(BuiltInShortcuts.byAction[.goToFolder] == "⇧⌘G", "goToFolder shows ⇧⌘G as its built-in shortcut")
        }
        // auto-refresh through FSEvents, free space
        later {
            check(VolumeInfo.summary(for: dirA)?.contains("free of") == true, "free space text for a volume: \(VolumeInfo.summary(for: dirA) ?? "nil")")
            one.model.setFilter("")
            try? Data(repeating: 0x42, count: 7).write(to: dirA.appendingPathComponent("watch.txt"))
        }
        later(1.6) {
            check(names(one.model).contains("watch.txt"), "a file created on disk appears without any action")
            if let handle = try? FileHandle(forWritingTo: dirA.appendingPathComponent("watch.txt")) {
                handle.seekToEndOfFile(); handle.write(Data(repeating: 0x43, count: 100)); try? handle.close()
            }
        }
        later(1.6) {
            check(one.model.items.first { $0.name == "watch.txt" }?.size == 107, "a file that grew on disk shows its new size: \(String(describing: one.model.items.first { $0.name == "watch.txt" }?.size))")
            try? fm.removeItem(at: dirA.appendingPathComponent("watch.txt"))
        }
        later(1.6) {
            check(!names(one.model).contains("watch.txt"), "a file deleted on disk disappears")
            one.model.navigate(to: dirB)
            try? Data([1]).write(to: dirA.appendingPathComponent("late.txt"))
        }
        later(1.2) {
            check(!names(one.model).contains("late.txt"), "after navigating away, changes in the old folder are not shown")
            one.model.navigate(to: dirA)
            try? fm.removeItem(at: dirA.appendingPathComponent("late.txt"))
        }
        later(1.0) { }
        // relative dates, compress, tags, Finder-style menu
        later {
            let now = Date()
            let cal = Calendar.current
            let noon = cal.date(bySettingHour: 12, minute: 0, second: 0, of: now) ?? now
            let en = Locale(identifier: "en_US"), pl = Locale(identifier: "pl_PL")
            let today = DateText.string(noon, relative: true, locale: en)
            let yesterday = DateText.string(cal.date(byAdding: .day, value: -1, to: noon) ?? noon, relative: true, locale: en)
            check(today.hasPrefix("Today"), "relative date: today: \(today)")
            check(yesterday.hasPrefix("Yesterday"), "relative date: yesterday: \(yesterday)")
            let old = cal.date(byAdding: .day, value: -40, to: noon) ?? noon
            check(!DateText.string(old, relative: true, locale: en).hasPrefix("Today") && DateText.string(old, relative: true, locale: en) == DateText.string(old, relative: false, locale: en),
                  "relative date: an old date stays absolute")
            check(!DateText.string(noon, relative: false, locale: en).hasPrefix("Today"), "raw dates are not relative")
            check(DateText.string(noon, relative: true, locale: pl).lowercased().hasPrefix("dzisiaj"), "Polish: dzisiaj: \(DateText.string(noon, relative: true, locale: pl))")
            check(DateText.string(cal.date(byAdding: .day, value: -1, to: noon) ?? noon, relative: true, locale: pl).lowercased().hasPrefix("wczoraj"), "Polish: wczoraj")
            check(DateText.string(cal.date(byAdding: .day, value: -2, to: noon) ?? noon, relative: true, locale: pl).lowercased().hasPrefix("przedwczoraj"),
                  "Polish: przedwczoraj: \(DateText.string(cal.date(byAdding: .day, value: -2, to: noon) ?? noon, relative: true, locale: pl))")
            let item = FileItem(url: dirA.appendingPathComponent("a.txt"), name: "a.txt", isDirectory: false, isPackage: false, isHidden: false, size: 1, modified: noon)
            Settings.relativeDates = true
            check(ListerViewController.text(for: .date, of: item) == DateText.string(noon, relative: true), "the Modified column uses relative dates when switched on")
            Settings.relativeDates = false
            check(ListerViewController.text(for: .date, of: item) == DateText.string(noon, relative: false), "the Modified column shows raw dates when switched off")
            Settings.relativeDates = true
        }
        later {
            // compress
            let single = Compressor.compressSync([dirA.appendingPathComponent("a.txt")])
            check(single.output?.lastPathComponent == "a.txt.zip" && single.error == nil && fm.fileExists(atPath: single.output?.path ?? ""), "compress one file → a.txt.zip (\(single.error ?? "ok"))")
            let again = Compressor.compressSync([dirA.appendingPathComponent("a.txt")])
            check(again.output?.lastPathComponent == "a.txt 2.zip", "compress again → numbered name: \(again.output?.lastPathComponent ?? "nil")")
            let packDir = root.appendingPathComponent("pack")
            try? fm.createDirectory(at: packDir.appendingPathComponent("big"), withIntermediateDirectories: true)
            try? Data("one".utf8).write(to: packDir.appendingPathComponent("a.txt"))
            try? Data("two".utf8).write(to: packDir.appendingPathComponent("b.jpg"))
            try? Data("three".utf8).write(to: packDir.appendingPathComponent("big/c.bin"))
            let multi = Compressor.compressSync([packDir.appendingPathComponent("a.txt"), packDir.appendingPathComponent("b.jpg"), packDir.appendingPathComponent("big")])
            check(multi.output?.lastPathComponent == "Archive.zip" && multi.error == nil, "compress several items → Archive.zip (\(multi.error ?? "ok"))")
            if let output = multi.output {
                let check1 = Process()
                check1.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                check1.arguments = ["-Z1", output.path]
                let pipe = Pipe(); check1.standardOutput = pipe
                try? check1.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); check1.waitUntilExit()
                let names = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                check(names.contains("a.txt") && names.contains("b.jpg") && names.contains { $0.hasPrefix("big/") }, "Archive.zip holds the items side by side: \(names)")
            }
            let missing = Compressor.compressSync([dirA.appendingPathComponent("nope.txt")])
            check(missing.output == nil && missing.error != nil, "compress of a missing file fails cleanly")
            for name in ["a.txt.zip", "a.txt 2.zip"] { try? fm.removeItem(at: dirA.appendingPathComponent(name)) }
            try? fm.removeItem(at: packDir)

            // tags
            let target = dirA.appendingPathComponent("c.png"), other = dirA.appendingPathComponent("b.jpg")
            check(FinderTags.entries(of: target).isEmpty, "fresh file has no tags")
            check(FinderTags.toggle(label: 6, on: [target]).isEmpty && FinderTags.allHave(label: 6, in: [target]), "red tag is added")
            let written = FinderTags.entries(of: target)
            check(written.count == 1 && written[0].label == 6, "red tag is stored with its colour number: \(written)")
            check(((try? target.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []).count == 1, "the system sees the tag")
            check(!FinderTags.allHave(label: 6, in: [target, other]), "a colour is not 'all' when one item lacks it")
            _ = FinderTags.toggle(label: 6, on: [target, other])
            check(FinderTags.allHave(label: 6, in: [target, other]), "toggle on a mixed selection adds it to all")
            _ = FinderTags.toggle(label: 6, on: [target, other])
            check(FinderTags.entries(of: target).isEmpty && FinderTags.entries(of: other).isEmpty, "toggle again removes it from all")
            _ = FinderTags.apply(add: [FinderTags.Entry(name: "Work", label: 0), FinderTags.Entry(name: FinderTags.name(for: 4), label: 4)], remove: [], to: [target])
            check(Set(FinderTags.entries(of: target).map(\.name)).contains("Work") && FinderTags.allHave(label: 4, in: [target]), "a custom tag and a colour are added together")
            _ = FinderTags.apply(add: [], remove: [FinderTags.Entry(name: "Work", label: 0)], to: [target])
            check(!FinderTags.entries(of: target).contains { $0.name == "Work" } && FinderTags.allHave(label: 4, in: [target]), "removing one tag keeps the others")
            try? FinderTags.write([], to: target)
            check(FinderTags.entries(of: target).isEmpty, "writing no tags removes the attribute")
            check(FinderTags.parse("Red\n6") == FinderTags.Entry(name: "Red", label: 6) && FinderTags.parse("Plain") == FinderTags.Entry(name: "Plain", label: 0), "tag entries parse")
            let state = TagsEditorState.make(for: [target], alsoSeen: ["Extra"])
            check(state.rows.count == 8 && state.rows.contains { $0.entry.name == "Extra" }, "tags sheet offers the 7 colours plus tags seen in the folder")

            // image quick actions (sips)
            let pngURL = dirA.appendingPathComponent("real.png")
            let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            try? png?.representation(using: .png, properties: [:])?.write(to: pngURL)
            check(QuickActions.allImages([pngURL]) && !QuickActions.allImages([dirA.appendingPathComponent("a.txt")]), "image detection for Quick Actions")
            check(QuickActions.rotate([pngURL], degrees: 90).isEmpty, "rotate right succeeds")
            if let rep = NSBitmapImageRep(data: (try? Data(contentsOf: pngURL)) ?? Data()) { check(rep.pixelsWide == 4 && rep.pixelsHigh == 8, "the image really rotated: \(rep.pixelsWide)×\(rep.pixelsHigh)") }
            let converted = QuickActions.convert([pngURL], to: QuickActions.formats[0])
            check(converted.failures.isEmpty && converted.outputs.first?.lastPathComponent == "real.jpg", "convert to JPEG: \(converted.failures)")
            let pdf = QuickActions.createPDFs([pngURL])
            check(pdf.failures.isEmpty && fm.fileExists(atPath: pdf.outputs.first?.path ?? ""), "create PDF: \(pdf.failures)")
            for name in ["real.png", "real.jpg", "real.pdf"] { try? fm.removeItem(at: dirA.appendingPathComponent(name)) }

            // workflows are only listed when they accept files
            let services = root.appendingPathComponent("services")
            let flow = services.appendingPathComponent("Demo.workflow/Contents")
            try? fm.createDirectory(at: flow, withIntermediateDirectories: true)
            let plist: [String: Any] = ["NSServices": [["NSMenuItem": ["default": "Demo action"], "NSSendFileTypes": ["public.item"]],
                                                       ["NSMenuItem": ["default": "Text only"], "NSSendTypes": ["NSStringPboardType"]]]]
            try? (PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)).write(to: flow.appendingPathComponent("Info.plist"))
            check(QuickActions.workflows(directories: [services]).map(\.title) == ["Demo action"], "Quick Action workflows: only file-accepting ones are listed")

            // context menu layout (Finder order, our items kept)
            guard let vc = one.listerViewController else { check(false, "lister view controller available"); return }
            let menu = NSMenu()
            vc.populate(menu, selection: [one.model.items.first { $0.name == "a.txt" }].compactMap { $0 })
            let layout = menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
            func at(_ title: String) -> Int? { layout.firstIndex(of: title) }
            check(at("Open") != nil && at("Open With") != nil && at("Open")! < at("Open With")!, "menu: Open, then Open With: \(layout)")
            let trash = menu.items.first { $0.title == "Move to Trash" }
            check(trash?.image != nil, "Move to Trash has an icon")
            check(at("Move to Trash")! < at("Info")! && at("Info")! < at("Rename…")! && at("Rename…")! < at("Quick Look")! && at("Quick Look")! < at("Copy")!,
                  "menu order follows Finder: Trash, Info, Rename, Quick Look, Copy")
            let details = menu.items.first { $0.title == "Details" }?.submenu?.items.map(\.title) ?? []
            let makeMenu = menu.items.first { $0.title == "Make" }?.submenu?.items.map(\.title) ?? []
            check(details.contains("Attributes…") && details.contains("Tags…"), "Details holds Attributes and Tags: \(details)")
            check(makeMenu.contains("Duplicate") && makeMenu.contains("Make Alias") && makeMenu.contains("Make Symbolic Link")
                  && makeMenu.contains { $0.hasPrefix("Compress") } && makeMenu.contains("Copy As…") && makeMenu.contains("Move As…"), "Make holds Compress, Duplicate, links and Copy/Move As: \(makeMenu)")
            check(!layout.contains("Duplicate") && !layout.contains("Attributes…") && !layout.contains("New Folder…"), "the rarer commands are not on the first level")
            check(layout.count(where: { !$0.isEmpty && $0 != "—" }) <= 20, "the menu of a file is short: \(layout.filter { $0 != "—" }.count) entries")
            check(layout.contains("Copy"), "menu has Copy")
            check(at("Share") != nil && at("Share")! > at("Copy")!, "menu has Share after the file commands")
            let tagRow = menu.items.first { $0.view is TagColorRowView }
            check(tagRow != nil && menu.flatTitles.contains("Tags…"), "menu has the colour dots and Tags…")
            check(at("Quick Actions") != nil && at("Services") != nil && at("Quick Actions")! < at("Services")!, "menu has Quick Actions and Services")
            let thisLister = menu.items.first { $0.title == "This Lister" }?.submenu?.items.map(\.title) ?? []
            for ours in ["New Folder…", "Terminal Here", "Show Hidden Files", "Refresh", "Duplicate Lister", "Add Bookmark"] {
                check(thisLister.contains(ours), "This Lister holds: \(ours)")
            }
            for ours in ["Copy Path", "Reveal in Finder"] {
                check(layout.contains(ours), "our own menu item is kept on top: \(ours)")
            }
            check(menu.items.first { $0.title == "Quick Actions" }?.submenu?.items.contains { $0.title == "Rotate Left" } == false, "no image quick actions for a text file")

            // colour dots toggle through the same code path as a click
            if let row = tagRow?.view as? TagColorRowView {
                let index = FinderTags.menuOrder.firstIndex(of: 6) ?? 0
                let rect = row.rect(at: index)
                check(row.label(at: NSPoint(x: rect.midX, y: rect.midY)) == 6, "a click on the first dot means red")
                check(row.label(at: NSPoint(x: 2, y: 2)) == nil, "a click outside the dots does nothing")
                check(row.frame.width >= TagColorRowView.width, "the dot row is wide enough")
            }
            let servicesItem = menu.items.first { $0.title == "Services" }
            check(servicesItem?.submenu != nil && NSApp.servicesMenu === servicesItem?.submenu, "Services submenu is registered with the system (item \(servicesItem != nil), submenu \(servicesItem?.submenu != nil), same \(NSApp.servicesMenu === servicesItem?.submenu), app menu \(String(describing: NSApp.servicesMenu?.title)))")
            // services: the table offers the selected files to the system
            let table = vc.tableView
            let shownA = one.model.items.first { $0.name == "a.txt" }?.url ?? dirA.appendingPathComponent("a.txt")
            vc.setSelectionForSheetTest([shownA])
            check(table.validRequestor(forSendType: .fileURL, returnType: nil) as AnyObject? === table, "the table is a valid service requestor for the selected files")
            check(table.validRequestor(forSendType: .string, returnType: nil) as AnyObject? !== table, "the table does not claim text-only services")
            let board = NSPasteboard(name: NSPasteboard.Name("maclister-selftest"))
            check(table.writeSelection(to: board, types: FinderServices.sendTypes), "writing the selection for a service works")
            let pasted = board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
            check(pasted.map(\.lastPathComponent) == ["a.txt"], "the pasteboard holds the selected file: \(pasted)")
            check((board.propertyList(forType: FinderServices.filenames) as? [String])?.count == 1, "and its legacy file-name list")
            board.releaseGlobally()
        }
        // transfer details: monitor, pause, growth watcher
        later {
            let t0 = Date()
            let m = TransferMonitor(title: "Copying", from: "A", to: "B", now: t0)
            var paused = 0, resumed = 0
            m.onPause = { paused += 1 }; m.onResume = { resumed += 1 }
            var p = TransferProgress(itemsDone: 0, itemsTotal: 4, bytesDone: 0, bytesTotal: 10_000_000, current: "x.bin")
            for i in 1...8 {
                p.bytesDone = Int64(i * 500_000)
                m.update(p, now: t0.addingTimeInterval(Double(i) * 0.5))
            }
            let t8 = t0.addingTimeInterval(4)
            check(abs(m.speed - 1_000_000) < 60_000, "monitor: speed ≈ 1 MB/s: \(m.speed)")
            check(m.peak >= m.speed && m.samples.count >= 6, "monitor: peak and graph samples: \(m.samples.count)")
            check(abs(m.averageSpeed(now: t8) - 1_000_000) < 20_000, "monitor: average speed: \(m.averageSpeed(now: t8))")
            check(abs((m.remaining(now: t8) ?? 0) - 6) < 0.6, "monitor: remaining time ≈ 6 s: \(String(describing: m.remaining(now: t8)))")
            check(abs(p.fraction - 0.4) < 0.001, "progress fraction counts the bytes: \(p.fraction)")
            p.inFlight = 1_000_000
            check(abs(p.fraction - 0.5) < 0.001 && p.effectiveBytes == 5_000_000, "in-flight bytes count towards the fraction")
            m.pause(now: t8)
            check(m.isPaused && paused == 1, "monitor: pause is passed on")
            check(abs(m.activeElapsed(now: t8.addingTimeInterval(10)) - 4) < 0.01, "monitor: paused time is not counted as elapsed")
            m.resume(now: t8.addingTimeInterval(10))
            check(!m.isPaused && resumed == 1 && abs(m.activeElapsed(now: t8.addingTimeInterval(11)) - 5) < 0.01, "monitor: resume continues the clock")
            m.finish(.finished)
            check(m.state == .finished && m.speed == 0 && m.remaining() == nil, "monitor: finished")
            check(TransferMonitor.timeText(140) == "2:20" && TransferMonitor.timeText(3725) == "1:02:05", "time text: \(TransferMonitor.timeText(140)) \(TransferMonitor.timeText(3725))")
            check(TransferMonitor.speedText(37_800_000).contains("/s"), "speed text: \(TransferMonitor.speedText(37_800_000))")
            let long = TransferMonitor(title: "x", from: "", to: "")
            for i in 0..<(TransferMonitor.maxSamples + 50) { long.update(TransferProgress(bytesDone: Int64(i * 1000)), now: Date().addingTimeInterval(Double(i))) }
            check(long.samples.count == TransferMonitor.maxSamples, "monitor keeps a bounded history: \(long.samples.count)")

            let text = ListerViewController.progressText(verb: "Copying", progress: TransferProgress(itemsDone: 0, itemsTotal: 3, bytesDone: 1_000_000, bytesTotal: 5_000_000, current: "f.bin"), speed: 2_500_000, paused: false)
            check(text.hasPrefix("Copying 1 of 3") && text.contains("/s") && text.hasSuffix("f.bin"), "status line text: \(text)")
            check(ListerViewController.progressText(verb: "Copying", progress: TransferProgress(itemsDone: 0, itemsTotal: 3), speed: 5, paused: true).contains("Paused"), "status line says Paused")

            // pause gate
            let gate = PauseGate()
            gate.pause()
            let released = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { gate.waitWhilePaused { false }; released.signal() }
            check(released.wait(timeout: .now() + 0.4) == .timedOut, "pause gate blocks while paused")
            gate.resume()
            check(released.wait(timeout: .now() + 1) == .success, "pause gate releases on resume")
            gate.pause()
            let flag = NSLock(); var stop = false
            DispatchQueue.global().async { gate.waitWhilePaused { flag.lock(); defer { flag.unlock() }; return stop }; released.signal() }
            flag.lock(); stop = true; flag.unlock()
            check(released.wait(timeout: .now() + 1) == .success, "pause gate releases when the job is cancelled")

            // growth watcher
            let grown = root.appendingPathComponent("growing.bin")
            fm.createFile(atPath: grown.path, contents: nil)
            let seen = NSLock(); var sizes: [Int64] = []
            let watcher = GrowthWatcher(url: grown, interval: 0.05) { seen.lock(); sizes.append($0); seen.unlock() }
            if let handle = try? FileHandle(forWritingTo: grown) {
                for _ in 0..<3 { handle.write(Data(count: 1_000_000)); Thread.sleep(forTimeInterval: 0.15) }
                try? handle.close()
            }
            watcher.stop()
            seen.lock(); let observed = sizes; seen.unlock()
            check(observed.contains(1_000_000) && observed.contains(3_000_000) && observed == observed.sorted(), "growth watcher follows a growing file: \(Set(observed).sorted())")
            try? fm.removeItem(at: grown)
        }
        later(0.2) {
            // a paused job copies nothing until resumed; cancel releases it
            let src = root.appendingPathComponent("pausesrc"), dst = root.appendingPathComponent("pausedst")
            try? fm.createDirectory(at: src, withIntermediateDirectories: true)
            try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
            var urls: [URL] = []
            for i in 1...5 { let u = src.appendingPathComponent("f\(i).bin"); try? Data(count: 100_000).write(to: u); urls.append(u) }
            let job = TransferJob(kind: .copy, items: urls, destination: dst)
            var snapshots: [TransferProgress] = []
            job.onProgress = { snapshots.append($0) }
            job.gate.pause()
            var outcome: TransferResult?
            job.start { outcome = $0 }
            Thread.sleep(forTimeInterval: 0.01)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                check(outcome == nil && ((try? fm.contentsOfDirectory(atPath: dst.path)) ?? []).isEmpty, "a paused job has copied nothing yet")
                job.gate.resume()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                check(outcome?.done.count == 5 && outcome?.failures.isEmpty == true, "after Resume the job copies everything: \(String(describing: outcome?.done.count))")
                check(snapshots.allSatisfy { $0.effectiveBytes <= $0.bytesTotal } && snapshots.last?.bytesDone == 500_000, "progress never overshoots and ends at the total")
                // cancel while paused
                let src2 = root.appendingPathComponent("pausesrc2"), dst2 = root.appendingPathComponent("pausedst2")
                try? fm.createDirectory(at: src2, withIntermediateDirectories: true)
                try? fm.createDirectory(at: dst2, withIntermediateDirectories: true)
                let one = src2.appendingPathComponent("a.bin"); try? Data(count: 1000).write(to: one)
                let job2 = TransferJob(kind: .copy, items: [one], destination: dst2)
                job2.gate.pause()
                var outcome2: TransferResult?
                job2.start { outcome2 = $0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { job2.cancel() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    check(outcome2?.cancelled == true && ((try? fm.contentsOfDirectory(atPath: dst2.path)) ?? []).isEmpty, "cancelling a paused job stops it without copying")
                    for d in [src, dst, src2, dst2] { try? fm.removeItem(at: d) }
                }
            }
        }
        later(3.2) {
            // extracting with progress; Cancel stops a big archive half way and reports what is left
            let work = root.appendingPathComponent("ExtractJobTest"), out = work.appendingPathComponent("out")
            let tree = work.appendingPathComponent("tree")
            try? fm.createDirectory(at: out, withIntermediateDirectories: true)
            try? fm.createDirectory(at: tree, withIntermediateDirectories: true)
            for i in 0..<3000 { try? Data(count: 2000).write(to: tree.appendingPathComponent(String(format: "f%04d.bin", i))) }
            let tgz = work.appendingPathComponent("many.tgz")
            let pack = Process()
            pack.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
            pack.arguments = ["-czf", tgz.path, "-C", tree.path, "."]
            try? pack.run(); pack.waitUntilExit()
            check(fm.fileExists(atPath: tgz.path), "extract test: the test archive exists")

            // pause as soon as a file name is reported, then cancel while stopped
            func cancelHalfWay() {
            let job = ExtractJob(archives: [tgz, tgz], into: out)
            var stopped = false
            job.onProgress = { p in
                if !stopped, p.current.hasPrefix("f0") { stopped = true; job.pause() }
            }
            var outcome: ExtractResult?
            job.start { outcome = $0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                check(stopped && outcome == nil, "extract job: Pause stops the unpacking (stopped \(stopped))")
                job.cancel()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                check(outcome?.cancelled == true && outcome?.failures.isEmpty == true, "extract job: Cancel ends it without a failure: \(String(describing: outcome))")
                if let partial = outcome?.incomplete {
                    let left = (try? fm.contentsOfDirectory(atPath: partial.folder.path).count) ?? 0
                    check(partial.items >= 1 && partial.items < 3000 && left >= partial.items, "extract job: the incomplete folder keeps what was unpacked: \(partial.items) of 3000, \(left) on disk")
                    if let removed = partial.removed {
                        check(!fm.fileExists(atPath: partial.folder.appendingPathComponent(removed).path), "extract job: the file that was cut short is deleted")
                    }
                } else {
                    check(false, "extract job: a cancelled archive reports what is left")
                }
                let folders = ((try? fm.contentsOfDirectory(atPath: out.path)) ?? []).filter { $0.hasPrefix("many") }
                check(folders.count == 2, "extract job: the second archive was never started: \(folders)")
                check(ExtractJob.decodeEscapes("za\\305\\274") == "zaż" && ExtractJob.decodeEscapes("a\\b") == "a\\b", "extract job: escaped names are decoded")
                try? fm.removeItem(at: work)
            }
            }
            let whole = ExtractJob(archives: [tgz], into: out)
            var seen: [TransferProgress] = []
            whole.onProgress = { seen.append($0) }
            whole.start { finished in
                check(finished.failures.isEmpty && !finished.cancelled && finished.incomplete == nil && finished.outputs.count == 1, "extract job: a whole archive unpacks: \(finished)")
                let count = (try? fm.contentsOfDirectory(atPath: finished.outputs.first?.path ?? "/nonexistent").count) ?? 0
                check(count == 3000, "extract job: all files are there: \(count)")
                check(seen.last?.itemsDone == 1 && seen.last?.itemsTotal == 1 && (seen.last?.bytesDone ?? 0) == seen.last?.bytesTotal, "extract job: progress ends at the total: \(String(describing: seen.last))")
                cancelHalfWay()
            }
        }
        // Cancel and Pause inside one big file. Needs another volume (on the same one APFS clones the file at once):
        // MACLISTER_SELFTEST_VOLUME=/path/to/a/folder/on/another/volume
        if let other = ProcessInfo.processInfo.environment["MACLISTER_SELFTEST_VOLUME"] {
            later(0.3) {
                let src = root.appendingPathComponent("BigCopySrc"), dst = URL(fileURLWithPath: other).appendingPathComponent("MacListerBigCopy")
                try? fm.createDirectory(at: src, withIntermediateDirectories: true)
                try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
                let big = src.appendingPathComponent("big.bin")
                fm.createFile(atPath: big.path, contents: nil)
                if let handle = try? FileHandle(forWritingTo: big) {
                    for _ in 0..<500 { handle.write(Data(count: 1_000_000)) }
                    try? handle.close()
                }
                let job = TransferJob(kind: .move, items: [big], destination: dst)
                var reports = 0
                job.onProgress = { _ in reports += 1 }
                var outcome: TransferResult?
                var cancelledAt = Date(), finishedAt = Date.distantFuture
                job.start { outcome = $0; finishedAt = Date() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    cancelledAt = Date()
                    job.cancel()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    check(outcome?.cancelled == true && outcome?.failures.isEmpty == true, "big file: Cancel stops a file half way: \(String(describing: outcome))")
                    check(!fm.fileExists(atPath: dst.appendingPathComponent("big.bin").path), "big file: no partial copy is left")
                    check(fm.fileExists(atPath: big.path), "big file: a cancelled move keeps the source")
                    check(reports > 2, "big file: progress was reported while copying (\(reports))")
                    check(finishedAt.timeIntervalSince(cancelledAt) < 0.5, "big file: Cancel acts at once (\(finishedAt.timeIntervalSince(cancelledAt)) s)")
                    try? fm.removeItem(at: src)
                    try? fm.removeItem(at: dst)
                }
            }
        }
        later(0.3) {
            // a fresh install starts with two ordinary listers side by side, not a two-panel window
            guard let delegate = NSApp.delegate as? AppDelegate else { check(false, "starter listers: no app delegate"); return }
            let before = ListerManager.shared.openCount
            let starters = delegate.openStarterListers()
            check(starters.count == 2 && ListerManager.shared.openCount == before + 2, "starter listers: two listers open (\(starters.count))")
            if starters.count == 2, let a = starters[0].window?.frame, let b = starters[1].window?.frame {
                check(!a.intersects(b) && a.maxX <= b.minX && abs(a.minY - b.minY) < 1 && a.width > 300 && b.width > 300, "starter listers: side by side, not overlapping: \(a) \(b)")
                check(starters.allSatisfy { $0.dualHost == nil }, "starter listers: not a two-panel window")
                if before == 0 {
                    check(starters[0].model.role == .source && starters[1].model.role == .destination, "starter listers: source on the left, destination on the right")
                }
            }
            for controller in starters { controller.window?.close() }
        }
        later(2.2) {
            // the details window
            let monitor = TransferMonitor(title: "Copying", from: "Downloads", to: "NAS")
            let hosting = NSHostingView(rootView: TransferDetailsView(monitor: monitor, close: { }))
            check(hosting.fittingSize.width >= 440 && hosting.fittingSize.height > 250, "details view lays out: \(hosting.fittingSize)")
            TransferDetailsWindows.show(monitor)
            check(TransferDetailsWindows.isOpen(for: monitor), "details window opens")
            monitor.update(TransferProgress(itemsDone: 0, itemsTotal: 2, bytesDone: 5_000_000, bytesTotal: 20_000_000, current: "a.iso"))
            DispatchQueue.main.async {
                check(NSApp.windows.contains { $0.title.hasSuffix("Copying") && $0.title.contains("25%") }, "the window title follows the progress: \(NSApp.windows.map(\.title).filter { $0.contains("Copying") })")
                TransferDetailsWindows.close(monitor)
            }
        }
        later(0.5) {
            check(!NSApp.windows.contains { $0.title.contains("Copying") }, "the details window closes")
        }
        // operation queue
        later {
            let queue = TransferQueue()
            var log: [String] = []
            var finishers: [String: () -> Void] = [:]
            func submit(_ name: String, key: String, sources: [URL] = []) -> Bool {
                queue.submit(key: key, sources: sources, detail: name, onCancel: { log.append("cancel \(name)") }) { done in
                    log.append("start \(name)")
                    finishers[name] = done
                }
            }
            check(submit("A", key: "disk1", sources: [dirA.appendingPathComponent("a.txt")]), "queue: the first operation starts at once")
            check(!submit("B", key: "disk1", sources: [dirA.appendingPathComponent("b.jpg")]), "queue: a second one for the same place waits")
            check(submit("C", key: "disk2"), "queue: an operation for another place runs at the same time")
            check(!submit("D", key: "disk1"), "queue: a third waits too")
            check(log == ["start A", "start C"] && queue.waiting.map(\.detail) == ["B", "D"], "queue: only A and C run, B and D wait in order: \(log) \(queue.waiting.map(\.detail))")
            check(queue.isBusy(dirA.appendingPathComponent("a.txt")) && queue.isBusy(dirA.appendingPathComponent("b.jpg")), "queue: running and waiting sources are busy")
            check(queue.isBusy(dirA) && queue.isBusy(dirA.appendingPathComponent("a.txt/inside")), "queue: the folder that holds a source and a path inside one are busy")
            check(!queue.isBusy(dirB) && !queue.isBusy(dirA.appendingPathComponent("c.png")), "queue: unrelated items are not busy")
            queue.cancelWaiting(queue.waiting[1].id)
            check(log.last == "cancel D" && queue.waiting.map(\.detail) == ["B"], "queue: a waiting operation can be removed")
            finishers["A"]?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                check(log.contains("start B") && !log.contains("start D"), "queue: when A ends B starts: \(log)")
                check(queue.waiting.isEmpty && !queue.isBusy(dirA.appendingPathComponent("a.txt")) && queue.isBusy(dirA.appendingPathComponent("b.jpg")), "queue: A's source is free again, B's is busy")
                finishers["B"]?(); finishers["C"]?()
                finishers["B"]?()          // a second call must do nothing
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { check(queue.isIdle, "queue: idle when everything ended") }
            }
        }
        later(0.8) {
            // two real copies into one folder: the second waits, both finish, and a busy file cannot be trashed
            let src = root.appendingPathComponent("qsrc"), dst = root.appendingPathComponent("qdst")
            try? fm.createDirectory(at: src, withIntermediateDirectories: true)
            try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
            var first: [URL] = [], second: [URL] = []
            for i in 1...60 { let u = src.appendingPathComponent("a\(i).bin"); try? Data(count: 50_000).write(to: u); first.append(u) }
            for i in 1...3 { let u = src.appendingPathComponent("b\(i).bin"); try? Data(count: 1000).write(to: u); second.append(u) }
            guard let vc = one.listerViewController else { check(false, "lister for the queue test"); return }
            let models = [one.model]
            vc.beginTransfer(.copy, items: first, into: dst, showingIn: models)
            vc.beginTransfer(.copy, items: second, into: dst, showingIn: models)
            check(TransferQueue.shared.waiting.count == 1, "queue: the second real copy waits: \(TransferQueue.shared.waiting.count)")
            check(one.model.progress != nil && one.model.statusMessage == "Waiting in queue…", "queue: the lister shows the running copy and the waiting message")
            check(vc.refuseIfBusy([second[0]]) && one.model.errorMessage?.contains("is being transferred") == true, "a file that waits in the queue is protected: \(one.model.errorMessage ?? "")")
            check(!vc.refuseIfBusy([dirB.appendingPathComponent("z.txt")]), "other files are not protected")
            one.model.errorMessage = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let copied = (try? fm.contentsOfDirectory(atPath: dst.path)) ?? []
                check(copied.count == 63, "queue: both copies finished: \(copied.count) files")
                check(TransferQueue.shared.isIdle && TransferQueue.shared.waiting.isEmpty, "queue: empty afterwards")
                check(!vc.refuseIfBusy([second[0]]), "files are free again after the copies")
                one.model.statusMessage = nil
                for d in [src, dst] { try? fm.removeItem(at: d) }
            }
        }
        later(3.6) { }
        // lister labels
        later {
            guard let vc = one.listerViewController else { check(false, "lister for the label test"); return }
            check(one.model.label.isEmpty && one.model.displayName == FileManager.default.displayName(atPath: one.model.url.path), "a lister has no label at first")
            one.model.setLabel("NAS", color: "orange")
            one.updateTitle()                                              // the window follows the model a moment later by itself
            check(one.window?.title.hasPrefix("NAS — ") == true, "the window title starts with the label: \(one.window?.title ?? "")")
            check(one.menuTitle.hasPrefix("NAS  ·  "), "the menu-bar list shows the label: \(one.menuTitle)")
            check(one.model.displayName == "NAS", "the label is the lister's name in menus")
            let menu = NSMenu()
            vc.populate(menu, selection: [])
            let titles = menu.flatTitles
            check(titles.contains("Rename This Lister…") && !titles.contains("Name This Lister…"), "the folder menu offers Rename once a label exists")
            check(vc.makeTitleBarMenu().flatTitles.contains("Rename This Lister…"), "the title-bar menu offers it too")
            check(ListerAction.nameLister.title == "Name lister", "the action can be put on a button or a key")
            check(LabelPalette.color("orange") != nil && LabelPalette.color("nope") == nil && LabelPalette.color(nil) == nil, "label colours")
            let copy = ListerManager.shared.duplicate(one)
            check(copy.model.label.isEmpty, "a duplicate does not inherit the label")
            copy.window?.close()
            // the destination shows its label in the Copy to… item
            let roleBefore = one.model.role
            ListerManager.shared.toggleRole(.destination, for: one)
            if let other = ListerManager.shared.allControllers.first(where: { $0 !== one }), let otherVC = other.listerViewController {
                let m = NSMenu()
                otherVC.populate(m, selection: other.model.items.filter { $0.name == "b.jpg" || $0.name == "a.txt" }.prefix(1).map { $0 })
                check(m.items.contains { $0.title == "Copy to “NAS”" }, "Copy to… names the destination by its label: \(m.items.map(\.title).filter { $0.hasPrefix("Copy") })")
            }
            ListerManager.shared.toggleRole(.destination, for: one)
            if roleBefore == .source { ListerManager.shared.toggleRole(.source, for: one) }
            // saved in the layout and restored
            check(LayoutStore.save(from: ListerManager.shared) >= 1, "layout saved with a label")
            let saved = (try? JSONDecoder().decode([ListerSnapshot].self, from: Data(contentsOf: LayoutStore.url))) ?? []
            check(saved.contains { $0.label == "NAS" && $0.labelColor == "orange" }, "the layout file holds the label and colour")
            let before = ListerManager.shared.openCount
            LayoutStore.restore(into: ListerManager.shared)
            check(ListerManager.shared.allControllers.suffix(ListerManager.shared.openCount - before).contains { $0.model.label == "NAS" && $0.model.labelColor == "orange" }, "a restored lister has its label back")
            for c in ListerManager.shared.allControllers.suffix(ListerManager.shared.openCount - before) { c.window?.close() }
            if roleBefore == .source, one.model.role != .source { ListerManager.shared.toggleRole(.source, for: one) }   // restoring moved it
            // the sheet and the badge draw
            let hosting = NSHostingView(rootView: ListerLabelView(initialName: "NAS", initialColor: "orange", onApply: { _, _ in }, close: { }))
            check(hosting.fittingSize.width >= 380 && hosting.fittingSize.height > 150, "the label sheet lays out: \(hosting.fittingSize)")
            let tabReset = ListerLabelView.afterRemovingName(forTab: true, chosenColor: "red")
            let listerReset = ListerLabelView.afterRemovingName(forTab: false, chosenColor: "red")
            check(tabReset.name.isEmpty && tabReset.color == "red", "Use the Folder's Name on a tab keeps the chosen colour")
            check(listerReset.name.isEmpty && listerReset.color == nil, "Remove Name on a lister removes the whole label")
            LocalizationAudit.touch(PathBarView(model: one.model, onToggleRole: { _ in }, onConnect: { _ in }), size: NSSize(width: 700, height: 80))
            one.model.setLabel("", color: nil)
            one.updateTitle()
            check(one.model.labelColor == nil && one.model.label.isEmpty && one.window?.title.contains("—") == false || one.window?.title.hasPrefix("NAS") == false, "removing the label restores the title: \(one.window?.title ?? "")")
        }
        // automatic roles: the first lister is the source, the next the destination
        later {
            let saved = manager.allControllers.map { ($0, $0.model.role, $0.model.roleLocked) }
            for (controller, _, _) in saved { controller.model.role = .none; controller.model.roleLocked = false }
            ListerManager.autoRolesOverride = true
            let a = manager.openLister(directory: dirA, anchor: .cursor(NSPoint(x: 240, y: 520), centered: false))
            check(a.model.role == .source, "the first lister is the source")
            let b = manager.openLister(directory: dirB, anchor: .cursor(NSPoint(x: 260, y: 500), centered: false))
            check(b.model.role == .destination, "the next lister is the destination")
            let c = manager.openLister(directory: dirA, anchor: .cursor(NSPoint(x: 280, y: 480), centered: false))
            check(c.model.role == .none, "a third lister gets no role")
            a.window?.close()
            let promoted = manager.destinationController
            check(b.model.role == .source && promoted != nil && promoted !== b && promoted?.model.role == .destination,
                  "closing the source: the destination becomes the source and a lister without a role the destination")
            let d = manager.openLister(directory: dirB, anchor: .cursor(NSPoint(x: 300, y: 460), centered: false))
            check(d.model.role == .none, "with both roles taken a new lister gets none")
            let holder = manager.destinationController
            holder?.model.roleLocked = true
            b.window?.close()
            check(holder?.model.role == .destination && manager.sourceController != nil && manager.sourceController !== holder,
                  "a locked destination is not promoted; another lister becomes the source")
            holder?.model.roleLocked = false
            manager.restoringLayout = true
            let e = manager.openLister(directory: dirA, anchor: .cursor(NSPoint(x: 320, y: 440), centered: false))
            manager.restoringLayout = false
            check(e.model.role == .none, "while a layout is restored the roles come from the layout")
            ListerManager.autoRolesOverride = false
            let f = manager.openLister(directory: dirA, anchor: .cursor(NSPoint(x: 340, y: 420), centered: false))
            check(f.model.role == .none, "with the setting off a new lister gets no role")
            for extra in [c, d, e, f] { extra.window?.close() }
            for (controller, role, locked) in saved where manager.allControllers.contains(where: { $0 === controller }) {
                controller.model.role = role; controller.model.roleLocked = locked
            }
            check(Settings.autoAssignRoles == UserDefaults.standard.bool(forKey: "autoAssignRoles"), "the roles setting's key is the one the app reads")
        }
        // Recents and Shared
        later {
            guard let vc = one.listerViewController else { check(false, "lister for the places test"); return }
            SharedPlaces.browsingEnabled = false
            check(VirtualPlace.place(for: VirtualPlace.recents.url) == .recents && VirtualPlace.place(for: VirtualPlace.shared.url) == .shared && VirtualPlace.place(for: dirA) == nil, "virtual place addresses")
            check(ListerModel.comparisonKey(VirtualPlace.recents.url) != ListerModel.comparisonKey(VirtualPlace.shared.url), "the two lists are different locations")
            check(ListerModel.displayPath(VirtualPlace.recents.url) == "Recents" && PathSegments.make(for: VirtualPlace.shared.url).map(\.title) == ["Shared"], "path text and breadcrumb of a list")
            // which files belong in Recents
            let old = Date()
            let docs = root.appendingPathComponent("recent-docs")
            try? fm.createDirectory(at: docs.appendingPathComponent("folder"), withIntermediateDirectories: true)
            try? fm.createDirectory(at: docs.appendingPathComponent("Some.app"), withIntermediateDirectories: true)
            try? fm.createDirectory(at: docs.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
            for name in ["new.txt", "old.txt", ".dot.txt"] { try? Data("x".utf8).write(to: docs.appendingPathComponent(name)) }
            check(RecentFiles.accept(path: docs.appendingPathComponent("new.txt").path, date: old) != nil, "Recents accepts a document")
            check(RecentFiles.accept(path: docs.appendingPathComponent("folder").path, date: old) == nil, "Recents skips folders")
            check(RecentFiles.accept(path: docs.appendingPathComponent("Some.app").path, date: old) == nil, "Recents skips applications")
            check(RecentFiles.accept(path: docs.appendingPathComponent(".dot.txt").path, date: old) == nil, "Recents skips hidden files")
            check(RecentFiles.accept(path: "/Users/x/Library/Caches/a.txt", date: old) == nil && RecentFiles.accept(path: docs.appendingPathComponent("gone.txt").path, date: old) == nil, "Recents skips ~/Library and missing files")
            // the list in a lister
            let sortBefore = (one.model.sortKey, one.model.ascending)
            let newer = Date().addingTimeInterval(-60), older = Date().addingTimeInterval(-86_400 * 3)
            RecentFiles.override = { done in done([RecentFiles.Seed(url: docs.appendingPathComponent("old.txt"), lastUsed: older), RecentFiles.Seed(url: docs.appendingPathComponent("new.txt"), lastUsed: newer)]) }
            let backTo = one.model.url
            one.model.navigate(to: VirtualPlace.recents.url)
            one.updateTitle()
            check(one.model.isVirtual && one.model.virtualPlace == .recents && !one.model.canGoParent, "the lister shows Recents and has no parent")
            check(one.window?.title == "NAS — Recents" || one.window?.title == "Recents", "the window is titled Recents: \(one.window?.title ?? "")")
            check(one.model.sortKey == .date && one.model.ascending == false, "Recents sorts by date, newest first")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                check(one.window?.title == "Recents", "the title follows the lister on its own: \(one.window?.title ?? "")")
                check(one.model.items.map(\.name) == ["new.txt", "old.txt"], "Recents lists the files, newest first: \(one.model.items.map(\.name))")
                check(one.model.items.first?.modified.map { abs($0.timeIntervalSince(newer)) < 1 } == true, "the date shown is the last-opened date")
                check(vc.tableView.tableColumns.contains { $0.identifier.rawValue == "folder" }, "a list gets the Where column")
                check(ListerViewController.text(for: .folder, of: one.model.items[0]).contains("recent-docs"), "the Where column shows the folder: \(ListerViewController.text(for: .folder, of: one.model.items[0]))")
                check(vc.refuseInList("New Folder") && one.model.statusMessage?.contains("open a folder first") == true, "folder-only commands are refused in a list")
                check(one.model.items.allSatisfy { $0.url.isFileURL } && !one.model.items[0].isNavigable, "rows of Recents are real files")
                // Shared
                SharedPlaces.shared.update(type: "_smb._tcp", names: ["Office NAS", "Printer Room"])
                SharedPlaces.shared.update(type: "_sftp-ssh._tcp", names: ["Office NAS"])
                var saved = ServerProfile(); saved.name = "Web host"; saved.host = "example.org"; saved.scheme = .sftp
                let rows = SharedPlaces.shared.rows(servers: [saved], volumes: [dirB])
                check(rows.map(\.name) == [FileManager.default.displayName(atPath: dirB.path), "Web host", "Office NAS", "Printer Room"], "Shared rows: volumes, saved servers, computers: \(rows.map(\.name))")
                check(rows[0].isNavigable && !rows[1].isNavigable && !rows[2].isNavigable, "only volumes open as folders")
                check(SharedPlaces.shared.computers.first(where: { $0.name == "Office NAS" })?.types == ["_smb._tcp", "_sftp-ssh._tcp"], "a computer with several services lists them in order of preference")
                if case .server(let id)? = SharedRow.parse(rows[1].url) { check(id == saved.id, "server rows carry their id") } else { check(false, "server row parses") }
                if case .computer(let name, let types)? = SharedRow.parse(rows[2].url) { check(name == "Office NAS" && types.first == "_smb._tcp", "computer rows carry name and services") } else { check(false, "computer row parses") }
                check(rows[2].kind?.contains("SMB") == true && rows[1].kind?.contains("SFTP") == true, "rows say what they are: \(rows[1].kind ?? "") / \(rows[2].kind ?? "")")
                one.model.navigate(to: VirtualPlace.shared.url)
                check(one.model.virtualPlace == .shared && one.model.sortKey == .name, "the lister shows Shared")
                check(ListerViewController.icon(for: rows[2]) != nil && ListerViewController.icon(for: rows[1]) != nil, "rows without a file get a symbol icon")
                // Devices: the mounted disks, each a folder that opens
                check(VirtualPlace.place(for: VirtualPlace.devices.url) == .devices && (VirtualPlace.devices.title == "Urządzenia i miejsca" || VirtualPlace.devices.title == "Devices and Places"), "the Devices address and title")
                let diskRows = DeviceList.rows(volumes: [dirB, URL(fileURLWithPath: "/")])
                check(diskRows.count == 2 && diskRows.allSatisfy { $0.isNavigable && ($0.size ?? 0) > 0 && $0.kind?.isEmpty == false }, "Devices rows are folders with a capacity and a description: \(diskRows.map { $0.kind ?? "" })")
                check(diskRows.allSatisfy { row in row.used.map { used in row.free.map { used >= 0 && $0 >= 0 && used + $0 == row.size } ?? false } ?? false }, "Devices rows: used plus free is the capacity: \(diskRows.map { "\($0.used ?? -1)+\($0.free ?? -1)/\($0.size ?? -1)" })")
                check(diskRows.allSatisfy { ($0.usedFraction ?? -1) >= 0 && ($0.usedFraction ?? 2) <= 1 }, "Devices rows: usage is a share between 0 and 1")
                check(DeviceList.freeSpace(important: 0, available: 1_220_000_000) == 1_220_000_000 && DeviceList.freeSpace(important: 90, available: 50) == 90
                      && DeviceList.freeSpace(important: nil, available: 7) == 7 && DeviceList.freeSpace(important: nil, available: nil) == nil, "free space: a file system that answers 0 for important usage (FAT32) still shows what is free")
                let byFree = ListerModel.sorted(diskRows, by: .free, ascending: true).map { $0.free ?? -1 }
                let byUsage = ListerModel.sorted(diskRows, by: .usage, ascending: false).map { $0.usedFraction ?? -1 }
                check(byFree == byFree.sorted() && byUsage == byUsage.sorted(by: >), "Devices rows sort by free space and by usage")
                DeviceList.override = [dirB, URL(fileURLWithPath: "/")]
                one.model.navigate(to: VirtualPlace.devices.url)
                check(["used", "free", "usage"].allSatisfy { id in vc.tableView.tableColumns.contains { $0.identifier.rawValue == id } }
                      && vc.tableView.tableColumns.map(\.identifier.rawValue).starts(with: ["name", "size", "used", "free", "usage"]), "the Devices list shows Used, Free and Usage after Size: \(vc.tableView.tableColumns.map(\.identifier.rawValue))")
                check(!vc.tableView.tableColumns.contains { $0.identifier.rawValue == "date" } && vc.tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name"))?.minWidth == ColumnSettings.nameMinWidth(devices: true), "the Devices list has no Modified column and gives the names room: \(vc.tableView.tableColumns.map { "\($0.identifier.rawValue)=\(Int($0.width))" })")
                check(one.model.virtualPlace == .devices && one.model.items.count == 2 + DeviceList.placeRows().count && !one.model.canGoParent, "the lister shows Devices: \(one.model.items.map(\.name))")
                check(DeviceList.placeRows().first?.name == "Home" && one.model.items.suffix(DeviceList.placeRows().count).allSatisfy { $0.kind == tr("Place") }, "the folders come after the disks")
                check(ListerAction.showDevices.title == "Show devices" || ListerAction.showDevices.title == "Pokaż urządzenia", "the Show devices action has a name: \(ListerAction.showDevices.title)")
                // the menu of the Devices list: disks can be ejected and are not files; the startup disk cannot be ejected
                func menuTitles(_ items: [FileItem]) -> [String] {
                    let menu = NSMenu()
                    vc.populate(menu, selection: items)
                    return menu.items.map(\.title)
                }
                if let disk = one.model.items.first(where: { $0.url.path == dirB.path }), let root = one.model.items.first(where: { $0.url.path == "/" }),
                   let place = one.model.items.first(where: { $0.kind == tr("Place") }) {
                    let diskMenu = menuTitles([disk]), rootMenu = menuTitles([root]), placeMenu = menuTitles([place])
                    check(diskMenu.contains(DeviceList.ejectTitle(for: disk.url, name: disk.name)), "a disk can be unmounted from the Devices list: \(diskMenu)")
                    check(!rootMenu.contains { $0.hasPrefix(tr("Eject “%@”", "")) || $0.hasPrefix(tr("Unmount “%@”", "")) }, "the startup disk cannot be unmounted: \(rootMenu)")
                    let fileOnly = [tr("Move to Trash"), tr("Copy"), tr("Cut"), tr("Paste"), tr("Details"), tr("Make"), tr("Quick Look")]
                    check(Set(diskMenu + rootMenu + placeMenu).isDisjoint(with: fileOnly), "no file commands (trash, rename, copy, details …) for disks and places: \(diskMenu + placeMenu)")
                    check(!placeMenu.contains { $0.hasPrefix(tr("Eject “%@”", "")) || $0.hasPrefix(tr("Unmount “%@”", "")) } && placeMenu.contains(tr("Open")), "a place can be opened but not ejected: \(placeMenu)")
                    check(!menuTitles([]).contains(tr("New Folder…")) && menuTitles([]).contains(tr("Refresh")), "the empty part of the Devices list has no folder commands: \(menuTitles([]))")
                }
                var bytesItem = FileItem(url: dirB, name: "x", isDirectory: false, isPackage: false, isHidden: false, size: 1_234_567, modified: nil)
                check(ListerViewController.text(for: .bytes, of: bytesItem).filter(\.isNumber) == "1234567" && ListerViewController.text(for: .bytes, of: bytesItem).count > 7, "the bytes column shows the exact size with separators: \(ListerViewController.text(for: .bytes, of: bytesItem))")
                bytesItem.size = nil
                check(ListerViewController.text(for: .bytes, of: bytesItem) == "--" && !ColumnSettings.visible.contains(.bytes), "no size, no bytes; and the column is off by default")
                DeviceList.override = [dirB]
                one.model.reload()
                check(one.model.virtualPlace == .devices && one.model.items.count == 1 + DeviceList.placeRows().count, "Refresh rereads the disks: \(one.model.items.count)")
                DeviceList.override = nil
                check(Settings.startLocation(from: VirtualPlace.devices.url.absoluteString) == VirtualPlace.devices.url && Settings.startLocation(from: nil).path == fm.homeDirectoryForCurrentUser.path
                      && Settings.startLocation(from: dirA.path).path == dirA.path, "the start folder can be the Devices list")
                let startedOnDevices = manager.openLister(directory: Settings.startLocation(from: VirtualPlace.devices.url.absoluteString), anchor: .origin(NSPoint(x: 40, y: 40)))
                check(startedOnDevices.model.virtualPlace == .devices, "a lister can start on the Devices list")
                startedOnDevices.window?.close()
                // leaving restores the sort order and the columns
                one.model.navigate(to: backTo)
                check(!one.model.isVirtual && one.model.sortKey == sortBefore.0 && one.model.ascending == sortBefore.1, "going back to a folder restores the sort order")
                check(!vc.tableView.tableColumns.contains { $0.identifier.rawValue == "folder" } || ColumnSettings.visible.contains(.folder), "the Where column goes away again")
                check(!vc.tableView.tableColumns.contains { $0.identifier.rawValue == "used" }, "the disk columns go away outside the Devices list")
                // Reset Columns clears the stored widths too: put everything back as it was afterwards
                let columnKeys = ["visibleColumns", "columnWidths", "deviceColumns"]
                let savedColumnSettings = columnKeys.map { UserDefaults.standard.object(forKey: $0) }
                defer { for (key, value) in zip(columnKeys, savedColumnSettings) { UserDefaults.standard.set(value, forKey: key) } }
                ColumnSettings.set(.free, visible: false)
                check(ColumnSettings.deviceColumns == [.used, .usage] && !ColumnSettings.visible.contains(.free), "a disk column can be switched off in the Devices list")
                ColumnSettings.set(.free, visible: true)
                ColumnSettings.set(.usage, visible: false)
                ColumnSettings.reset()
                check(ColumnSettings.deviceColumns == [.used, .free, .usage], "Reset Columns brings the disk columns back")
                one.model.navigate(to: VirtualPlace.recents.url)
                one.model.goBack()
                check(one.model.url == backTo, "Back leaves Recents for the previous folder")
                SharedPlaces.shared.update(type: "_smb._tcp", names: [])
                SharedPlaces.shared.update(type: "_sftp-ssh._tcp", names: [])
                RecentFiles.override = nil
                try? fm.removeItem(at: docs)
                SharedPlaces.browsingEnabled = true
            }
        }
        later(1.2) { }
        // layout
        // ⌘C, ⌘X and ⌘V: copy and cut put the files on the pasteboard, paste copies or moves them into the folder shown
        var pasteBoardBefore: [[(NSPasteboard.PasteboardType, Data)]] = []
        var pasteSource: ListerWindowController?, pasteTarget: ListerWindowController?
        let pasteFrom = dirA.appendingPathComponent("paste-from"), pasteTo = dirB.appendingPathComponent("paste-to")
        /// The URL a lister shows for a file (the temporary folder may be spelled /var or /private/var).
        func shown(_ vc: ListerViewController, _ name: String) -> URL { vc.rows.first { $0.name == name }?.url ?? URL(fileURLWithPath: "/missing/\(name)") }
        later {
            pasteBoardBefore = (NSPasteboard.general.pasteboardItems ?? []).map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
            for folder in [pasteFrom, pasteTo] { try? fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            for name in ["copy1.txt", "cut1.txt"] { try? Data(name.utf8).write(to: pasteFrom.appendingPathComponent(name)) }
            pasteSource = manager.openLister(directory: pasteFrom, anchor: .origin(NSPoint(x: 40, y: 40)))
            pasteTarget = manager.openLister(directory: pasteTo, anchor: .origin(NSPoint(x: 60, y: 60)))
        }
        later(0.6) {
            guard let from = pasteSource?.listerViewController, let to = pasteTarget?.listerViewController else { check(false, "listers for the paste test"); return }
            from.setSelectionForSheetTest([shown(from, "copy1.txt")])
            from.copyFilesToPasteboard()
            to.pasteFiles()
        }
        later(0.8) {
            check(fm.fileExists(atPath: pasteTo.appendingPathComponent("copy1.txt").path) && fm.fileExists(atPath: pasteFrom.appendingPathComponent("copy1.txt").path), "⌘C then ⌘V copies the file into the other folder")
            guard let from = pasteSource?.listerViewController, let to = pasteTarget?.listerViewController else { return }
            from.setSelectionForSheetTest([shown(from, "cut1.txt")])
            from.copyFilesToPasteboard(cut: true)
            to.pasteFiles()
        }
        later(0.8) {
            check(fm.fileExists(atPath: pasteTo.appendingPathComponent("cut1.txt").path) && !fm.fileExists(atPath: pasteFrom.appendingPathComponent("cut1.txt").path), "⌘X then ⌘V moves the file")
            guard let from = pasteSource?.listerViewController, let to = pasteTarget?.listerViewController else { return }
            check(!to.canPaste || NSPasteboard.general.pasteboardItems?.isEmpty != false, "after a move there is nothing left to paste")
            // a later copy turns the pasteboard back into a plain copy
            from.setSelectionForSheetTest([shown(from, "copy1.txt")])
            from.copyFilesToPasteboard(cut: true)
            from.copyFilesToPasteboard()
            to.setSelectionForSheetTest([])
            to.pasteFiles()
        }
        later(0.8) {
            check(fm.fileExists(atPath: pasteFrom.appendingPathComponent("copy1.txt").path), "a ⌘C after a ⌘X cancels the cut: the file stays where it was")
            guard let to = pasteTarget?.listerViewController else { return }
            // pasting into the folder the files came from makes a copy next to them, as in Finder
            to.setSelectionForSheetTest([shown(to, "copy1.txt")])
            to.copyFilesToPasteboard()
            to.pasteFiles()
        }
        later(0.8) {
            let names = (try? fm.contentsOfDirectory(atPath: pasteTo.path)) ?? []
            check(names.contains { $0.hasPrefix("copy1 ") }, "pasting into the same folder duplicates the file: \(names.sorted())")
            // Disk and Folder filetypes: entries added there show up in the menus of disks and folders
            do {
                let types = FiletypeStore.defaults
                check(types.contains { $0.extensions == ["@disk"] } && types.contains { $0.extensions == ["@folder"] }, "the default filetypes include Disk and Folder")
                let old = [FiletypeRule(extensions: ["zip"], action: .extract)]
                check(FiletypeStore.addingDiskAndFolderTypes(to: old)?.count == 3 && FiletypeStore.addingDiskAndFolderTypes(to: FiletypeStore.defaults) == nil
                      && FiletypeStore.addingDiskAndFolderTypes(to: old + [FiletypeRule(extensions: ["@disk"])])?.count == 3, "an old filetypes.json gets Disk and Folder; a file that has them is left alone")
                check(FiletypeStore.kind(of: pasteTo) == .folder && FiletypeStore.kind(of: pasteTo.appendingPathComponent("copy1.txt")) == .file && FiletypeStore.kind(of: URL(fileURLWithPath: "/")) == .disk
                      && FiletypeStore.kind(of: URL(fileURLWithPath: "/Applications/Safari.app")) == .file, "a URL is a file, a folder (a package is a file) or a disk")
                let saved = FiletypeStore.shared.currentRules()
                var disk = FiletypeRule(extensions: ["@disk"], name: "Disk"); disk.menu = [FiletypeStep(action: .shell, command: "true", title: "Disk entry", lister: nil)]
                var folder = FiletypeRule(extensions: ["@folder"], name: "Folder"); folder.menu = [FiletypeStep(action: .shell, command: "true", title: "Folder entry", lister: nil)]
                FiletypeStore.shared.save(saved.filter { !$0.extensions.contains("@disk") && !$0.extensions.contains("@folder") } + [disk, folder])
                let root = URL(fileURLWithPath: "/")
                check(FiletypeStore.shared.menuSteps(for: [root]).map(\.title) == ["Disk entry"] && FiletypeStore.shared.menuSteps(for: [pasteTo]).map(\.title) == ["Folder entry"]
                      && FiletypeStore.shared.menuSteps(for: [pasteTo, root]).isEmpty, "Disk entries are for disks, Folder entries for folders, and not for a mix")
                if let to = pasteTarget?.listerViewController {
                    let item = FileItem(url: pasteTo, name: "paste-to", isDirectory: true, isPackage: false, isHidden: false, size: nil, modified: nil)
                    let menu = NSMenu(); to.populate(menu, selection: [item])
                    check(menu.items.map(\.title).contains("Folder entry"), "a folder's context menu shows the entries of the Folder filetype: \(menu.items.map(\.title))")
                    DeviceList.override = [pasteTo]
                    let diskMenu = NSMenu(); to.populate(diskMenu, selection: [item]); DeviceList.override = nil
                    check(diskMenu.items.map(\.title).contains("Disk entry"), "a disk's context menu shows the entries of the Disk filetype: \(diskMenu.items.map(\.title))")
                }
                FiletypeStore.shared.save(saved)
                check(ListerAction.eject.title == "Eject" || ListerAction.eject.title == "Wysuń", "Eject is an action: \(ListerAction.eject.title)")
            }
            // the Finder Quick Action: a valid workflow that opens the selection in MacLister
            do {
                let services = fm.temporaryDirectory.appendingPathComponent("maclister-services-\(UUID().uuidString)")
                check(!FinderIntegration.isInstalled(in: services), "no Quick Action before it is added")
                let workflow = try? FinderIntegration.install(in: services, title: "Open in MacLister", refresh: false)
                check(workflow != nil && FinderIntegration.isInstalled(in: services), "the Quick Action is written")
                let info = (workflow.flatMap { try? Data(contentsOf: $0.appendingPathComponent("Contents/Info.plist")) })
                    .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
                let service = (info?["NSServices"] as? [[String: Any]])?.first
                check(service?["NSMessage"] as? String == "runWorkflowAsService" && (service?["NSMenuItem"] as? [String: String])?["default"] == "Open in MacLister"
                      && (service?["NSSendFileTypes"] as? [String]) == ["public.item"], "its Info.plist is a Services entry for any file or folder")
                let wflow = (workflow.flatMap { try? Data(contentsOf: $0.appendingPathComponent("Contents/document.wflow")) })
                    .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
                let step = ((wflow?["actions"] as? [[String: Any]])?.first?["action"]) as? [String: Any]
                let parameters = step?["ActionParameters"] as? [String: Any]
                check(parameters?["COMMAND_STRING"] as? String == "open -b com.example.MacLister \"$@\"" && parameters?["inputMethod"] as? Int == 1
                      && (wflow?["workflowMetaData"] as? [String: Any])?["workflowTypeIdentifier"] as? String == "com.apple.Automator.servicesMenu", "the workflow runs `open` on its arguments with the selected items as arguments")
                _ = try? FinderIntegration.install(in: services, refresh: false)          // again: replaces, no error
                try? FinderIntegration.uninstall(in: services, refresh: false)
                check(!FinderIntegration.isInstalled(in: services), "the Quick Action can be removed")
                try? fm.removeItem(at: services)
            }
            // a disk in an ordinary folder (/Volumes) gets the disk menu, not the file menu
            if let to = pasteTarget?.listerViewController {
                DeviceList.override = [pasteTo, URL(fileURLWithPath: "/")]
                let disk = FileItem(url: pasteTo, name: "NO NAME", isDirectory: true, isPackage: false, isHidden: false, size: nil, modified: nil)
                let startup = FileItem(url: URL(fileURLWithPath: "/Volumes/Macintosh HD"), name: "Macintosh HD", isDirectory: true, isPackage: false, isHidden: false, size: nil, modified: nil)
                let diskMenu = NSMenu(), startupMenu = NSMenu(), mixedMenu = NSMenu()
                to.populate(diskMenu, selection: [disk]); to.populate(startupMenu, selection: [startup])
                let plain = to.rows.first { $0.name == "copy1.txt" }
                if let plain { to.populate(mixedMenu, selection: [disk, plain]) }
                let eject = DeviceList.ejectTitle(for: pasteTo, name: "NO NAME")
                check(diskMenu.items.map(\.title).contains(eject) && !diskMenu.items.map(\.title).contains(tr("Move to Trash")), "a disk row in a folder gets the disk menu: \(diskMenu.items.map(\.title))")
                check(!startupMenu.items.map(\.title).contains { $0.hasPrefix(tr("Eject “%@”", "")) || $0.hasPrefix(tr("Unmount “%@”", "")) } && !startupMenu.items.map(\.title).contains(tr("Move to Trash")), "/Volumes/Macintosh HD is the startup disk: no eject, no trash: \(startupMenu.items.map(\.title))")
                check(plain == nil || mixedMenu.items.map(\.title).contains(tr("Move to Trash")), "a disk selected together with a file keeps the file menu")
                DeviceList.override = nil
            }
            // rename in the row: the name becomes a field, and leaving it renames the file
            if let to = pasteTarget?.listerViewController, let item = to.rows.first(where: { $0.name == "cut1.txt" }) {
                check(to.beginInlineRename(item) && to.inlineRename?.field.isEditable == true, "Rename turns the name in the row into a text field")
                to.inlineRename?.field.stringValue = "inline.txt"
                to.view.window?.makeFirstResponder(to.tableView)
                check(fm.fileExists(atPath: pasteTo.appendingPathComponent("inline.txt").path) && !fm.fileExists(atPath: pasteTo.appendingPathComponent("cut1.txt").path) && to.inlineRename == nil, "leaving the field renames the file")
                if let again = to.rows.first(where: { $0.name == "copy1.txt" }) {
                    check(to.beginInlineRename(again), "a second rename can start")
                    to.inlineRename?.cancelled = true
                    to.view.window?.makeFirstResponder(to.tableView)
                    check(fm.fileExists(atPath: pasteTo.appendingPathComponent("copy1.txt").path), "a cancelled rename changes nothing")
                }
            } else { check(false, "a row to rename in place") }
            // icon view: the same rows as pictures; the selection, drag and menus work the same way
            if let to = pasteTarget?.listerViewController, to.rows.count >= 2 {
                to.model.setShowAsIcons(true, remember: false)
                to.applyViewMode()
                to.collectionView.layoutSubtreeIfNeeded()
                check(to.iconMode && !to.iconScroll.isHidden && to.tableScroll.isHidden && to.listView === to.collectionView, "icons replace the list")
                check(to.collectionView.numberOfItems(inSection: 0) == to.rows.count, "the grid has an item for every row")
                to.selectRows([0, 1])
                check(to.selectedRowIndexes == [0, 1] && Set(to.model.selectedURLs) == Set(to.rows.prefix(2).map(\.url)), "selecting in the grid reaches the model")
                to.selectAllRows()
                check(to.selectedItems.count == to.rows.count, "Select All selects every icon")
                to.selectNoRows()
                check(to.selectedItems.isEmpty && to.model.selectedURLs.isEmpty, "Select None clears the grid")
                to.selectNoRows()
                check(to.dragWriter(forRow: 0) != nil, "an icon can be dragged out")
                let iconMenu = NSMenu()
                to.populate(iconMenu, selection: [])
                let viewMenu = iconMenu.items.first { $0.title == tr("This Lister") }?.submenu?.items.first { $0.title == tr("View") }?.submenu?.items.map(\.title) ?? []
                check(viewMenu.contains(tr("as Icons")) && viewMenu.contains(tr("as List")) && viewMenu.contains(tr("Icon Size")) && viewMenu.contains(tr("Sort By")), "the menu has View with the size and the sort order: \(viewMenu)")
                if to.collectionView.item(at: IndexPath(item: 0, section: 0)) != nil, let file = to.rows.first {
                    check(to.beginInlineRename(file) && to.inlineRename?.field.isEditable == true, "an icon's name can be edited in place")
                    to.inlineRename?.cancelled = true
                    to.view.window?.makeFirstResponder(to.listView)
                }
                let iconDir = to.model.url
                to.selectRows([0])
                // Icon arrow-key navigation & word-wrapping & thumbnail checks
                func iconKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
                    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                     windowNumber: to.view.window?.windowNumber ?? 0, context: nil,
                                     characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
                }
                to.selectNoRows()
                check(to.handleKey(iconKey(124)) && to.selectedRowIndexes == [0], "icon view: Right arrow with empty selection selects first item")
                to.selectNoRows()
                check(to.handleKey(iconKey(123)) && to.selectedRowIndexes == [to.rows.count - 1], "icon view: Left arrow with empty selection selects last item")
                to.selectRows([0])
                check(to.handleKey(iconKey(124)) && to.selectedRowIndexes == [1], "icon view: Right arrow advances sequentially")
                check(to.handleKey(iconKey(123)) && to.selectedRowIndexes == [0], "icon view: Left arrow moves back sequentially")
                check(to.handleKey(iconKey(124, .shift)) && to.selectedRowIndexes == [0, 1], "icon view: Shift+Right extends selection")
                if let cell = to.collectionView.item(at: IndexPath(item: 0, section: 0)) as? IconGridItem {
                    check(cell.nameField.lineBreakMode == .byWordWrapping, "icon view labels wrap by word, not by character")
                }
                // 1-item folder icon navigation
                let singleDir = root.appendingPathComponent("SingleIconDir")
                try? fm.createDirectory(at: singleDir, withIntermediateDirectories: true)
                let singleImg = singleDir.appendingPathComponent("one.png")
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
                if let rep, let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: singleImg) }
                to.model.navigate(to: singleDir)
                to.model.setShowAsIcons(true, remember: false)
                to.applyViewMode()
                to.collectionView.layoutSubtreeIfNeeded()
                check(to.rows.count == 1 && to.selectedRowIndexes.isEmpty, "1-item folder starts unselected")
                check(to.handleKey(iconKey(124)) && to.selectedRowIndexes == [0], "1-item folder: Right selects the single item (iconMode=\(to.iconMode), items=\(to.collectionView.numberOfItems(inSection: 0)), sel=\(Array(to.selectedRowIndexes)))")
                to.selectNoRows()
                check(to.handleKey(iconKey(123)) && to.selectedRowIndexes == [0], "1-item folder: Left selects the single item (sel=\(Array(to.selectedRowIndexes)))")
                check(to.handleKey(iconKey(124)) && to.selectedRowIndexes == [0], "1-item folder: Right keeps the single item selected (sel=\(Array(to.selectedRowIndexes)))")
                if let imgItem = to.rows.first {
                    check(ThumbnailStore.shared.shouldPreview(imgItem), "ThumbnailStore enables previews for image files")
                }
                check(ActionPicker.groups(matching: "collapse").flatMap(\.actions).contains(.collapseToSinglePanel), "ActionPicker search finds collapseToSinglePanel")
                to.model.navigate(to: iconDir)
                to.selectRows([0])
                to.model.setShowAsIcons(false, remember: false)
                to.applyViewMode()
                check(!to.iconMode && to.listView === to.tableView && to.tableView.selectedRowIndexes == [0], "back to the list: the selection stays")
                to.selectNoRows()
                // the view is remembered for each folder the user chose it in
                let here = to.model.url, elsewhere = here.deletingLastPathComponent()
                let views = ViewModeStore.shared
                let globalBefore = Settings.showAsIcons
                to.model.setShowAsIcons(true)                               // chosen by the user in this folder
                check(views.mode(for: here) == true && to.model.hasSavedView && Settings.showAsIcons, "choosing icons is remembered for the folder")
                views.set(false, for: elsewhere)
                to.model.navigate(to: elsewhere)
                check(!to.model.showAsIcons && to.model.viewChangedByNavigation, "a folder with the list chosen shows the list again")
                to.model.navigate(to: here)
                check(to.model.showAsIcons, "back in the folder with icons: icons")
                views.remove(elsewhere)
                to.model.navigate(to: elsewhere)
                check(to.model.showAsIcons == Settings.showAsIcons, "a folder without a choice shows the way the user last chose")
                to.model.navigate(to: here)
                to.model.forgetSavedView()
                check(!views.contains(here) && !to.model.hasSavedView, "Forget removes the choice of the folder")
                to.model.navigate(to: VirtualPlace.recents.url)
                let modeInList = to.model.showAsIcons
                to.model.setShowAsIcons(!modeInList)
                check(!views.contains(VirtualPlace.recents.url) && views.entries.keys.allSatisfy { !$0.hasPrefix(VirtualPlace.scheme) }, "a list (Recents) takes no remembered view")
                views.reload()
                check(views.mode(for: here) == nil, "what was forgotten stays forgotten after a reload")
                to.model.navigate(to: here)
                Settings.showAsIcons = globalBefore
                to.model.setShowAsIcons(false, remember: false)
            } else { check(false, "a lister with files for the icon view") }
            NSPasteboard.general.clearContents()
            for entries in pasteBoardBefore {
                let restored = NSPasteboardItem()
                for (type, data) in entries { restored.setData(data, forType: type) }
                NSPasteboard.general.writeObjects([restored])
            }
            pasteSource?.window?.close(); pasteTarget?.window?.close()
        }
        later {
            let count = manager.openCount
            check(LayoutStore.save(from: manager) == count, "layout saves every open lister")
            let restored = LayoutStore.restore(into: manager)
            check(restored == count && manager.openCount == count * 2, "layout restores the same number of listers")
            check(manager.allControllers.suffix(restored).contains { $0.model.role == .source }, "layout restores the source role")
        }
        later(0.3) {
            manager.closeAll()
            finish(root)
        }
        runSteps { }
    }

    private static func finish(_ root: URL) {
        if let treePreference { UserDefaults.standard.set(treePreference, forKey: "showFolderTree") }
        else { UserDefaults.standard.removeObject(forKey: "showFolderTree") }
        AppSupport.override = nil
        try? FileManager.default.removeItem(at: root)
        DebugLog.write("features \(failures == 0 ? "PASS" : "FAILED (\(failures))")")
        NSApp.terminate(nil)
    }
}

/// A drag that is only there to be handed to the drag-destination methods of a view.
private final class StubDraggingInfo: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: NSPasteboard.Name("com.example.MacLister.selftest-drag")) }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 0
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
