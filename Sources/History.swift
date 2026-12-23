import Foundation

struct Clip: Codable, Sendable {
    let text: String
    let copiedAt: Date
    var source: ClipSource? = nil
}

struct ClipSource: Codable, Sendable, Equatable {
    let id: String
    let name: String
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
    private var backup: URL { file.appendingPathExtension("backup") }
    var directory: URL { file.deletingLastPathComponent() }
    private let file: URL
    private let favoritesFile: URL
    private let defaults: UserDefaults
    private let saveDebounceInterval: TimeInterval
    private let persistenceQueue = DispatchQueue(label: "local.pasteplusplus.history.persistence", qos: .utility)
    private var pendingHistorySave: DispatchWorkItem?
    private var historySaveGeneration: UInt64 = 0
    private var favoritesLoaded = false
    private(set) var limit: Int
    private(set) var clips: [Clip] = []
    private var favorites: [Clip] = []
    var onSaveError: (@MainActor (Error) -> Void)?

    init(file: URL, defaults: UserDefaults = .standard, saveDebounceInterval: TimeInterval = 0.5) {
        self.file = file
        self.defaults = defaults
        self.saveDebounceInterval = saveDebounceInterval
        favoritesFile = file.deletingLastPathComponent().appending(path: "favorites.json")
        let savedLimit = defaults.integer(forKey: Self.limitKey)
        limit = Self.allowedLimits.contains(savedLimit) ? savedLimit : Self.allowedLimits.lowerBound
    }

    var remainingCapacity: Int { limit - clips.count }

    func load() throws {
        readFailed = true
        let loaded: [Clip]
        do {
            loaded = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard !FileManager.default.fileExists(atPath: backup.path) else { throw error }
            loaded = []
        }
        readFailed = false
        var seen = Set<Data>()
        var unique: [Clip] = []
        unique.reserveCapacity(min(loaded.count, limit))
        var removedDuplicates = false
        for clip in loaded {
            let key = Data(clip.text.utf8)
            if seen.insert(key).inserted {
                unique.append(clip)
                if unique.count == limit { break }
            } else {
                removedDuplicates = true
            }
        }
        clips = unique
        if removedDuplicates {
            scheduleHistorySave()
        } else if !clips.isEmpty && !FileManager.default.fileExists(atPath: backup.path) {
            let snapshot = clips
            let target = backup
            persistenceQueue.async { _ = try? Self.write(snapshot, to: target) }
        }
    }

    // Never replace unreadable data without an explicit recovery action.
    func recover(useBackup: Bool) throws {
        guard readFailed else { return }
        let recovered = useBackup ? try JSONDecoder().decode([Clip].self, from: Data(contentsOf: backup)) : []
        let archive = file.appendingPathExtension("damaged-\(UUID().uuidString)")
        do {
            let data = try Data(contentsOf: file)
            try data.write(to: archive, options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard useBackup else { throw error }
        }
        if useBackup {
            try Self.write(recovered, to: file)
        } else {
            if FileManager.default.fileExists(atPath: backup.path) {
                try FileManager.default.copyItem(at: backup, to: archive.appendingPathExtension("backup"))
            }
            try Self.writeHistory([], to: file, removing: true)
        }
        try load()
    }

    func removeRecent(_ clip: Clip) throws {
        guard let index = clips.firstIndex(where: {
            $0.copiedAt == clip.copiedAt && Self.sameText($0.text, clip.text)
        }) else { return }
        var updated = clips
        updated.remove(at: index)
        try persistHistorySynchronously(updated)
        clips = updated
    }

    func setLimit(_ newLimit: Int) throws {
        guard Self.allowedLimits.contains(newLimit) else { throw LimitError.outOfRange }
        if clips.count > newLimit {
            let retained = Array(clips.prefix(newLimit))
            try persistHistorySynchronously(retained)
            clips = retained
        }
        limit = newLimit
        defaults.set(newLimit, forKey: Self.limitKey)
    }

    func loadFavorites() throws {
        favorites = try read(from: favoritesFile)
        favoritesLoaded = true
    }

    private func read(from file: URL) throws -> [Clip] {
        do {
            return try JSONDecoder().decode([Clip].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    @discardableResult
    func record(_ text: String, at date: Date = Date(), source: ClipSource? = nil) -> RecordOutcome {
        guard !readFailed else { return .unavailable }
        guard !text.isEmpty else { return .ignoredEmpty }
        guard text.utf8.count <= Self.maxClipUTF8Bytes else { return .ignoredTooLarge }
        clips.removeAll { Self.sameText($0.text, text) }
        clips.insert(Clip(text: text, copiedAt: date, source: source), at: 0)
        if clips.count > limit {
            clips.removeLast(clips.count - limit)
        }
        scheduleHistorySave()
        return .recorded
    }

    func clear() throws {
        try persistHistorySynchronously([])
        clips = []
    }

    func flush() {
        let hadPending = pendingHistorySave != nil
        pendingHistorySave?.cancel()
        pendingHistorySave = nil
        if hadPending && !readFailed {
            let snapshot = clips
            let targetFile = file
            historySaveGeneration += 1
            try? persistenceQueue.sync {
                try Self.writeHistory(snapshot, to: targetFile)
            }
        } else {
            persistenceQueue.sync {}
        }
    }

    func isFavorite(_ clip: Clip) -> Bool {
        favorites.contains { Self.sameText($0.text, clip.text) }
    }

    func addFavorite(_ clip: Clip) throws {
        guard clips.contains(where: {
            $0.copiedAt == clip.copiedAt && Self.sameText($0.text, clip.text)
        }) else { return }
        if !favoritesLoaded { try loadFavorites() }
        guard !isFavorite(clip) else { return }

        let updated = [clip] + favorites
        try Self.write(updated, to: favoritesFile)
        favorites = updated
    }

    func removeFavorite(_ clip: Clip) throws {
        if !favoritesLoaded { try loadFavorites() }
        let updated = favorites.filter { !Self.sameText($0.text, clip.text) }
        guard updated.count != favorites.count else { return }
        try Self.write(updated, to: favoritesFile)
        favorites = updated
    }

    static func searchTokens(for query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func search(_ query: String, in tab: Tab = .recent) -> [Clip] {
        let entries = tab == .recent ? clips : favorites
        let tokens = Self.searchTokens(for: query)
        guard !tokens.isEmpty else { return entries }
        return entries.filter { clip in
            tokens.allSatisfy { clip.text.range(of: $0, options: .caseInsensitive) != nil }
        }
    }

    private func scheduleHistorySave() {
        pendingHistorySave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dispatchHistorySave()
        }
        pendingHistorySave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDebounceInterval, execute: work)
    }

    private func dispatchHistorySave() {
        pendingHistorySave = nil
        guard !readFailed else { return }
        let snapshot = clips
        let targetFile = file
        historySaveGeneration += 1
        let generation = historySaveGeneration
        persistenceQueue.async { [weak self] in
            do {
                try Self.writeHistory(snapshot, to: targetFile)
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.historySaveGeneration == generation else { return }
                    self.onSaveError?(error)
                }
            }
        }
    }

    private func persistHistorySynchronously(_ snapshot: [Clip]) throws {
        guard !readFailed else { throw CocoaError(.fileReadCorruptFile) }
        let needsSave = pendingHistorySave != nil
        pendingHistorySave?.cancel()
        pendingHistorySave = nil
        historySaveGeneration += 1
        let targetFile = file
        do {
            try persistenceQueue.sync {
                try Self.writeHistory(snapshot, to: targetFile, removing: true)
            }
        } catch {
            if needsSave { scheduleHistorySave() }
            throw error
        }
    }

    private static func sameText(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.count == rhs.utf8.count && lhs.utf8.elementsEqual(rhs.utf8)
    }

    nonisolated private static func writeHistory(_ clips: [Clip], to file: URL, removing: Bool = false) throws {
        let backup = file.appendingPathExtension("backup")
        // A successful deletion must never leave the removed text in the mirror.
        if removing {
            if unlink(backup.path) != 0 && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let data = try write(clips, to: file)
        if !clips.isEmpty { try? data.write(to: backup, options: .atomic) }
    }

    @discardableResult
    nonisolated private static func write(_ clips: [Clip], to file: URL) throws -> Data {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONEncoder().encode(clips)
        try data.write(to: file, options: .atomic)
        return data
    }
}
