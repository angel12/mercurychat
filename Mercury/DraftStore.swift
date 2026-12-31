import ChatCore
import CryptoKit
import Foundation
import MercuryKit

/// Unsent messages on this device, so they survive quitting the app. Each
/// server has a folder with a folder per draft: `draft.json` beside its files.
/// Disk work runs in order on one queue.
final class DraftStore: @unchecked Sendable {
    /// A draft without its files' bytes.
    struct Record: Codable, Equatable {
        struct Reply: Codable, Equatable {
            var author: String
            var excerpt: String
            var messageID: String?
            var rowID: Int?
        }
        struct File: Codable, Equatable {
            var id: String
            var filename: String
            var kind: MessageAttachment.Kind
        }
        var id: UUID
        /// Its place among the server's drafts, oldest first.
        var order: Int
        var key: ChatController.UnsentKey
        var text: String
        var reply: Reply?
        var files: [File]
    }

    struct Saved: Sendable {
        var record: Record
        var files: [PendingAttachment]
    }

    private let root: URL
    private let queue = DispatchQueue(label: "com.mercury.drafts", qos: .userInitiated)
    /// The draft folders on disk, by server. Only on `queue`. A nil record
    /// means a write failed partway, so the next one writes everything. A
    /// folder that couldn't be read isn't here, so saving never deletes it.
    private var known: [String: [UUID: Record?]] = [:]

    init(root: URL) { self.root = root }

    static func live() -> DraftStore {
        DraftStore(root: URL.applicationSupportDirectory.appending(path: "Drafts", directoryHint: .isDirectory))
    }

    func load(server: String) async -> [Saved] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.read(server)) }
        }
    }

    /// Make the server's saved drafts these. `written` runs right after, on
    /// the store's queue, with the drafts now on disk;
    /// `completion` gets false when there were some.
    func save(
        _ drafts: [(record: Record, attachments: [PendingAttachment])], server: String,
        written: @escaping @Sendable (_ onDisk: Set<UUID>) -> Void = { _ in },
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        queue.async {
            var known = self.known[server] ?? [:]
            var failed: Set<UUID> = []
            for draft in drafts {
                let old = known[draft.record.id] ?? nil
                guard old != draft.record else { continue }
                do {
                    try self.write(draft.record, attachments: draft.attachments, replacing: old, server: server)
                    known[draft.record.id] = .some(draft.record)
                } catch {
                    known[draft.record.id] = .some(nil)
                    failed.insert(draft.record.id)
                }
            }
            for id in Set(known.keys).subtracting(drafts.map(\.record.id)) {
                let folder = self.folder(id, server: server)
                try? FileManager.default.removeItem(at: folder)
                if !FileManager.default.fileExists(atPath: folder.path) { known.removeValue(forKey: id) }
            }
            self.known[server] = known
            written(Set(drafts.map(\.record.id)).subtracting(failed))
            let saved = failed.isEmpty
            Task { @MainActor in completion(saved) }
        }
    }

    func removeAll(server: String) {
        queue.async {
            self.known[server] = nil
            try? FileManager.default.removeItem(at: self.folder(server: server))
        }
    }

    /// Returns once everything asked for so far is on disk.
    func waitUntilSaved() { queue.sync {} }

    // MARK: On the queue

    private func folder(server: String) -> URL {
        root.appending(path: Self.digest(server), directoryHint: .isDirectory)
    }

    private func folder(_ id: UUID, server: String) -> URL {
        folder(server: server).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private static let recordName = "draft.json"

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func thumbnailName(_ id: String) -> String { digest(id) + ".thumbnail" }

    private func write(
        _ record: Record, attachments: [PendingAttachment], replacing old: Record?, server: String
    ) throws {
        let files = FileManager.default
        if !files.fileExists(atPath: root.path) {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
        }
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var root = root
        try root.setResourceValues(excluded)
        let folder = folder(record.id, server: server)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // A file never changes under its id, so typing rewrites only the text.
        for attachment in attachments where old?.files.contains(where: { $0.id == attachment.id }) != true {
            try attachment.data.write(to: folder.appending(path: Self.digest(attachment.id)), options: .atomic)
            try attachment.thumbnail?.write(
                to: folder.appending(path: Self.thumbnailName(attachment.id)), options: .atomic)
        }
        try JSONEncoder().encode(record).write(to: folder.appending(path: Self.recordName), options: .atomic)
        guard old?.files != record.files else { return }
        let wanted = Set(record.files.flatMap { [Self.digest($0.id), Self.thumbnailName($0.id)] } + [Self.recordName])
        for name in try files.contentsOfDirectory(atPath: folder.path) where !wanted.contains(name) {
            try? files.removeItem(at: folder.appending(path: name))
        }
    }

    private func read(_ server: String) -> [Saved] {
        let files = FileManager.default
        let names = (try? files.contentsOfDirectory(atPath: folder(server: server).path)) ?? []
        var drafts: [Saved] = []
        for id in names.compactMap(UUID.init(uuidString:)) {
            let folder = folder(id, server: server)
            let url = folder.appending(path: Self.recordName)
            guard files.fileExists(atPath: url.path) else {
                // The app stopped before the draft was complete.
                try? files.removeItem(at: folder)
                continue
            }
            guard let data = try? Data(contentsOf: url),
                let record = try? JSONDecoder().decode(Record.self, from: data), record.id == id,
                let attachments = try? record.files.compactMap({ try read($0, in: folder) })
            else { continue }
            drafts.append(Saved(record: record, files: attachments))
        }
        known[server] = Dictionary(uniqueKeysWithValues: drafts.map { ($0.record.id, .some($0.record)) })
        return drafts.sorted { $0.record.order < $1.record.order }
    }

    /// Nil when the file is gone. Throws when it's there but can't be read.
    private func read(_ file: Record.File, in folder: URL) throws -> PendingAttachment? {
        // Mapped: a draft nobody opens costs no memory. Deleting the file
        // later leaves the mapping valid.
        let url = folder.appending(path: Self.digest(file.id))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return PendingAttachment(
            id: file.id, filename: file.filename, data: try Data(contentsOf: url, options: .mappedIfSafe),
            kind: file.kind,
            thumbnail: try? Data(contentsOf: folder.appending(path: Self.thumbnailName(file.id))))
    }
}

extension DraftStore.Record.Reply {
    init(_ target: ReplyTarget) {
        self.init(
            author: target.author.rawValue, excerpt: target.excerpt, messageID: target.messageID, rowID: target.rowID)
    }

    var target: ReplyTarget? {
        var json: [String: JSONValue] = ["author": .string(author), "excerpt": .string(excerpt)]
        json["message_id"] = messageID.map { .string($0) }
        json["row_id"] = rowID.map { .number(Double($0)) }
        return ReplyTarget(json: .object(json))
    }
}
