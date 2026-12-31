import AVFoundation
import ChatCore
import Foundation
import MercuryVoiceEngine
import Observation

/// Records a voice message for one chat's composer. The recording goes into
/// the tray like any attached clip. The server's speech-to-text then puts the
/// words in the message field, to check and send: a model that can't listen
/// is only told where the file is.
@MainActor @Observable
final class VoiceMessageRecorder {
    enum Phase: Equatable {
        case idle
        /// Asking for the microphone, or opening it.
        case starting
        case recording(since: Date)
        /// Closing the file and moving it into the tray.
        case finishing
        case transcribing
    }

    /// The composer being recorded for.
    struct Destination {
        var attachments: ComposerAttachments
        var transcribe: @MainActor (Data) async throws -> String
        var addText: @MainActor (String) -> Void
    }

    /// Speech-to-text providers refuse longer ones.
    static let limit: TimeInterval = 15 * 60
    static let shortest: TimeInterval = 0.5
    nonisolated static let filename = "voice-message.m4a"
    nonisolated static let mimeType = "audio/m4a"

    /// Which chat is recording. Another window's recording ends when this
    /// one starts.
    @MainActor final class Turn {
        static let shared = Turn()
        fileprivate weak var holder: VoiceMessageRecorder?
    }

    private(set) var phase: Phase = .idle
    var level: Float { capture.level }

    @ObservationIgnored private let capture: any VoiceMessageCapturing
    @ObservationIgnored private let microphone: any MicrophoneAuthorizing
    @ObservationIgnored private let turn: Turn
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var destination: Destination?
    @ObservationIgnored private var file: URL?
    /// False once the chat has gone: the recording is kept, its words aren't.
    @ObservationIgnored private var wantsText = true
    @ObservationIgnored private var transcription: Task<Void, Never>?
    /// Counts starts, so one cancelled while asking for the microphone stays so.
    @ObservationIgnored private var attempt = 0

    init(
        capture: any VoiceMessageCapturing = SystemVoiceMessageCapture(),
        microphone: any MicrophoneAuthorizing = SystemMicrophoneAuthorization(),
        turn: Turn = .shared,
        now: @escaping () -> Date = Date.init
    ) {
        self.capture = capture
        self.microphone = microphone
        self.turn = turn
        self.now = now
    }

    func start(for destination: Destination) async {
        guard phase == .idle else { return }
        let attachments = destination.attachments
        attachments.beginBatch()
        // Held until the recording is in the tray, so nothing sends without it.
        guard attachments.reserveSlots(1) == 1 else { return }
        self.destination = destination
        wantsText = true
        phase = .starting
        attempt += 1
        let mine = attempt
        if let other = turn.holder, other !== self { await other.stop() }
        turn.holder = self
        let allowed = await microphone.request() == .granted
        guard phase == .starting, mine == attempt else { return }  // cancelled meanwhile
        guard allowed else {
            return abandon("Mercury Chat can't use the microphone. Allow it in the system's privacy settings.")
        }
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "VoiceMessages/\(UUID().uuidString)", directoryHint: .isDirectory)
        let file = folder.appending(path: Self.filename)
        self.file = file
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try capture.start(file, limit: Self.limit) { [weak self] in
                Task { await self?.stop() }
            }
            phase = .recording(since: now())
        } catch {
            abandon("Couldn't start recording: \(error.localizedDescription)")
        }
    }

    /// Finish and keep the recording. Returns once it's in the tray; its
    /// words follow.
    func stop() async {
        if phase == .starting { return cancel() }
        guard case .recording(let since) = phase, let destination, let file else { return }
        phase = .finishing
        let length = now().timeIntervalSince(since)
        let complete = await capture.stop()
        if length < Self.shortest {
            return abandon("That recording was too short.")
        }
        guard complete else { return abandon("Couldn't save the recording.") }
        let attachments = destination.attachments
        let earlier = Set(attachments.items.map(\.id))
        await attachments.addReserved(contentsOf: file)  // takes the reservation
        removeFile()
        guard wantsText, let clip = attachments.items.first(where: { !earlier.contains($0.id) }) else {
            return finish()
        }
        phase = .transcribing
        transcription = Task { await transcribe(clip, for: destination) }
    }

    private func transcribe(_ clip: PendingAttachment, for destination: Destination) async {
        let result: Result<String, any Error>
        do {
            result = .success(try await destination.transcribe(clip.data))
        } catch {
            result = .failure(error)
        }
        let skipped = Task.isCancelled
        finish()
        let attachments = destination.attachments
        // Skipped, or the recording was removed from the tray.
        guard !skipped, attachments.items.contains(where: { $0.id == clip.id }) else { return }
        switch result {
        case .success(let text):
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if words.isEmpty {
                attachments.error = "No speech was found in the recording. You can still send it."
            } else {
                destination.addText(words)
            }
        case .failure(let error):
            attachments.error =
                "Couldn't turn the recording into text. You can still send it. (\(error.localizedDescription))"
        }
    }

    /// Throw the recording away.
    func cancel() {
        switch phase {
        case .starting: abandon(nil)
        case .recording:
            phase = .finishing
            Task {
                _ = await capture.stop()
                abandon(nil)
            }
        case .idle, .finishing, .transcribing: break
        }
    }

    /// Send the recording without waiting for its words.
    func skipText() { transcription?.cancel() }

    /// The chat is leaving the screen: its draft keeps the recording.
    func chatClosed() {
        wantsText = false
        skipText()
        Task { await stop() }
    }

    private func abandon(_ message: String?) {
        removeFile()
        if let message { destination?.attachments.error = message }
        destination?.attachments.endPreparation()
        finish()
    }

    private func finish() {
        destination = nil
        transcription = nil
        phase = .idle
        if turn.holder === self { turn.holder = nil }
    }

    private func removeFile() {
        if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        file = nil
    }
}

/// The microphone, writing to a file.
@MainActor
protocol VoiceMessageCapturing: AnyObject {
    /// 0 to 1.
    var level: Float { get }
    /// `ended` runs if recording ends by itself: the limit, a phone call.
    func start(_ file: URL, limit: TimeInterval, ended: @escaping @MainActor () -> Void) throws
    /// Closes the file; false if it couldn't be written.
    func stop() async -> Bool
}

@MainActor
final class SystemVoiceMessageCapture: NSObject, VoiceMessageCapturing, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    private var ended: (@MainActor () -> Void)?
    private var closing: CheckedContinuation<Bool, Never>?
    /// Set when recording finished before `stop` asked.
    private var finished: Bool?
    private var interruptions: (any NSObjectProtocol)?

    struct CannotRecord: LocalizedError {
        var errorDescription: String? { "The microphone isn't available." }
    }

    var level: Float {
        guard let recorder, recorder.isRecording else { return 0 }
        recorder.updateMeters()
        // Speech sits between about -50 dB and -10 dB.
        return min(1, max(0, (recorder.averagePower(forChannel: 0) + 50) / 40))
    }

    func start(_ file: URL, limit: TimeInterval, ended: @escaping @MainActor () -> Void) throws {
        finished = nil
        do {
            #if !os(macOS)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
                try session.setActive(true)
            #endif
            // Mono speech, about 14 MB an hour.
            let recorder = try AVAudioRecorder(
                url: file,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
                ])
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: limit) else { throw CannotRecord() }
            self.recorder = recorder
            self.ended = ended
        } catch {
            releaseSession()
            throw error
        }
        #if !os(macOS)
            interruptions = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                    AVAudioSession.InterruptionType(rawValue: raw) == .began
                else { return }
                MainActor.assumeIsolated { self?.ended?() }
            }
        #endif
    }

    func stop() async -> Bool {
        guard let recorder else { return false }
        ended = nil
        let complete: Bool
        if let finished {
            complete = finished
        } else {
            complete = await withCheckedContinuation { continuation in
                closing = continuation
                recorder.stop()
                // Send waits for this, so it can't wait forever.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    guard self?.recorder === recorder else { return }
                    self?.recorderFinished(false)
                }
            }
        }
        self.recorder = nil
        if let interruptions { NotificationCenter.default.removeObserver(interruptions) }
        interruptions = nil
        releaseSession()
        return complete
    }

    /// Only while the session is still set for this: a voice conversation
    /// that started meanwhile owns it now.
    private func releaseSession() {
        #if !os(macOS)
            let session = AVAudioSession.sharedInstance()
            guard session.category == .record else { return }
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            try? session.setCategory(.soloAmbient)
        #endif
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in self.recorderFinished(flag) }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        Task { @MainActor in self.recorderFinished(false) }
    }

    private func recorderFinished(_ complete: Bool) {
        guard recorder != nil, finished == nil else { return }
        finished = complete
        if let closing {
            self.closing = nil
            closing.resume(returning: complete)
        } else {
            ended?()
        }
    }
}
