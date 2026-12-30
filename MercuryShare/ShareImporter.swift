import Foundation
import UniformTypeIdentifiers

#if canImport(UIKit)
    import UIKit
#endif

/// Copies what another app shared into the inbox. Files go from disk to disk:
/// a share extension gets too little memory to hold a video.
@MainActor
struct ShareImporter {
    enum Failure: LocalizedError, Equatable {
        case nothing
        case tooLarge(String, megabytes: Int)
        case tooMany
        case unreadable

        var errorDescription: String? {
            switch self {
            case .nothing: "There's nothing here that Mercury Chat can use."
            case .tooLarge(let name, let megabytes): "\(name) is too large to send (\(megabytes) MB max)."
            case .tooMany: "Up to \(ShareInbox.maxFiles) attachments per message."
            case .unreadable: "Couldn't read one of the items."
            }
        }
    }

    struct Outcome {
        var share: ShareInbox.Share
        /// What was left out, and why.
        var problems: [Failure]
    }

    let inbox: ShareInbox
    var maxFileBytes = ShareInbox.maxFileBytes

    /// `captions` is text the other app sent along with its items, such as a
    /// page's title. Throws when none of it could be saved.
    func save(_ providers: [NSItemProvider], captions: [String]) async throws -> Outcome {
        var unfinished = try inbox.start()
        do {
            var texts = captions
            var problems: [Failure] = []
            for provider in providers {
                try Task.checkCancellation()
                do {
                    switch try await load(provider, into: unfinished) {
                    case .text(let text): texts.append(text)
                    case .file(let url): unfinished.added(url)
                    }
                } catch let failure as Failure {
                    if !problems.contains(failure) { problems.append(failure) }
                }
            }
            let text = Self.joined(texts)
            guard !text.isEmpty || !unfinished.files.isEmpty else { throw problems.first ?? .nothing }
            try Task.checkCancellation()
            return Outcome(share: try inbox.finish(unfinished, text: text), problems: problems)
        } catch {
            inbox.abandon(unfinished)
            throw error
        }
    }

    /// One per line, each once. Apps often send a link twice, alone and in the
    /// caption, so one a caption already has is left out too.
    static func joined(_ texts: [String]) -> String {
        func isLink(_ text: String) -> Bool {
            text.contains("://") && !text.contains(where: \.isWhitespace)
        }
        let texts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var kept: [String] = []
        for text in texts where !text.isEmpty && !kept.contains(text) {
            // Whole words: one link can be the start of another.
            if isLink(text), texts.contains(where: {
                !isLink($0) && $0.split(whereSeparator: \.isWhitespace).contains { $0 == text }
            }) { continue }
            kept.append(text)
        }
        return kept.joined(separator: "\n")
    }

    // MARK: One item

    private enum Loaded: Sendable {
        case text(String)
        case file(URL)
    }

    private func load(_ provider: NSItemProvider, into unfinished: ShareInbox.Unfinished) async throws -> Loaded {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let full = unfinished.files.count >= ShareInbox.maxFiles
            let url = try await url(from: provider)
            guard !full else { throw Failure.tooMany }
            return .file(try Self.copy(url, into: unfinished, maxBytes: maxFileBytes))
        }
        // The item's own type, most specific first. A link or text can come
        // with a preview image, so only media wins over them.
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        func first(_ parents: UTType...) -> UTType? {
            types.first { type in parents.contains { type.conforms(to: $0) } }
        }
        if let media = first(.image, .audiovisualContent, .pdf) {
            return try await file(from: provider, type: media, into: unfinished)
        }
        if first(.url) != nil {
            return .text(try await url(from: provider).absoluteString)
        }
        if let text = first(.plainText) {
            // A text file is named like one. Shared text may have a title.
            let name = (provider.suggestedName ?? "") as NSString
            if UTType(filenameExtension: name.pathExtension)?.isDynamic == false {
                return try await file(from: provider, type: text, into: unfinished)
            }
            return .text(try await string(from: provider))
        }
        guard let type = first(.data) else { throw Failure.nothing }
        return try await file(from: provider, type: type, into: unfinished)
    }

    private func url(from provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(with: url.map { .success($0) } ?? .failure(Failure.unreadable))
            }
        }
    }

    private func string(from provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                continuation.resume(with: text.map { .success($0) } ?? .failure(Failure.unreadable))
            }
        }
    }

    private func file(
        from provider: NSItemProvider, type: UTType, into unfinished: ShareInbox.Unfinished
    ) async throws -> Loaded {
        guard unfinished.files.count < ShareInbox.maxFiles else { throw Failure.tooMany }
        let maxBytes = maxFileBytes
        do {
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                    // The file is gone once this returns, so copy it here.
                    continuation.resume(with: Result {
                        guard let url else { throw Failure.unreadable }
                        return .file(try Self.copy(url, into: unfinished, maxBytes: maxBytes))
                    })
                }
            }
        } catch Failure.unreadable {
            #if canImport(UIKit)
                // A screenshot being edited comes as a picture, not a file.
                if type.conforms(to: .image), let data = await picture(from: provider, type: type) {
                    guard data.count <= maxBytes else { throw Self.tooLarge("The image", maxBytes) }
                    let destination = try unfinished.destination(for: "image.png")
                    try data.write(to: destination)
                    return .file(destination)
                }
            #endif
            throw Failure.unreadable
        }
    }

    #if canImport(UIKit)
        private func picture(from provider: NSItemProvider, type: UTType) async -> Data? {
            await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                    continuation.resume(returning: (item as? UIImage)?.pngData())
                }
            }
        }
    #endif

    private nonisolated static func tooLarge(_ name: String, _ maxBytes: Int) -> Failure {
        .tooLarge(name, megabytes: maxBytes / (1024 * 1024))
    }

    private nonisolated static func copy(
        _ url: URL, into unfinished: ShareInbox.Unfinished, maxBytes: Int
    ) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            values.isRegularFile == true
        else { throw Failure.unreadable }
        let isPDF = UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
        let maxBytes = isPDF ? min(maxBytes, ShareInbox.maxPDFBytes) : maxBytes
        guard (values.fileSize ?? 0) <= maxBytes else { throw tooLarge(url.lastPathComponent, maxBytes) }
        let destination = try unfinished.destination(for: url.lastPathComponent)
        do { try FileManager.default.copyItem(at: url, to: destination) } catch { throw Failure.unreadable }
        return destination
    }
}
