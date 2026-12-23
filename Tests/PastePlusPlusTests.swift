import AppKit
import Carbon
import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) throws {
    guard condition() else {
        throw TestFailure(description: "Line \(line): \(message)")
    }
}

@MainActor
private func testHistoryDeduplicationAndPersistence() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appending(path: "paste-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "local.pasteplusplus.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

    let historyFile = tempDir.appending(path: "history.json")
    let history = History(file: historyFile, defaults: defaults)

    try history.load()
    // Capacity & deduplication move-to-top without evicting oldest unique clip
    for i in 1...100 {
        let outcome = history.record("item-\(i)", at: Date(timeIntervalSince1970: Double(i)))
        try expect(outcome == .recorded, "Expected recorded outcome")
    }
    try expect(history.clips.count == 100, "Expected 100 clips")
    try expect(history.record("item-1", at: Date(timeIntervalSince1970: 500)) == .recorded, "Duplicate re-copy should succeed")
    try expect(history.clips.count == 100, "Duplicate should not change count")
    try expect(history.clips.first?.text == "item-1", "Duplicate should move to index 0")
    try expect(history.clips.first?.copiedAt == Date(timeIntervalSince1970: 500), "Duplicate should update timestamp")
    try expect(history.clips.last?.text == "item-2", "Oldest unique item should remain item-2")

    // Empty & >1 MB size cap protection
    try expect(history.record("") == .ignoredEmpty, "Empty text should be ignored")
    let maxValid = String(repeating: "a", count: History.maxClipUTF8Bytes)
    try expect(history.record(maxValid) == .recorded, "Exact 1 MB clip should be recorded")
    let tooLarge = String(repeating: "b", count: History.maxClipUTF8Bytes + 1)
    try expect(history.record(tooLarge) == .ignoredTooLarge, "Over 1 MB clip should be rejected")
    try expect(history.clips.first?.text == maxValid, "Rejected clip must not modify history")

    // Flush & reload
    history.flush()
    let reloaded = History(file: historyFile, defaults: defaults)
    try reloaded.load()
    try expect(reloaded.clips.count == 100, "Reloaded count should match")
    try expect(reloaded.clips.first?.text == maxValid, "Reloaded newest clip should match")

    // Legacy duplicate cleanup on load()
    let legacy = [
        Clip(text: "alpha beta", copiedAt: Date(timeIntervalSince1970: 40)),
        Clip(text: "hello world", copiedAt: Date(timeIntervalSince1970: 30)),
        Clip(text: "alpha beta", copiedAt: Date(timeIntervalSince1970: 20)),
        Clip(text: "你好 Swift 世界", copiedAt: Date(timeIntervalSince1970: 10))
    ]
    let legacyFile = tempDir.appending(path: "legacy.json")
    let original = try JSONEncoder().encode(legacy)
    try original.write(to: legacyFile)
    let legacyHistory = History(file: legacyFile, defaults: defaults)
    try legacyHistory.load()
    try expect(legacyHistory.clips.map(\.text) == ["alpha beta", "hello world", "你好 Swift 世界"],
               "Legacy duplicates should be collapsed keeping newest")
    try legacyHistory.load()
    let unchanged = try Data(contentsOf: legacyFile)
    try expect(unchanged == original && legacyHistory.clips.count == 3, "Legacy JSON must stay intact")

    // Multi-token whitespace AND search
    try expect(History.searchTokens(for: "  git   push\tmain ") == ["git", "push", "main"], "Token splitting should trim whitespace")
    try expect(legacyHistory.search("   ").count == 3, "Whitespace-only query should return all entries")
    try expect(legacyHistory.search("beta alpha").map(\.text) == ["alpha beta"], "Multi-token AND search should match any order")
    try expect(legacyHistory.search("swift 世界").map(\.text) == ["你好 Swift 世界"], "Chinese + English case-insensitive search should match")
    try expect(legacyHistory.search("alpha missing").isEmpty, "Missing token should return empty results")

    // Race safety: queued writes must finish before clear()
    legacyHistory.record("transient-entry")
    try legacyHistory.clear()
    try legacyHistory.load()
    try expect(legacyHistory.clips.isEmpty, "Clear must persist without reimporting legacy JSON")

    // Favorites independence & setLimit truncation
    try legacyHistory.setLimit(200)
    legacyHistory.record("keep-fav")
    try legacyHistory.addFavorite(legacyHistory.clips[0])
    try expect(legacyHistory.isFavorite(legacyHistory.clips[0]), "Favorite should be saved")
    for i in 1...120 {
        legacyHistory.record("bulk-\(i)")
    }
    try legacyHistory.setLimit(100)
    try expect(legacyHistory.clips.count == 100, "setLimit should truncate down to 100")
    try expect(legacyHistory.search("keep", in: .favorites).map(\.text) == ["keep-fav"], "Favorites must survive setLimit")
    try legacyHistory.removeFavorite(legacyHistory.search("", in: .favorites)[0])
    try expect(legacyHistory.search("", in: .favorites).isEmpty, "Favorite removal should succeed")
}

@MainActor
private func testShortcutPersistenceAndValidation() throws {
    let suiteName = "local.pasteplusplus.shortcut.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

    let fallback = Shortcut.load(defaults: defaults)
    try expect(fallback.matches(.defaultShortcut), "Default shortcut should load when unset")
    try expect(fallback.displayName == "⌘⇧V", "Default shortcut display name should be ⌘⇧V")
    try expect(!fallback.isSystemPaste, "Default shortcut must not be system paste")

    let customEvent = NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command, .option],
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: "p",
        charactersIgnoringModifiers: "p",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_P)
    )!
    let custom = try unwrap(Shortcut(event: customEvent), "Expected valid custom shortcut")
    try expect(custom.displayName == "⌘⌥P", "Custom shortcut display name mismatch: \(custom.displayName)")
    custom.save(defaults: defaults)
    let loaded = Shortcut.load(defaults: defaults)
    try expect(loaded.matches(custom), "Saved custom shortcut should round-trip")

    let pasteEvent = NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command],
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: "v",
        charactersIgnoringModifiers: "v",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_V)
    )!
    let systemPaste = try unwrap(Shortcut(event: pasteEvent), "Expected Shortcut for ⌘V")
    try expect(systemPaste.isSystemPaste, "⌘V must be detected as system paste")
    systemPaste.save(defaults: defaults)
    try expect(Shortcut.load(defaults: defaults).matches(.defaultShortcut), "Saved ⌘V must fall back to default")
}

@MainActor
private func testClipboardFilteringAndGeneratedTag() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let clipboard = Clipboard(pasteboard: pasteboard)
    try expect(clipboard.readChange() == nil, "Unchanged pasteboard should return nil")

    // Normal string should be read once
    pasteboard.clearContents()
    pasteboard.setString("hello paste++", forType: .string)
    try expect(clipboard.readChange() == "hello paste++", "Should read new plain text")
    try expect(clipboard.readChange() == nil, "Second read without change should return nil")

    // Concealed/sensitive clipboard item must be ignored
    let secret = NSPasteboardItem()
    secret.setString("super-secret-password", forType: .string)
    secret.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    pasteboard.clearContents()
    pasteboard.writeObjects([secret])
    try expect(clipboard.readChange() == nil, "Concealed pasteboard content must be skipped")

    // Self-written item via put() must not be re-recorded
    let change = clipboard.put("pasted-by-app")
    try expect(change != nil, "put() should succeed")
    try expect(clipboard.readChange() == nil, "put() content must not trigger readChange()")
    try expect(pasteboard.string(forType: .string) == "pasted-by-app", "Pasteboard should contain written string")
}

private func unwrap<T>(_ value: T?, _ message: String, line: Int = #line) throws -> T {
    guard let value else {
        throw TestFailure(description: "Line \(line): \(message)")
    }
    return value
}

@MainActor
private func testProtectionAndDeletion() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "history.json")
    let history = History(file: file)
    try history.load()
    let app = ClipSource(id: "demo", name: "Demo")
    history.record("keep", source: app)
    history.record("remove")
    let clip = history.clips[0]
    try history.addFavorite(clip)
    try history.removeRecent(clip)
    history.flush()
    try history.load()
    try expect(history.clips.count == 1 && history.clips[0].source == app, "Deletion or source persistence failed")
    try expect(history.isFavorite(clip), "Deleting history must preserve favorites")
    let broken = Data("broken".utf8)
    let database = dir.appending(path: "history.sqlite3")
    try broken.write(to: database, options: .atomic)
    let next = History(file: file)
    do { try next.load() } catch {}
    try expect(next.readFailed && next.record("overwrite") == .unavailable, "Recording must stop")
    do { try next.clear() } catch is CocoaError {}
    next.flush()
    let raw = try Data(contentsOf: database)
    try expect(raw == broken, "Corrupt history overwritten")
    try next.recover(useBackup: true)
    try expect(!next.readFailed && next.clips.map(\.text) == ["keep"], "Restore must exclude deleted clips")
    let archive = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .first { $0.lastPathComponent.contains(".damaged-") }
    let archived = try Data(contentsOf: unwrap(archive, "Archive missing"))
    try expect(archived == broken, "Archive must match original bytes")
    try FileManager.default.removeItem(at: database)
    do { try next.load() } catch is CocoaError {}
    try expect(next.readFailed, "A missing primary must not overwrite an existing backup")
    try next.recover(useBackup: true)
    try expect(next.clips.first?.text == "keep", "Missing primary recovery failed")
    try next.clear()
    let mirror = database.appendingPathExtension("backup")
    try broken.write(to: mirror, options: .atomic)
    do { try next.load() } catch {}
    try expect(next.readFailed, "A damaged mirror must stop writes")
    try next.rebuildMirror()
    try expect(next.clips.isEmpty && next.isFavorite(clip), "Rebuilt mirror lost favorites")
    try broken.write(to: database, options: .atomic)
    do { try next.load() } catch {}
    try next.recover(useBackup: true)
    try expect(next.clips.isEmpty && next.isFavorite(clip), "Cleared history returned on restore")
}

@MainActor
private func testRecordingPolicy() throws {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = Clipboard(pasteboard: board)
    let policy = RecordingPolicy(defaults: defaults)
    func copy() {
        board.clearContents()
        board.setString("example", forType: .string)
    }
    policy.pause(until: .distantFuture, clipboard: clipboard)
    copy()
    try expect(RecordingPolicy(defaults: defaults).pausedUntil == .distantFuture, "Pause must survive restart")
    policy.pause(until: nil, clipboard: clipboard)
    try expect(policy.read(clipboard, source: "app") == nil, "Do not import previous contents on resume")
    let now = Date()
    policy.pause(until: now, clipboard: clipboard)
    copy()
    try expect(policy.read(clipboard, source: "app", now: now) == nil && policy.pausedUntil == nil, "Automatic resume leaked text")
    policy.setExcluded("app", name: "Demo", clipboard: clipboard)
    copy()
    try expect(RecordingPolicy(defaults: defaults).blocks("app"), "Exclusion must survive restart")
    try expect(policy.read(clipboard, source: "app") == nil && policy.read(clipboard, source: "other") == nil, "Excluded text leaked")
    policy.setExcluded("app", name: nil, clipboard: clipboard)
    copy()
    try expect(policy.read(clipboard, source: "app") == "example", "Re-enabled app blocked")
}

private func testLongPreview() throws {
    let text = String(repeating: "👨‍👩‍👧‍👦中", count: 2000) + "Foo" + String(repeating: "字", count: 5000) + "结果"
    let matches = PreviewMatches(text, tokens: ["结果", "foo"])
    try expect(matches.ranges.count == 2, "Expected two matches")
    for (index, word) in ["Foo", "结果"].enumerated() {
        let (excerpt, range) = matches.excerpt(text, index: index, limit: 4000)
        let hit = try unwrap(range, "Missing local range")
        try expect((excerpt as NSString).substring(with: hit) == word, "Wrong Unicode excerpt position")
        try expect(matches.excerpt(text, index: index, limit: Int.max).0 == text, "Expanded text mismatch")
    }
}

@MainActor
private func testMigrationAndRetention() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
    let file = dir.appending(path: "history.json")
    let favorites = dir.appending(path: "favorites.json")
    let now = Date()
    let old = now.addingTimeInterval(-10 * 86400)
    let source = ClipSource(id: "example", name: "示例")
    let legacy = [Clip(text: "a\0b", copiedAt: now, source: source),
                  Clip(text: "é", copiedAt: now), Clip(text: "e\u{301}", copiedAt: now),
                  Clip(text: "past", copiedAt: old)]
    let saved = [legacy.last!, Clip(text: "only favorite", copiedAt: old, source: source)]
    let original = try JSONEncoder().encode(legacy)
    let bookmarks = try JSONEncoder().encode(saved)
    try original.write(to: file)
    try Data("bad".utf8).write(to: favorites)
    let history = History(file: file, defaults: defaults)
    do { try history.load() } catch is DecodingError {}
    try expect(history.readFailed && !history.hasDatabase, "Broken favorites must block migration")
    do { try history.recover(useBackup: false) } catch is DecodingError {}
    let preserved = try Data(contentsOf: file)
    try expect(preserved == original, "Broken favorites must not replace healthy history")
    try bookmarks.write(to: favorites)
    try Data("bad".utf8).write(to: file)
    try original.write(to: file.appendingPathExtension("backup"))
    do { try history.load() } catch is DecodingError {}
    try expect(history.readFailed && !history.hasDatabase, "Broken history must block migration")
    try history.recover(useBackup: true)
    try expect(history.clips.map { Data($0.text.utf8) } == legacy.map { Data($0.text.utf8) }, "Byte-exact text and ordering")
    try expect(history.clips.first?.source == source && history.clips.first?.copiedAt == now, "Metadata mismatch")
    try expect(history.search("", in: .favorites).map(\.text) == saved.map(\.text), "Favorite ordering")
    try history.prune(days: 7, capacityMB: 1, now: now)
    try expect(history.clips.count == 3 && history.isFavorite(legacy.last!), "Expiration affected favorites")
    let large = String(repeating: "中", count: 250_000)
    history.record(large, at: now)
    history.record(large, at: now)
    try expect(history.recentBytes == 750008, "Bytes counted twice or wrong UTF8 length")
    history.record(large + "!", at: now)
    history.flush()
    let next = History(file: file, defaults: defaults)
    try next.load(now: now)
    try expect(next.recentBytes == 750001 && next.clips.count == 1, "Capacity trim must persist")
    try next.load(now: now.addingTimeInterval(7 * 86400))
    try expect(next.clips.isEmpty && next.search("", in: .favorites).count == 2, "Restart cleanup must preserve favorites")
    let oldHistory = try Data(contentsOf: file)
    let oldFavorites = try Data(contentsOf: favorites)
    try expect(oldHistory == original && oldFavorites == bookmarks, "Migration modified old files")
    let writer = ClipStore(file: file)
    let stale = ClipStore(file: file)
    _ = try writer.load()
    _ = try stale.load()
    try writer.apply(removing: [], inserting: Clip(rowID: 900, text: "new", copiedAt: now))
    var rejected = false
    do { try stale.apply(removing: [], inserting: Clip(rowID: 901, text: "stale", copiedAt: now)) }
    catch { rejected = true }
    let current = try writer.load()
    try expect(rejected && current.recent.map(\.text) == ["new"], "Stale writer changed data")
    let found = History.filter([Clip(text: "订单 2026 Test", copiedAt: now, source: source)],
                               tokens: ["2026", "test", "订单"], source: source.id)
    try expect(found.count == 1, "Numeric prefilter, mixed case and source filtering")
}

@main
struct PastePlusPlusTests {
    static func main() async {
        do {
            try await testHistoryDeduplicationAndPersistence()
            print("PASS: History deduplication, multi-token search, 1MB cap, and async persistence")
            try await MainActor.run { try testShortcutPersistenceAndValidation() }
            print("PASS: Shortcut parsing, validation, and persistence")
            try await MainActor.run { try testClipboardFilteringAndGeneratedTag() }
            print("PASS: Clipboard change tracking, concealed filtering, and self-generated tag")
            try testMigrationAndRetention()
            print("PASS: SQLite migration, recovery, byte accounting, retention and capacity")
            try testProtectionAndDeletion()
            try testRecordingPolicy()
            try testLongPreview()
            print("PASS: Deletion, recovery, privacy controls and long Unicode preview")
            print("All Paste++ tests passed.")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
