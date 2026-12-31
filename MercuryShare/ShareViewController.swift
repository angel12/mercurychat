import SwiftUI
import UIKit

/// The share sheet's Mercury Chat screen. It saves what was shared; the chat
/// is chosen in the app, since iOS doesn't let a share extension open it.
final class ShareViewController: UIViewController {
    private let progress = ShareProgress()
    private var saving: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareStatusView(
            progress: progress,
            cancel: { [weak self] in
                self?.saving?.cancel()
                self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
            },
            done: { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) }))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        let providers = items.flatMap { $0.attachments ?? [] }
        let captions = items.compactMap { $0.attributedContentText?.string }
        saving = Task { [progress] in
            guard let inbox = ShareInbox.live() else {
                progress.state = .failed("This copy of Mercury Chat isn't set up for sharing.")
                return
            }
            do {
                let outcome = try await ShareImporter(inbox: inbox).save(providers, captions: captions)
                progress.state = .saved(problems: outcome.problems.map(\.localizedDescription))
            } catch {
                progress.state = .failed(error.localizedDescription)
            }
        }
    }
}

@MainActor
@Observable
final class ShareProgress {
    enum State: Equatable {
        case saving
        case saved(problems: [String])
        case failed(String)
    }
    var state: State = .saving
}

private struct ShareStatusView: View {
    let progress: ShareProgress
    let cancel: () -> Void
    let done: () -> Void

    var body: some View {
        NavigationStack {
            status
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Mercury Chat")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if case .saved = progress.state {
                        ToolbarItem(placement: .confirmationAction) { Button("Done", action: done) }
                    } else {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                    }
                }
        }
    }

    @ViewBuilder private var status: some View {
        switch progress.state {
        case .saving:
            ProgressView("Saving…")
        case .saved(let problems):
            ContentUnavailableView {
                Label("Ready to send", systemImage: "checkmark.circle")
            } description: {
                Text("Open Mercury Chat to choose a chat.")
                ForEach(problems, id: \.self) { problem in
                    Text("Left out: \(problem)").foregroundStyle(.red)
                }
            }
        case .failed(let message):
            ContentUnavailableView(
                "Couldn't share this", systemImage: "exclamationmark.triangle", description: Text(message))
        }
    }
}
