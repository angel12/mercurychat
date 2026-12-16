import Foundation
import MercuryKit

/// What one attach step staged: gateway paths that must be unstaged on any
/// later failure (images and rendered PDF pages sit in `attached_images`
/// and would be silently consumed by the NEXT prompt), and an optional
/// `@file:` directive line for the submitted text (a staged FILE is inert
/// until a prompt references it, so its failure cleanup is simply not
/// submitting the ref).
public struct StagedAttachment: Sendable, Equatable {
    public var detachPaths: [String]
    public var refText: String?
    /// The entries a session-authority submit names in its `attachments`
    /// list. There, staged uploads attach only when the submit names them,
    /// so a send that fails leaves nothing behind for the next prompt.
    public var uploads: [StagedUpload]

    public init(detachPaths: [String], refText: String?, uploads: [StagedUpload] = []) {
        self.detachPaths = detachPaths
        self.refText = refText
        self.uploads = uploads
    }
}

/// Sequences a send with attachments: stage every attachment, then submit
/// the text with each staged attachment's `@file:` ref line appended, and
/// the staged uploads to name in the submit.
///
/// Failure atomicity is the whole point: an image staged by a successful
/// attach whose submit then fails stays staged server-side and would be
/// silently consumed by the NEXT prompt (and double-attached by a retry).
/// Every failure path best-effort detaches the paths this call staged, then
/// rethrows the original error — so callers may always retry by re-running
/// the full dispatch. Staged files need no such unstaging: nothing reads
/// them until a prompt names them, and the failed prompt never shipped.
public enum AttachmentUpload {
    /// Returns whatever `submit` returns: the server's status, or its whole
    /// receipt.
    public static func dispatch<Receipt>(
        text: String,
        attachments: [PendingAttachment],
        attach: (PendingAttachment) async throws -> StagedAttachment,
        detach: (String) async -> Void,
        submit: (String, [StagedUpload]) async throws -> Receipt
    ) async throws -> Receipt {
        var staged: [StagedAttachment] = []
        do {
            for attachment in attachments {
                staged.append(try await attach(attachment))
            }
            let refs = staged.compactMap(\.refText)
            let outgoing =
                refs.isEmpty
                ? text
                : (text.isEmpty
                    ? refs.joined(separator: "\n")
                    : text + "\n" + refs.joined(separator: "\n"))
            return try await submit(outgoing, staged.flatMap(\.uploads))
        } catch {
            for path in staged.flatMap(\.detachPaths) { await detach(path) }
            throw error
        }
    }
}
