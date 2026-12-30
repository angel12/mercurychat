import Foundation
import notify

/// What other apps shared with Mercury, waiting for the user to choose a chat.
/// The share extension writes it and the app reads it, in the folder the two
/// have in common. Each share has a folder: `share.json` beside its files.
struct ShareInbox: Sendable {
    struct Share: Codable, Equatable, Identifiable, Sendable {
        var id: UUID
        var date: Date
        /// Shared text and links, ready for the composer.
        var text: String
        /// Names in the share's folder. Each file has a folder of its own, so
        /// two can have the same name.
        var files: [String]
    }

    /// Also the composer's limits.
    static let maxFiles = 5
    static let maxFileBytes = 60 * 1024 * 1024
    static let maxPDFBytes = 50 * 1024 * 1024

    static let appGroup = "group.com.spencermcguire.mercurychat"
    private static let recordName = "share.json"
    private static let unfinishedPrefix = "unfinished-"

    let root: URL

    init(root: URL) { self.root = root }

    /// Nil when this build isn't signed for the app group.
    static func live() -> ShareInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup).map {
            ShareInbox(root: $0.appending(path: "Shared", directoryHint: .isDirectory))
        }
    }

    // MARK: Writing (the share extension)

    /// A share being filled. The app sees it only once it's finished, so one
    /// cut short is never offered.
    struct Unfinished: Sendable {
        fileprivate let id = UUID()
        fileprivate let folder: URL
        private(set) var files: [String] = []

        /// Where to put a file. Call `added` once it's there.
        func destination(for filename: String) throws -> URL {
            let folder = folder.appending(path: "\(files.count)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.appending(path: Self.safe(filename))
        }

        mutating func added(_ file: URL) { files.append("\(files.count)/\(file.lastPathComponent)") }

        private static func safe(_ filename: String) -> String {
            let name = filename.replacingOccurrences(of: "/", with: "-")
            return ["", ".", ".."].contains(name) ? "file" : name
        }
    }

    func start(now: Date = .now) throws -> Unfinished {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var root = root
        try root.setResourceValues(excluded)
        // The date is in the name: reading a file's own date needs a declared reason.
        let name = "\(Self.unfinishedPrefix)\(Int(now.timeIntervalSince1970))-\(UUID().uuidString)"
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return Unfinished(folder: folder)
    }

    @discardableResult
    func finish(_ unfinished: Unfinished, text: String, now: Date = .now) throws -> Share {
        let share = Share(id: unfinished.id, date: now, text: text, files: unfinished.files)
        try JSONEncoder().encode(share).write(to: unfinished.folder.appending(path: Self.recordName))
        try FileManager.default.moveItem(at: unfinished.folder, to: folder(share.id))
        notify_post(Self.arrival)
        return share
    }

    func abandon(_ unfinished: Unfinished) {
        try? FileManager.default.removeItem(at: unfinished.folder)
    }

    // MARK: Reading (the app)

    private static let arrival = "com.spencermcguire.mercurychat.shared"

    /// Call `handler` whenever a share is finished, for as long as the app
    /// runs: on an iPad, Mercury may be on screen beside the other app.
    static func onArrival(_ handler: @escaping @MainActor @Sendable () -> Void) {
        var token: Int32 = 0
        notify_register_dispatch(arrival, &token, .main) { _ in MainActor.assumeIsolated { handler() } }
    }

    /// Every finished share, oldest first.
    func pending() -> [Share] {
        names().compactMap(UUID.init(uuidString:)).compactMap { id in
            guard let data = try? Data(contentsOf: folder(id).appending(path: Self.recordName)),
                let share = try? JSONDecoder().decode(Share.self, from: data), share.id == id
            else { return nil }
            return share
        }
        .sorted { $0.date < $1.date }
    }

    func urls(of share: Share) -> [URL] {
        share.files.map { folder(share.id).appending(path: $0) }
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    /// Delete what an interrupted share left behind. One less than an hour old
    /// may still be filling.
    func removeAbandoned(now: Date = .now) {
        for name in names() where name.hasPrefix(Self.unfinishedPrefix) {
            let started = name.dropFirst(Self.unfinishedPrefix.count).prefix { $0 != "-" }
            guard let started = Double(started), now.timeIntervalSince1970 - started > 3600 else { continue }
            try? FileManager.default.removeItem(at: root.appending(path: name))
        }
    }

    private func names() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    }

    private func folder(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }
}
