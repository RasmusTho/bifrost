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
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case let .full(limit):
            "The offline meeting buffer is full (\(limit) items); new audio is not kept."
        case let .corrupt(name):
            "A buffered meeting item could not be read: \(name)."
        }
    }
}

/// A bounded, durable, ordered outbox of meeting segments and control steps.
///
/// Items survive app restarts and are sent strictly in order: a pause or stop goes to the hub only
/// after every segment captured before it, so the hub never refuses audio that was captured while
/// recording. An item leaves the queue only after the hub acknowledged it. A sent segment is then
/// kept on this Mac until the hub confirms the meeting's transcript was saved, because the hub
/// holds accepted audio in memory until then (`retain` / `release`).
final class MeetingOutbox {
    static let defaultLimit = 4_320  // 12 hours of 10-second segments

    private let directory: URL
    private let keptDirectory: URL
    private let fileManager: FileManager
    let limit: Int
    private var nextOrdinal: Int

    init(directory: URL, limit: Int = MeetingOutbox.defaultLimit, fileManager: FileManager = .default) throws {
        self.directory = directory
        keptDirectory = directory.appendingPathComponent("kept", isDirectory: true)
        self.fileManager = fileManager
        self.limit = limit
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let ordinals = try Self.ordinals(in: directory, fileManager: fileManager)
        nextOrdinal = (ordinals.last ?? 0) + 1
    }

    var count: Int { (try? Self.ordinals(in: directory, fileManager: fileManager).count) ?? 0 }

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

    /// The oldest item not yet acknowledged.
    func head() throws -> MeetingOutboxItem? {
        guard let first = try Self.ordinals(in: directory, fileManager: fileManager).first else { return nil }
        let fileURL = url(for: first)
        do {
            return try JSONDecoder().decode(MeetingOutboxItem.self, from: Data(contentsOf: fileURL))
        } catch {
            throw MeetingOutboxError.corrupt(fileURL.lastPathComponent)
        }
    }

    /// Moves a sent segment out of the queue into the meeting's kept audio.
    func retain(_ item: MeetingOutboxItem) throws {
        let source = url(for: item.ordinal)
        guard fileManager.fileExists(atPath: source.path) else { return }
        let meeting = keptDirectory.appendingPathComponent(item.sessionID, isDirectory: true)
        try fileManager.createDirectory(at: meeting, withIntermediateDirectories: true)
        let target = meeting.appendingPathComponent(source.lastPathComponent)
        if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
        try fileManager.moveItem(at: source, to: target)
    }

    /// Deletes a meeting's kept audio once the hub saved its transcript.
    func release(sessionID: String) throws {
        let meeting = keptDirectory.appendingPathComponent(sessionID, isDirectory: true)
        if fileManager.fileExists(atPath: meeting.path) { try fileManager.removeItem(at: meeting) }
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

    /// Every pending item, oldest first.
    func items() throws -> [MeetingOutboxItem] {
        try Self.ordinals(in: directory, fileManager: fileManager).map { ordinal in
            let fileURL = url(for: ordinal)
            do {
                return try JSONDecoder().decode(MeetingOutboxItem.self, from: Data(contentsOf: fileURL))
            } catch {
                throw MeetingOutboxError.corrupt(fileURL.lastPathComponent)
            }
        }
    }

    /// Deletes `item` after the hub acknowledged it.
    func acknowledge(_ item: MeetingOutboxItem) throws {
        let fileURL = url(for: item.ordinal)
        if fileManager.fileExists(atPath: fileURL.path) { try fileManager.removeItem(at: fileURL) }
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
