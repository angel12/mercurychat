import CryptoKit
import Foundation

/// Where clips live on this device for the player: a copy written when a
/// clip is attached (so the sent row plays it at once), and downloads of
/// clips a reopened chat names by server path. Everything is under Caches,
/// so the system may purge it; a purged clip is simply fetched again.
public enum MediaClipCache {
    /// `Caches/MediaClips`, or a test override.
    public nonisolated(unsafe) static var directoryOverride: URL?

    public static var directory: URL {
        if let directoryOverride { return directoryOverride }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("MediaClips", isDirectory: true)
    }

    /// Write a just-attached clip's bytes under its own name, in a folder of
    /// its own so two clips with one name never collide. Nil when the write
    /// fails: the clip still sends, it just won't play until fetched.
    public static func storeLocalCopy(_ data: Data, filename: String) -> URL? {
        let folder = directory.appendingPathComponent("local/\(UUID().uuidString)", isDirectory: true)
        let target = folder.appendingPathComponent(safeName(filename))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            return target
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    /// At launch: copies an earlier run left behind. Nothing shows them now.
    public static func removeLocalCopies() {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("local", isDirectory: true))
    }

    /// Only a freshly allocated local folder can be discarded. No scan of
    /// other drafts, sent rows or downloaded clips is necessary.
    public final class DraftCopy: Sendable {
        public let url: URL
        @MainActor private var retained = false

        public init?(_ data: Data, filename: String) {
            guard let url = MediaClipCache.storeLocalCopy(data, filename: filename) else { return nil }
            self.url = url
        }

        @MainActor public func keepForPlayback() { retained = true }

        deinit {
            guard !retained else { return }
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    /// The cache file for a clip the server holds at `serverPath`, keyed by
    /// server and path. The extension is kept: AVFoundation picks the
    /// container from it.
    public static func downloadURL(forServerPath serverPath: String, server: String) -> URL {
        let digest = SHA256.hash(data: Data("\(server)\n\(serverPath)".utf8))
        let key = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let ext = (serverPath as NSString).pathExtension
        let name = ext.isEmpty ? key : "\(key).\(ext.lowercased())"
        return directory.appendingPathComponent("remote", isDirectory: true)
            .appendingPathComponent(name)
    }

    /// A file name safe to write: path separators and leading dots removed.
    static func safeName(_ filename: String) -> String {
        let base = (filename as NSString).lastPathComponent
            .replacingOccurrences(of: ":", with: "_")
        let trimmed = base.drop(while: { $0 == "." })
        return trimmed.isEmpty ? "clip" : String(trimmed)
    }
}

/// One sheet owns one request, including retries. A cache hit or download
/// can still succeed after cancellation, so gate delivery on the main actor.
@MainActor
public final class ClipPlaybackRequest {
    private var task: Task<Void, Never>?

    public init() {}

    public func cancel() {
        task?.cancel()
        task = nil
    }

    @discardableResult
    public func start(
        load: @escaping @MainActor () async throws -> URL,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) -> Task<Void, Never> {
        cancel()
        let request = Task {
            guard !Task.isCancelled else { return }
            let result: Result<URL, Error>
            do {
                result = .success(try await load())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            completion(result)
        }
        task = request
        return request
    }
}
