import Foundation

/// One step of a meeting the hub must receive, in order.
struct MeetingOutboxItem: Codable, Equatable {
    enum Kind: String, Codable {
        case segment
        case pause
        case resume
        case stop
    }

    let ordinal: Int
    let sessionID: String
    let kind: Kind
    let seq: Int?
    let wav: Data?
}

enum MeetingOutboxError: LocalizedError, Equatable {
    case full(Int)

    var errorDescription: String? {
        switch self {
        case let .full(limit):
            "The offline meeting buffer is full (\(limit) items); new audio is not kept."
        }
    }
}

/// A bounded, durable, ordered outbox of meeting segments and control steps.
///
/// Items survive app restarts and are sent strictly in order: a pause or stop goes to the hub only
/// after every segment captured before it, so the hub never refuses audio that was captured while
/// recording. An item leaves the queue only after the hub acknowledged it. A sent segment is then
/// kept on this Mac until the hub confirms the meeting's transcript was saved, because the hub
/// holds accepted audio in memory until then (`retain` / `release`). Kept audio is bounded by
/// `keptByteLimit`: past it, the oldest kept meeting goes first, never the one being sent.
///
/// An item file that cannot be read is set aside in `unreadable/`, so it never blocks later items.
final class MeetingOutbox {
    static let defaultLimit = 4_320  // 12 hours of 10-second segments
    static let defaultKeptByteLimit = 5_000_000_000  // about 30 hours of meetings

    private let directory: URL
    private let keptDirectory: URL
    private let unreadableDirectory: URL
    private let fileManager: FileManager
    let limit: Int
    let keptByteLimit: Int
    /// Size of all kept audio.
    private(set) var keptBytes = 0
    /// Meetings whose kept audio was removed to stay within `keptByteLimit`, since launch.
    private(set) var droppedMeetings = 0
    private var nextOrdinal: Int
    /// Items the hub answered whose file could not leave the queue: not sent again until relaunch.
    private var passed: Set<Int> = []
    /// Unreadable files that could not even be moved; they are passed over where they are.
    private var unmovable = 0

    init(
        directory: URL,
        limit: Int = MeetingOutbox.defaultLimit,
        keptByteLimit: Int = MeetingOutbox.defaultKeptByteLimit,
        fileManager: FileManager = .default
    ) throws {
        self.directory = directory
        keptDirectory = directory.appendingPathComponent("kept", isDirectory: true)
        unreadableDirectory = directory.appendingPathComponent("unreadable", isDirectory: true)
        self.fileManager = fileManager
        self.limit = limit
        self.keptByteLimit = keptByteLimit
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let ordinals = try Self.ordinals(in: directory, fileManager: fileManager)
        nextOrdinal = (ordinals.last ?? 0) + 1
        keptBytes = keptMeetings().reduce(0) { $0 + size(ofMeeting: $1) }
    }

    var count: Int { (try? pendingOrdinals().count) ?? 0 }

    /// Item files set aside because they could not be read.
    var unreadableItems: Int {
        unmovable + ((try? fileManager.contentsOfDirectory(atPath: unreadableDirectory.path)) ?? []).count
    }

    @discardableResult
    func enqueue(sessionID: String, kind: MeetingOutboxItem.Kind, seq: Int? = nil, wav: Data? = nil) throws
        -> MeetingOutboxItem {
        // Controls are always kept so a buffered meeting can still be stopped.
        if kind == .segment, count >= limit { throw MeetingOutboxError.full(limit) }
        let item = MeetingOutboxItem(ordinal: nextOrdinal, sessionID: sessionID, kind: kind, seq: seq, wav: wav)
        let data = try JSONEncoder().encode(item)
        let final = url(for: item.ordinal)
        let temporary = directory.appendingPathComponent(".\(item.ordinal).tmp")
        try data.write(to: temporary, options: .atomic)
        try fileManager.moveItem(at: temporary, to: final)
        nextOrdinal += 1
        return item
    }

    /// The oldest readable item not yet acknowledged.
    func head() throws -> MeetingOutboxItem? {
        for ordinal in try pendingOrdinals() {
            if let item = read(url(for: ordinal)) { return item }
            setAsideUnreadable(ordinal)
        }
        return nil
    }

    /// Leaves an answered item behind when its file could not be moved, so the queue goes on.
    func pass(_ item: MeetingOutboxItem) { passed.insert(item.ordinal) }

    /// Moves a sent segment out of the queue into the meeting's kept audio.
    func retain(_ item: MeetingOutboxItem) throws {
        let source = url(for: item.ordinal)
        guard fileManager.fileExists(atPath: source.path) else { return }
        let meeting = keptDirectory.appendingPathComponent(item.sessionID, isDirectory: true)
        try fileManager.createDirectory(at: meeting, withIntermediateDirectories: true)
        let target = meeting.appendingPathComponent(source.lastPathComponent)
        if fileManager.fileExists(atPath: target.path) {
            let replaced = size(of: target)
            try fileManager.removeItem(at: target)
            keptBytes -= replaced
        }
        try fileManager.moveItem(at: source, to: target)
        keptBytes += size(of: target)
        dropOldestMeetings(keeping: item.sessionID)
    }

    /// Removes whole kept meetings, oldest first, until the kept audio fits. `current` always stays.
    private func dropOldestMeetings(keeping current: String) {
        guard keptBytes > keptByteLimit else { return }
        let oldestFirst = keptMeetings().filter { $0 != current }
            .map { (id: $0, created: created($0)) }
            .sorted { $0.created < $1.created }
        for meeting in oldestFirst where keptBytes > keptByteLimit {
            do {
                try release(sessionID: meeting.id)
                droppedMeetings += 1
            } catch {
                continue  // it stays counted in `keptBytes`; the next oldest may still go
            }
        }
    }

    /// Deletes a meeting's kept audio once the hub saved its complete transcript.
    func release(sessionID: String) throws {
        let meeting = keptDirectory.appendingPathComponent(sessionID, isDirectory: true)
        guard fileManager.fileExists(atPath: meeting.path) else { return }
        let released = size(ofMeeting: sessionID)
        try fileManager.removeItem(at: meeting)
        keptBytes -= released
    }

    /// Records that the hub saved this meeting's transcript with audio missing.
    func markIncomplete(sessionID: String) throws {
        let meeting = keptDirectory.appendingPathComponent(sessionID, isDirectory: true)
        guard fileManager.fileExists(atPath: meeting.path) else { return }
        try Data().write(to: meeting.appendingPathComponent(Self.incompleteMarker))
    }

    /// Kept meetings whose saved transcript misses audio.
    func incompleteMeetings() -> [String] {
        keptMeetings().filter {
            fileManager.fileExists(
                atPath: keptDirectory.appendingPathComponent($0).appendingPathComponent(Self.incompleteMarker).path
            )
        }
    }

    private static let incompleteMarker = "incomplete"

    /// The highest segment number this Mac still has for a meeting, queued or kept.
    func lastSeq(sessionID: String) -> Int? {
        let kept = keptDirectory.appendingPathComponent(sessionID, isDirectory: true)
        let names = (try? fileManager.contentsOfDirectory(atPath: kept.path)) ?? []
        let lastKept = names.filter { $0.hasSuffix(".json") }.max()
            .flatMap { read(kept.appendingPathComponent($0))?.seq }
        let queued = ((try? items()) ?? []).filter { $0.sessionID == sessionID }.compactMap(\.seq).max()
        return [lastKept, queued].compactMap { $0 }.max()
    }

    /// Meetings whose audio is kept on this Mac because the hub has not confirmed a saved transcript.
    func keptMeetings() -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: keptDirectory.path)) ?? []).sorted()
    }

    /// The meeting this Mac has open on the hub, recorded at start and cleared once its stop is
    /// queued, so a crash or quit mid-meeting still closes it on the next launch.
    var openMeeting: String? {
        guard let data = try? Data(contentsOf: openMeetingURL) else { return nil }
        let id = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return id?.isEmpty == false ? id : nil
    }

    func setOpenMeeting(_ sessionID: String?) throws {
        if let sessionID {
            try Data(sessionID.utf8).write(to: openMeetingURL, options: .atomic)
        } else if fileManager.fileExists(atPath: openMeetingURL.path) {
            try fileManager.removeItem(at: openMeetingURL)
        }
    }

    private var openMeetingURL: URL { directory.appendingPathComponent("open-meeting") }

    /// Every readable pending item, oldest first.
    func items() throws -> [MeetingOutboxItem] {
        try pendingOrdinals().compactMap { ordinal in
            if let item = read(url(for: ordinal)) { return item }
            setAsideUnreadable(ordinal)
            return nil
        }
    }

    /// Deletes `item` after the hub acknowledged it.
    func acknowledge(_ item: MeetingOutboxItem) throws {
        let fileURL = url(for: item.ordinal)
        if fileManager.fileExists(atPath: fileURL.path) { try fileManager.removeItem(at: fileURL) }
    }

    private func pendingOrdinals() throws -> [Int] {
        try Self.ordinals(in: directory, fileManager: fileManager).filter { !passed.contains($0) }
    }

    private func read(_ fileURL: URL) -> MeetingOutboxItem? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(MeetingOutboxItem.self, from: data)
    }

    private func setAsideUnreadable(_ ordinal: Int) {
        let source = url(for: ordinal)
        do {
            try fileManager.createDirectory(at: unreadableDirectory, withIntermediateDirectories: true)
            // Ordinals restart with an empty queue, so the name alone may already be taken.
            let name = "\(UUID().uuidString)-\(source.lastPathComponent)"
            try fileManager.moveItem(at: source, to: unreadableDirectory.appendingPathComponent(name))
        } catch {
            passed.insert(ordinal)
            unmovable += 1
        }
    }

    private func size(of file: URL) -> Int {
        ((try? fileManager.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    private func size(ofMeeting sessionID: String) -> Int {
        let meeting = keptDirectory.appendingPathComponent(sessionID, isDirectory: true)
        let names = (try? fileManager.contentsOfDirectory(atPath: meeting.path)) ?? []
        return names.reduce(0) { $0 + size(of: meeting.appendingPathComponent($1)) }
    }

    private func created(_ sessionID: String) -> Date {
        let meeting = keptDirectory.appendingPathComponent(sessionID, isDirectory: true)
        return (try? fileManager.attributesOfItem(atPath: meeting.path))?[.creationDate] as? Date ?? .distantPast
    }

    private func url(for ordinal: Int) -> URL {
        directory.appendingPathComponent(String(format: "%012d.json", ordinal))
    }

    private static func ordinals(in directory: URL, fileManager: FileManager) throws -> [Int] {
        try fileManager.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") }
            .compactMap { Int($0.dropLast(5)) }
            .sorted()
    }
}
