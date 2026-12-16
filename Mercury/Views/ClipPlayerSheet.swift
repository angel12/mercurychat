import AVKit
import ChatCore
import MercuryKit
import SwiftUI

extension MessageAttachment.Kind {
    /// SF Symbol for a byte-less attachment chip, shared by the composer
    /// tray and the transcript so a file looks the same before and after
    /// sending.
    var chipIcon: String {
        switch self {
        case .image: "photo"
        case .pdf: "doc.richtext"
        case .file: "doc"
        case .audio: "waveform"
        case .video: "film"
        }
    }
}

/// "Play this clip" from an attachment chip. Set once per chat by
/// `ChatContentView`; Equatable by the chat it belongs to, so re-setting it
/// on each body pass doesn't invalidate the bubbles (like `BranchAction`).
struct PlayClipAction: Equatable {
    let chatID: UUID
    let perform: @MainActor (MessageAttachment) -> Void

    @MainActor func callAsFunction(_ attachment: MessageAttachment) { perform(attachment) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.chatID == rhs.chatID }
}

private struct PlayClipKey: EnvironmentKey {
    static let defaultValue: PlayClipAction? = nil
}

extension EnvironmentValues {
    var playClip: PlayClipAction? {
        get { self[PlayClipKey.self] }
        set { self[PlayClipKey.self] = newValue }
    }
}

/// The clip player: fetches a playable file (the local copy, or a download
/// from the server on first play), then plays it with the system controls.
struct ClipPlayerSheet: View {
    let attachment: MessageAttachment
    let load: @MainActor (MessageAttachment) async throws -> URL

    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .loading
    /// True when this sheet switched the audio session to playback and owes
    /// it back on close.
    @State private var claimedAudioSession = false

    private enum Phase {
        case loading
        case ready(AVPlayer)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(attachment.filename)
                #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        #if os(macOS)
            .frame(minWidth: 480, minHeight: attachment.kind == .audio ? 240 : 360)
        #endif
        .task { await prepare() }
        .onDisappear {
            if case .ready(let player) = phase { player.pause() }
            releaseAudioSession()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text(attachment.localURL == nil ? "Downloading clip…" : "Opening clip…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready(let player):
            VideoPlayer(player: player) {
                if attachment.kind == .audio {
                    // Audio has no picture: a waveform where the video would be.
                    Image(systemName: "waveform")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Player for \(attachment.filename)")
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't play this clip", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await prepare() } }
            }
        }
    }

    private func prepare() async {
        phase = .loading
        do {
            let url = try await load(attachment)
            let player = AVPlayer(url: url)
            claimAudioSession()
            phase = .ready(player)
            player.play()
        } catch is CancellationError {
            return
        } catch let HermesError.httpError(status, _) where status == 404 {
            phase = .failed("The server doesn't have this clip anymore.")
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// The app's default session obeys the silent switch, so a clip would
    /// play mute on a silenced iPhone. Switch to playback, unless voice has
    /// set its own category (it is audible already, and voice owns it).
    private func claimAudioSession() {
        #if os(iOS) || os(visionOS)
            guard !claimedAudioSession else { return }
            let session = AVAudioSession.sharedInstance()
            guard session.category == .soloAmbient || session.category == .ambient else { return }
            do {
                try session.setCategory(.playback, mode: .moviePlayback)
                try session.setActive(true)
                claimedAudioSession = true
            } catch {
                // Best effort: the clip still plays, as the switch allows.
            }
        #endif
    }

    private func releaseAudioSession() {
        #if os(iOS) || os(visionOS)
            guard claimedAudioSession else { return }
            claimedAudioSession = false
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            try? session.setCategory(.soloAmbient)
        #endif
    }
}
