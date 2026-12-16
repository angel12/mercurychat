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
            return nil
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
