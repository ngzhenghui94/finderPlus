import Foundation

@MainActor enum BrowserSelfCheck {
    static func searchFeedback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FinderPlus-search-feedback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = BrowserPane(url: root)
        pane.query = "name:nonexistent"
        let cases: [([URL], BrowserPane.EmptyState)] = [
            ([], .searchNeedsAttention),
            ([root.appendingPathComponent("missing")], .searchNeedsAttention),
            ([root], .search)
        ]
        for (roots, expected) in cases {
            pane.search.search(pane.query, roots: roots, includeHidden: false, contentEnabled: false, ocrEnabled: false)
            for _ in 0..<300 where pane.search.isSearching { try await Task.sleep(for: .milliseconds(10)) }
            guard !pane.search.isSearching, pane.emptyState == expected else {
                throw OperationFailure.message("Search feedback must distinguish unavailable scope from a clean empty result; expected \(expected)")
            }
        }
        print("Search feedback: missing scope, unavailable root, clean empty results PASS")
    }
    /// Columns keys: ↑ with nothing selected, → before and after a column loads, ↓, type-select and ← keep their column.
    static func columns() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("FinderPlus-columns-check-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("a/inner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: false)
        for name in ["a/x.txt", "a/y.txt"] { try Data().write(to: root.appendingPathComponent(name)) }
        defer { try? fm.removeItem(at: root) }
        let pane = BrowserPane(url: root)
        // Listings may report the temp folder as /private/var/…, so match on the part below the root.
        func selected(_ relative: String) -> Bool { pane.selection.count == 1 && pane.selection.first!.hasSuffix(root.lastPathComponent + "/" + relative) }
        func wait(_ step: String, _ done: () -> Bool) async throws {
            for _ in 0..<300 { if done() { return }; try await Task.sleep(for: .milliseconds(10)) }
            throw OperationFailure.message("Columns self-check: \(step) (selection \(pane.selection.map { $0.components(separatedBy: root.lastPathComponent).last ?? $0 }), columns \(pane.columnEntries.map(\.count)))")
        }
        pane.load(); try await wait("root listing") { !pane.loading }
        guard pane.shownColumns.first?.map(\.id) == pane.shown.map(\.id) else {
            throw OperationFailure.message("Loaded columns and the root listing must share sort order")
        }
        let loadedVolumes = pane.volumes, loadedSpace = pane.availableSpace
        _ = pane.moveInColumns(126); try await wait("↑ with nothing selected opens the first folder") { selected("a") && pane.columnEntries.count == 2 }
        _ = pane.moveInColumns(124); try await wait("→ selects the first child") { selected("a/inner") }
        _ = pane.moveInColumns(125); try await wait("↓ moves within the column") { selected("a/x.txt") && pane.columnEntries.count == 2 }
        pane.typeSelectInColumns("y"); try await wait("type-select stays in the active column") { selected("a/y.txt") && pane.columnEntries.count == 2 }
        _ = pane.moveInColumns(123); try await wait("← returns to the parent and keeps its column") { selected("a") && pane.columnEntries.count == 2 }
        guard pane.volumes == loadedVolumes, pane.availableSpace == loadedSpace else {
            throw OperationFailure.message("Column selection must retain cached volume and capacity data")
        }
        // A change on disk (a finished operation or download) relists the open columns instead of closing them.
        try Data().write(to: root.appendingPathComponent("a/z.txt"))
        pane.load(refresh: true); try await wait("refresh keeps and relists open columns") { !pane.loading && selected("a") && pane.columnEntries.count == 2 && pane.columnEntries[1].count == 4 }
        guard pane.shownColumns[1].contains(where: { $0.name == "z.txt" }) else {
            throw OperationFailure.message("Refreshing columns must invalidate their sorted cache")
        }
        pane.chooseColumn(pane.columnEntries[1].first { $0.name == "y.txt" }!, at: 1)
        try fm.removeItem(at: root.appendingPathComponent("a/y.txt"))
        pane.load(refresh: true); try await wait("refresh drops a deleted selection") { !pane.loading && pane.selection.isEmpty && pane.columnEntries.count == 2 && pane.columnEntries[1].count == 3 }
        pane.load(); try await wait("reload") { !pane.loading }
        // Renaming a folder above the open one: the pane follows it, and a favorite under it is found again.
        let renamed = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-renamed")
        defer { try? fm.removeItem(at: renamed) }
        _ = pane.navigate(root.appendingPathComponent("a")); try await wait("open subfolder") { !pane.loading }
        try fm.createDirectory(at: root.appendingPathComponent("a/.FinderPlus-\(UUID().uuidString)"), withIntermediateDirectories: false)
        try fm.moveItem(at: root, to: renamed)
        pane.load(refresh: true)
        try await wait("pane follows a renamed parent folder") { !pane.loading && pane.error.isEmpty && pane.url.path.hasSuffix(renamed.lastPathComponent + "/a") && pane.entries.count == 3 }
        guard BrowserPane.relocated(root.appendingPathComponent("b"), from: root.appendingPathComponent("a"), to: pane.url)?.path.hasSuffix(renamed.lastPathComponent + "/b") == true,
              BrowserPane.relocated(fm.temporaryDirectory, from: root.appendingPathComponent("a"), to: pane.url) == nil else {
            throw OperationFailure.message("Columns check failed: favorites follow a renamed folder")
        }
        try fm.moveItem(at: renamed, to: root); pane.load(refresh: true)
        try await wait("pane follows the folder back") { !pane.loading && pane.url.path.hasSuffix(root.lastPathComponent + "/a") }
        try fm.removeItem(at: root.appendingPathComponent("a")); pane.load(refresh: true)
        try await wait("a deleted folder falls back to its parent") { !pane.loading && pane.error.isEmpty && pane.url.lastPathComponent == root.lastPathComponent }
        try fm.createDirectory(at: root.appendingPathComponent("a/inner"), withIntermediateDirectories: true)
        for name in ["a/x.txt", "a/z.txt"] { try Data().write(to: root.appendingPathComponent(name)) }
        _ = pane.navigate(root); try await wait("back to root") { !pane.loading }
        pane.selection = []
        _ = pane.moveInColumns(125); _ = pane.moveInColumns(124) // → immediately, before the folder's column has loaded
        try await wait("→ before the column loads still lands inside it") { selected("a/inner") }
        print("Columns keys: ↑ ↓ ← →, early →, type-select PASS")
    }
    static func run() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let layout = PaneLayout.leaf(a).splitting(a, with: b, vertical: true).splitting(b, with: c, vertical: false, before: true)
        guard layout.ids == [a, c, b], layout.removing(c)?.ids == [a, b], PaneLayout.leaf(a).removing(a) == nil else { throw CocoaError(.validationMissingMandatoryProperty) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let tab = BrowserTab(url: home, mode: .gallery, back: [URL(fileURLWithPath: "/")], forward: [])
        let snapshot = WorkspaceSnapshot(layout: layout, panes: [PaneSnapshot(id: a, tabs: [tab], activeTab: tab.id)], active: a)
        let restored = try JSONDecoder().decode(WorkspaceSnapshot.self, from: JSONEncoder().encode(snapshot))
        guard restored.layout.ids == layout.ids, restored.panes[0].tabs[0].back == tab.back, restored.panes[0].tabs[0].mode == .gallery else { throw CocoaError(.fileReadCorruptFile) }
        guard fuzzyScore("dwn", "Downloads") == 1, fuzzyScore("down", "Downloads") == 3, fuzzyScore("load", "Downloads") == 2, fuzzyScore("xyz", "Downloads") == nil,
              ranked(["d-o-w-n", "xdown", "Downloads", "Desktop"], by: { fuzzyScore("down", $0) }) == ["Downloads", "xdown", "d-o-w-n"] else { throw CocoaError(.validationStringPatternMatching) }
        guard explainFailure(CocoaError(.fileWriteOutOfSpace)).contains("disk is full"), explainFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))).contains("Get Info") else { throw CocoaError(.validationInvalidDate) }
        guard folderGlyph(named: "Photos") == "photo", folderGlyph(named: "Tax Reports 2025") == "dollarsign.circle", folderGlyph(named: "my_videos") == "film",
              folderGlyph(named: "Happy") == nil, folderGlyph(named: "Apps") == nil else { throw CocoaError(.validationInvalidDate) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FinderPlus-browser-check-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(), calendar = Calendar.current
        func file(_ name: String, bytes: Int, daysAgo: Int) throws -> FileEntry {
            let url = root.appendingPathComponent(name)
            try Data(count: bytes).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: calendar.date(byAdding: .day, value: -daysAgo, to: now)!], ofItemAtPath: url.path)
            return try FileEntry(url: url)
        }
        let entries = [try file("a.txt", bytes: 10, daysAgo: 0), try file("b.txt", bytes: 2_000_000, daysAgo: 1), try file("c.txt", bytes: 150_000, daysAgo: 5), try FileEntry(url: root.appendingPathComponent("folder"))]
        let emptyPane = BrowserPane(url: root)
        guard emptyPane.emptyState == .folder else { throw OperationFailure.message("An empty listing needs the empty-folder state") }
        emptyPane.entries = entries
        guard emptyPane.emptyState == nil else { throw OperationFailure.message("A populated folder must show its files") }
        emptyPane.filter = "no matching file"
        guard emptyPane.emptyState == .filtered else { throw OperationFailure.message("An unmatched filter must not claim the folder is empty") }
        emptyPane.filter = ""
        guard emptyPane.emptyState == nil else { throw OperationFailure.message("Clearing a filter must restore the listing") }
        emptyPane.query = "no search results"
        guard emptyPane.emptyState == .search else { throw OperationFailure.message("An unmatched search needs search recovery") }
        emptyPane.search.results = entries
        guard emptyPane.emptyState == nil else { throw OperationFailure.message("Search results must suppress empty feedback") }
        emptyPane.filter = "no matching result"
        guard emptyPane.emptyState == .filtered else { throw OperationFailure.message("A filter hiding search results needs filter recovery") }
        emptyPane.error = "Folder unavailable"
        guard emptyPane.emptyState == .unavailable else { throw OperationFailure.message("A failed load must take precedence over a filter or search") }
        emptyPane.loading = true
        guard emptyPane.emptyState == nil else { throw OperationFailure.message("Loading must not show an empty result") }
        emptyPane.loading = false; emptyPane.search.isSearching = true
        guard emptyPane.emptyState == nil else { throw OperationFailure.message("An active search must not show an empty result") }
        guard FileGrouping.modified.groups(Array(entries.prefix(3)), now: now).map(\.name) == ["Today", "Yesterday", "Previous 7 Days"],
              FileGrouping.size.groups(entries, now: now).map(\.name) == ["1 MB to 100 MB", "100 KB to 1 MB", "Under 100 KB", "Folders"],
              FileGrouping.none.groups(entries).first?.entries.count == 4,
              totalFileSize([root]) == 2_150_010 else { throw CocoaError(.validationNumberTooSmall) }
        let tagged = root.appendingPathComponent("a.txt")
        let tagPlist = try PropertyListSerialization.data(fromPropertyList: ["Work\n4", "Red\n6"], format: .binary, options: 0)
        _ = tagPlist.withUnsafeBytes { setxattr(tagged.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, tagPlist.count, 0, 0) }
        guard try FileEntry(url: tagged).tagColors == ["Work": 4, "Red": 6] else { throw CocoaError(.validationInvalidDate) }
        // The sorted listing is cached; every input that changes it must refresh it.
        let pane = BrowserPane(url: root)
        pane.entries = entries
        let byName = pane.shown.map(\.name)
        pane.sortKey = "Size"; pane.ascending = false
        let bySize = pane.shown.filter { !$0.isDirectory }.map(\.name)
        pane.filter = "b"
        guard byName.contains("a.txt"), bySize == ["b.txt", "c.txt", "a.txt"], pane.shown.map(\.name) == ["b.txt"] else { throw CocoaError(.validationStringTooLong) }
        var auditFailures: [String] = []
        let duplicateName = try file("folder/a.txt", bytes: 10, daysAgo: 0)
        pane.filter = ""
        let ties = [entries[0], duplicateName]
        for key in ["Size", "Kind", "Modified"] {
            pane.sortKey = key
            for ascending in [true, false] {
                pane.ascending = ascending
                if pane.sorted(ties).map(\.id) != pane.sorted(Array(ties.reversed())).map(\.id) {
                    auditFailures.append("\(key) sorting depends on input order for equal names")
                }
            }
        }
        do {
            let preferences = AppPreferences.shared
            let oldFoldersFirst = preferences.foldersFirst, oldGrouping = preferences.groupBy
            defer { preferences.foldersFirst = oldFoldersFirst; preferences.groupBy = oldGrouping }
            preferences.foldersFirst = false; preferences.groupBy = .none
            let ordered = BrowserPane(url: root)
            ordered.entries = Array(entries.reversed())
            ordered.selection = Set(entries.map(\.id))
            guard ordered.selected.map(\.lastPathComponent) == ["a.txt", "b.txt", "c.txt", "folder"] else {
                throw OperationFailure.message("Selected files must follow displayed name order")
            }
            ordered.ascending = false
            guard ordered.selected.map(\.lastPathComponent) == ["folder", "c.txt", "b.txt", "a.txt"] else {
                throw OperationFailure.message("Selected files must follow descending name order")
            }
            ordered.entries = Array(entries.prefix(3)); ordered.sortKey = "Modified"; ordered.ascending = true
            ordered.selection = Set(ordered.entries.map(\.id))
            guard ordered.selected.map(\.lastPathComponent) == ["c.txt", "b.txt", "a.txt"] else {
                throw OperationFailure.message("Selected files must follow modified-date order")
            }
            ordered.entries = entries; ordered.sortKey = "Name"; preferences.groupBy = .size
            ordered.selection = Set(entries.map(\.id))
            for mode in [BrowserMode.list, .icons] {
                ordered.mode = mode
                guard ordered.selected.map(\.lastPathComponent) == ["b.txt", "c.txt", "a.txt", "folder"] else {
                    throw OperationFailure.message("Selected files must follow grouped display order")
                }
            }
            for mode in [BrowserMode.gallery, .columns] {
                ordered.mode = mode
                guard ordered.selected.map(\.lastPathComponent) == ["a.txt", "b.txt", "c.txt", "folder"] else {
                    throw OperationFailure.message("Ungrouped views must retain sorted selection order")
                }
            }
            let offscreen = root.appendingPathComponent("not-in-list").path
            ordered.columnEntries = [entries, [duplicateName]]
            ordered.selection = [entries[1].id, duplicateName.id, offscreen]
            guard ordered.selected.map(\.path) == [entries[1].id] + [duplicateName.id, offscreen].sorted() else {
                throw OperationFailure.message("Deeper-column and offscreen selections need a deterministic path fallback")
            }
            preferences.groupBy = .none
            guard ordered.shownColumns[0].map(\.name) == ["a.txt", "b.txt", "c.txt", "folder"] else { throw OperationFailure.message("Column cache initial sort") }
            ordered.ascending = false
            guard ordered.shownColumns[0].map(\.name) == ["folder", "c.txt", "b.txt", "a.txt"] else { throw OperationFailure.message("Column cache ignores descending sort") }
            ordered.sortKey = "Size"
            guard ordered.shownColumns[0].filter({ !$0.isDirectory }).map(\.name) == ["b.txt", "c.txt", "a.txt"] else { throw OperationFailure.message("Column cache ignores sort key") }
            ordered.filter = "a.txt"
            guard ordered.shownColumns.map({ $0.map(\.name) }) == [["a.txt"], ["a.txt"]] else { throw OperationFailure.message("Column cache ignores filter") }
            ordered.filter = ""; ordered.sortKey = "Name"; ordered.ascending = true
            preferences.foldersFirst = true
            guard ordered.shownColumns[0].first?.name == "folder", ordered.shown.first?.name == "folder" else { throw OperationFailure.message("Caches ignore folders-first preference") }
            preferences.foldersFirst = false
            guard ordered.shownColumns[0].first?.name == "a.txt", ordered.shown.first?.name == "a.txt" else { throw OperationFailure.message("Caches retain stale folders-first ordering") }
            ordered.columnEntries[0] = [entries[2]]
            ordered.columnEntries.append([entries[1]])
            guard ordered.shownColumns.map({ $0.map(\.name) }) == [["c.txt"], ["a.txt"], ["b.txt"]] else { throw OperationFailure.message("Column cache ignores refreshed or newly loaded entries") }
            ordered.columnEntries.removeLast()
            guard ordered.shownColumns.count == 2 else { throw OperationFailure.message("Column cache retains closed columns") }
            let cachedColumns = ordered.shownColumns, cachedVolumes = ordered.volumes, cachedSpace = ordered.availableSpace
            ordered.selection = [entries[2].id]
            guard ordered.shownColumns == cachedColumns, ordered.volumes == cachedVolumes, ordered.availableSpace == cachedSpace else {
                throw OperationFailure.message("Selection changes must not change cached folder data")
            }
        }
        let undoName = ".FinderPlus-00000000-0000-0000-0000-000000000002"
        try FileManager.default.createDirectory(at: root.appendingPathComponent(undoName), withIntermediateDirectories: false)
        _ = try file(".FinderPlus-user-file", bytes: 0, daysAgo: 0)
        let hiddenNames = try BrowserPane.listing(root, hidden: true).map(\.name)
        guard !hiddenNames.contains(undoName), hiddenNames.contains(".FinderPlus-user-file") else {
            throw OperationFailure.message("Hidden listings must exclude strict undo names, not user lookalikes")
        }
        let missing = root.appendingPathComponent("temporarily-unavailable")
        for backward in [true, false] {
            let tab = BrowserTab(url: root, back: backward ? [missing] : [], forward: backward ? [] : [missing])
            let historyPane = BrowserPane(snapshot: PaneSnapshot(id: UUID(), tabs: [tab], activeTab: tab.id))
            historyPane.history(backward)
            if historyPane.url != root || historyPane.tabs[0].back != tab.back || historyPane.tabs[0].forward != tab.forward {
                auditFailures.append("Failed \(backward ? "Back" : "Forward") changes navigation history")
            }
            try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
            historyPane.history(backward)
            if historyPane.url.standardizedFileURL != missing.standardizedFileURL {
                auditFailures.append("Restored folder cannot be reached by retrying history")
            }
            historyPane.history(!backward)
            if historyPane.url.standardizedFileURL != root.standardizedFileURL {
                auditFailures.append("Successful history navigation loses the return path")
            }
            try FileManager.default.removeItem(at: missing)
        }
        pane.selection = [entries[0].id]
        pane.filter = "no matching file"
        if !pane.selected.isEmpty { auditFailures.append("Filtering leaves hidden files selected for file operations") }
        pane.filter = ""
        pane.selection = [entries[0].id]
        pane.query = "no matching file"
        if !pane.selected.isEmpty { auditFailures.append("Searching leaves the old folder selection active") }
        pane.query = ""
        pane.sortKey = "Name"; pane.ascending = true
        let visible = pane.displayed
        pane.selection = [visible[0].id]
        guard pane.selectionToReveal == visible[0].id else { throw OperationFailure.message("A single selection must be revealed") }
        pane.moveSelection(by: 1, extending: true)
        pane.moveSelection(by: 1, extending: true)
        guard pane.selection == Set(visible.prefix(3).map(\.id)), pane.selectionToReveal == visible[2].id else {
            throw OperationFailure.message("Repeated Shift–Down stops extending the selection")
        }
        pane.moveSelection(by: -1, extending: true)
        guard pane.selection == Set(visible.prefix(2).map(\.id)), pane.selectionToReveal == visible[1].id else {
            throw OperationFailure.message("Reversing Shift–Down does not shrink the range")
        }
        pane.selection = [visible[1].id]
        pane.moveSelection(by: -1, extending: true)
        guard pane.selectionToReveal == visible[0].id else { throw OperationFailure.message("An upward range must reveal its moving end") }
        pane.moveSelection(by: 1, extending: true)
        pane.moveSelection(by: 1, extending: true)
        guard pane.selection == Set(visible[1...2].map(\.id)) else {
            throw OperationFailure.message("Keyboard range selection loses its anchor across direction changes")
        }
        pane.selection = Set(visible.prefix(2).map(\.id))
        guard pane.selectionToReveal == nil else { throw OperationFailure.message("Mouse multi-selection must not jump to an arbitrary file") }
        pane.selection = []
        guard pane.selectionToReveal == nil else { throw OperationFailure.message("Clearing selection must clear the reveal target") }
        let defaults = UserDefaults.standard
        let oldRecent = defaults.object(forKey: "recentFolders")
        let wasRestoring = AppDelegate.shared.restoringWindows
        AppDelegate.shared.restoringWindows = true
        defer {
            defaults.set(oldRecent, forKey: "recentFolders")
            AppDelegate.shared.restoringWindows = wasRestoring
        }
        let sourceTab = BrowserTab(url: root)
        let movingTab = BrowserTab(url: root.appendingPathComponent("folder"), mode: .gallery, back: [root], forward: [])
        let paneID = UUID()
        let workspace = Workspace(snapshot: WorkspaceSnapshot(layout: .leaf(paneID), panes: [PaneSnapshot(id: paneID, tabs: [sourceTab, movingTab], activeTab: movingTab.id)], active: paneID))
        workspace.split(vertical: true, moveTab: true)
        guard workspace.panes.count == 2, workspace.panes[0].tabs.map(\.id) == [sourceTab.id],
              workspace.active.tabs.first?.id == movingTab.id, workspace.active.mode == .gallery,
              workspace.active.tabs.first?.back == [root] else {
            throw OperationFailure.message("Moving a tab must preserve its view and navigation history")
        }
        let savedPane = PaneSnapshot(id: paneID, tabs: [sourceTab, movingTab], activeTab: sourceTab.id)
        let duplicateTabPane = PaneSnapshot(id: paneID, tabs: [sourceTab, sourceTab], activeTab: sourceTab.id)
        let brokenSnapshots = [
            WorkspaceSnapshot(layout: .leaf(paneID), panes: [], active: paneID),
            WorkspaceSnapshot(layout: .leaf(UUID()), panes: [savedPane], active: UUID()),
            WorkspaceSnapshot(layout: .leaf(paneID), panes: [savedPane, duplicateTabPane], active: paneID)
        ]
        for broken in brokenSnapshots {
            let restored = Workspace(snapshot: try JSONDecoder().decode(WorkspaceSnapshot.self, from: JSONEncoder().encode(broken)))
            let ids = restored.panes.map(\.id)
            guard !ids.isEmpty, Set(ids).count == ids.count, Set(restored.layout.ids) == Set(ids),
                  restored.layout.ids.count == ids.count, ids.contains(restored.activeID),
                  restored.panes.allSatisfy({ Set($0.tabs.map(\.id)).count == $0.tabs.count }) else {
                auditFailures.append("Malformed saved sessions leave invalid pane/tab identities or an unusable layout")
                continue
            }
            if !broken.panes.isEmpty {
                guard restored.panes.flatMap(\.tabs).map(\.url) == broken.panes.flatMap(\.tabs).map(\.url) else {
                    throw OperationFailure.message("Session recovery loses saved tabs")
                }
            }
            restored.nextPane(1)
            restored.preset(1)
            guard restored.panes.count == 1 else { throw OperationFailure.message("Recovered session cannot return to one pane") }
        }
        guard auditFailures.isEmpty else { throw OperationFailure.message(auditFailures.joined(separator: "; ")) }
        var job = TransferJob(id: UUID(), title: "Copy")
        job.copiedBytes = 500_000_000; job.totalBytes = 1_000_000_000; job.bytesPerSecond = 100_000_000
        guard job.transferStats.contains("500 MB of 1 GB"), job.transferStats.contains("/s"), job.transferStats.contains("left") else { throw CocoaError(.validationNumberTooLarge) }
        print("Browser invariants: recursive splits, closing panes, session round-trip, grouping, fuzzy match, transfer stats PASS")
    }
}
