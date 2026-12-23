import Foundation

struct Clip: Codable, Sendable {
    enum CodingKeys: String, CodingKey { case text, copiedAt, source }
    var rowID: Int64 = 0
    let text: String
    let copiedAt: Date
    var source: ClipSource? = nil
}

struct ClipSource: Codable, Sendable, Equatable {
    let id: String
    let name: String
}

// Keep the String storage shared with Clip while preserving byte-exact identity.
// Swift.String equality alone merges canonically equivalent Unicode spellings.
struct ClipKey: Hashable {
    let text: String
    init(_ text: String) { self.text = text }

    static func == (lhs: ClipKey, rhs: ClipKey) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    func hash(into hasher: inout Hasher) {
        var value = text
        value.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

@MainActor
final class History {
    enum Tab {
        case recent
        case favorites
    }

    enum LimitError: Error {
        case outOfRange
    }

    enum RecordOutcome: Equatable {
        case recorded
        case unavailable
        case ignoredEmpty
        case ignoredTooLarge
    }

    static let allowedLimits = 100...9_999
    static let maxClipUTF8Bytes = 1_048_576
    private static let limitKey = "historyLimit"
    private(set) var readFailed = false
    let directory: URL
    private let store: ClipStore
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "local.pasteplusplus.storage", qos: .utility)
    private var nextID: Int64 = 0
    private var generation = 0
    private var recentIDs = [ClipKey: Int64]()
    private var favoriteIDs = [ClipKey: Int64]()
    private(set) var limit: Int
    private(set) var clips: [Clip] = []
    private var favorites: [Clip] = []
    private(set) var recentBytes = 0
    private(set) var favoriteBytes = 0
    private(set) var days: Int
    private(set) var capacityMB: Int
    var onSaveError: (@MainActor (Error) -> Void)?

    init(file: URL, defaults: UserDefaults = .standard) {
        directory = file.deletingLastPathComponent()
        store = ClipStore(file: file)
        self.defaults = defaults
        let saved = defaults.integer(forKey: Self.limitKey)
        limit = Self.allowedLimits.contains(saved) ? saved : Self.allowedLimits.lowerBound
        days = defaults.integer(forKey: "retentionDays")
        capacityMB = defaults.integer(forKey: "capacityMB")
        readFailed = true
    }

    var remainingCapacity: Int { max(0, limit - clips.count) }

    func load(now: Date = Date()) throws {
        readFailed = true
        generation += 1
        let snapshot = try queue.sync { try store.load() }
        clips = snapshot.recent
        favorites = snapshot.favorites
        nextID = max(0, clips.first?.rowID ?? 0, favorites.first?.rowID ?? 0)
        recentIDs.removeAll()
        favoriteIDs.removeAll()
        recentBytes = 0
        favoriteBytes = 0
        for clip in clips {
            recentIDs[ClipKey(clip.text)] = clip.rowID
            recentBytes += clip.text.utf8.count
        }
        for clip in favorites {
            favoriteIDs[ClipKey(clip.text)] = clip.rowID
            favoriteBytes += clip.text.utf8.count
        }
        // A restored profile may not include its old UserDefaults.
        limit = max(limit, min(clips.count, Self.allowedLimits.upperBound))
        readFailed = false
        do { try prune(days: days, capacityMB: capacityMB, now: now) }
        catch { readFailed = true; throw error }
    }

    var hasDatabase: Bool { store.hasDatabase }

    func rebuildMirror() throws {
        guard readFailed else { return }
        try queue.sync { try store.rebuildMirror() }
        try load()
    }

    func recover(useBackup: Bool) throws {
        guard readFailed else { return }
        try queue.sync { try store.recover(useBackup: useBackup) }
        try load()
    }

    private func enqueue(removing ids: [Int64], inserting clip: Clip, favorite: Bool = false) {
        let version = generation
        queue.async { [store, weak self] in
            do { try store.apply(removing: ids, inserting: clip, favorite: favorite) }
            catch {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == version, !self.readFailed else { return }
                    self.readFailed = true
                    self.onSaveError?(error)
                }
            }
        }
    }

    private func delete(_ ids: [Int64]) throws {
        guard !readFailed else { throw CocoaError(.fileReadCorruptFile) }
        guard !ids.isEmpty else { return }
        do { try queue.sync { try store.apply(removing: ids) } }
        catch {
            readFailed = true
            onSaveError?(error)
            throw error
        }
    }

    private func remove(_ entries: [Clip]) throws {
        guard !entries.isEmpty else { return }
        let ids = entries.map(\.rowID)
        try delete(ids)
        let removed = Set(ids)
        clips.removeAll { removed.contains($0.rowID) }
        for clip in entries {
            recentIDs.removeValue(forKey: ClipKey(clip.text))
            recentBytes -= clip.text.utf8.count
        }
    }

    func removeRecent(_ clip: Clip) throws {
        if recentIDs[ClipKey(clip.text)] == clip.rowID { try remove([clip]) }
    }

    func setLimit(_ newLimit: Int) throws {
        guard Self.allowedLimits.contains(newLimit) else { throw LimitError.outOfRange }
        try remove(Array(clips.dropFirst(newLimit)))
        limit = newLimit
        defaults.set(limit, forKey: Self.limitKey)
    }

    func removals(days: Int, capacityMB: Int, now: Date) -> [Clip] {
        guard days > 0 || capacityMB > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        var bytes = 0
        return clips.filter {
            if days > 0 && $0.copiedAt <= cutoff { return true }
            bytes += $0.text.utf8.count
            return capacityMB > 0 && bytes > capacityMB * Self.maxClipUTF8Bytes
        }
    }

    func prune(days: Int, capacityMB: Int, now: Date = Date()) throws {
        guard (0...3650).contains(days), (0...102400).contains(capacityMB), !readFailed else {
            throw LimitError.outOfRange
        }
        try remove(removals(days: days, capacityMB: capacityMB, now: now))
        if days != self.days || capacityMB != self.capacityMB {
            self.days = days
            self.capacityMB = capacityMB
            defaults.set(days, forKey: "retentionDays")
            defaults.set(capacityMB, forKey: "capacityMB")
        }
    }

    @discardableResult
    func record(_ text: String, at date: Date = Date(), source: ClipSource? = nil) -> RecordOutcome {
        guard !readFailed else { return .unavailable }
        guard !text.isEmpty else { return .ignoredEmpty }
        guard text.utf8.count <= Self.maxClipUTF8Bytes else { return .ignoredTooLarge }
        nextID += 1
        let clip = Clip(rowID: nextID, text: text, copiedAt: date, source: source)
        var removed = [Int64]()
        if let old = recentIDs.updateValue(nextID, forKey: ClipKey(text)) {
            clips.removeAll { $0.rowID == old }
            removed.append(old)
        } else { recentBytes += text.utf8.count }
        clips.insert(clip, at: 0)
        while clips.count > limit || (capacityMB > 0 && recentBytes > capacityMB * Self.maxClipUTF8Bytes) {
            let last = clips.removeLast()
            recentBytes -= last.text.utf8.count
            recentIDs.removeValue(forKey: ClipKey(last.text))
            removed.append(last.rowID)
        }
        enqueue(removing: removed, inserting: clip)
        return .recorded
    }

    func clear() throws {
        guard !readFailed else { throw CocoaError(.fileReadCorruptFile) }
        try remove(clips)
    }

    func flush() { queue.sync {} }

    func isFavorite(_ clip: Clip) -> Bool { favoriteIDs[ClipKey(clip.text)] != nil }

    func addFavorite(_ clip: Clip) throws {
        guard !readFailed else { throw CocoaError(.fileReadCorruptFile) }
        let key = ClipKey(clip.text)
        guard recentIDs[key] == clip.rowID, favoriteIDs[key] == nil else { return }
        nextID += 1
        var saved = clip
        saved.rowID = nextID
        favoriteIDs[key] = nextID
        favoriteBytes += key.text.utf8.count
        favorites.insert(saved, at: 0)
        enqueue(removing: [], inserting: saved, favorite: true)
    }

    func removeFavorite(_ clip: Clip) throws {
        let key = ClipKey(clip.text)
        guard let id = favoriteIDs[key] else { return }
        try delete([id])
        favoriteIDs.removeValue(forKey: key)
        favoriteBytes -= key.text.utf8.count
        favorites.removeAll { $0.rowID == id }
    }

    nonisolated static func searchTokens(for query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    nonisolated static func filter(_ entries: [Clip], tokens: [String], source: String? = nil) -> [Clip] {
        guard !tokens.isEmpty || source != nil else { return entries }
        // Numeric identifiers can reject most entries with a UTF-8 scan before
        // doing Unicode-aware matching. Confirm hits with the preview's matcher.
        let digits = tokens.filter { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
            .max { $0.utf8.count < $1.utf8.count }.map { Data($0.utf8) }
        var results = [Clip]()
        for clip in entries {
            if Task.isCancelled { return [] }
            if let source, clip.source?.id != source { continue }
            if let digits, Data(clip.text.utf8).range(of: digits) == nil { continue }
            let text = clip.text as NSString
            if tokens.allSatisfy({ text.range(of: $0, options: .caseInsensitive).location != NSNotFound }) {
                results.append(clip)
            }
        }
        return results
    }

    func search(_ query: String, in tab: Tab = .recent) -> [Clip] {
        Self.filter(tab == .recent ? clips : favorites, tokens: Self.searchTokens(for: query))
    }
}
