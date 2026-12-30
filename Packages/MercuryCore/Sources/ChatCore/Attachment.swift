import Foundation

/// An attachment carried by a user message. `Kind` decides how the bytes
/// reach the model: inline vision pages, or a staged workspace file the
/// prompt points at.
public struct MessageAttachment: Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case image
        /// Rendered to vision pages server-side (`pdf.attach`); falls back to
        /// `.file` semantics when the gateway lacks poppler.
        case pdf
        /// Staged into the session workspace (`file.attach`); reaches the model
        /// as an `@file:` ref line appended to the submitted prompt.
        case file
        /// An audio file or video clip (`media.attach_bytes`, Hermes v1.0.4+);
        /// falls back to `.file` semantics on an older backend. Plays back in
        /// the clip player.
        case audio
        case video

        /// True for the kinds the clip player opens.
        public var isClip: Bool { self == .audio || self == .video }
    }

    public var id: String
    public var kind: Kind
    public var filename: String
    /// Encoded image bytes for live-session thumbnails. Nil on rows rebuilt
    /// from hydration — the backend doesn't round-trip attachment bytes, so
    /// those render as a chip instead.
    public var previewData: Data?
    /// A clip's playable copy on this device: written when the clip was
    /// attached, so a just-sent clip plays without a download.
    public var localURL: URL?
    /// A clip's path on the server, from a hydrated row's hint line; the
    /// player downloads it from there.
    public var serverPath: String?

    public init(
        id: String, kind: Kind, filename: String, previewData: Data? = nil,
        localURL: URL? = nil, serverPath: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.filename = filename
        self.previewData = previewData
        self.localURL = localURL
        self.serverPath = serverPath
    }

    /// True when the clip player has something to play or fetch.
    public var isPlayable: Bool { kind.isClip && (localURL != nil || serverPath != nil) }
}

/// An attachment staged in the composer, ready to upload: `data` is exactly
/// what the wire should carry. Only `.image` bytes are downscaled/transcoded
/// on the way in (`ImageAttachmentPreparer`); `.pdf` and `.file` carry the
/// file's raw bytes, since the server renders or stages them itself.
public struct PendingAttachment: Sendable, Equatable, Identifiable {
    public var id: String
    public var filename: String
    public var data: Data
    public var kind: MessageAttachment.Kind
    /// Small preview (≤512 px JPEG) for tray/echo thumbnails, so the
    /// transcript never holds the full wire bytes. Populated on `.image`
    /// attachments only, where nil falls back to `data`. `.pdf` and `.file`
    /// always leave it nil and are NOT drawn from `data` — their bytes aren't
    /// an image; they render as a filename chip instead.
    public var thumbnail: Data?
    /// A clip's playable copy in the clip cache (see `MediaClipCache`), so
    /// the sent row can play it without holding the bytes.
    public var localURL: URL?

    public init(
        id: String = UUID().uuidString, filename: String, data: Data,
        kind: MessageAttachment.Kind = .image, thumbnail: Data? = nil, localURL: URL? = nil
    ) {
        self.id = id
        self.filename = filename
        self.data = data
        self.kind = kind
        self.thumbnail = thumbnail
        self.localURL = localURL
    }
}
