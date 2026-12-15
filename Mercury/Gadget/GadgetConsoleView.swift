#if os(iOS)
    import GadgetCore
    import SwiftUI

    /// The gadget's console, as over USB. For diagnosis, not everyday use.
    struct GadgetConsoleView: View {
        let id: UUID
        @Environment(GadgetManager.self) private var gadgets
        @State private var line = ""
        struct Line: Identifiable { let id: Int; let text: String }
        @State private var history: [Line] = []
        @State private var sending = false

        var body: some View {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    List(history) { Text($0.text).font(.caption.monospaced()).textSelection(.enabled) }
                        .listStyle(.plain)
                        .onChange(of: history.count) { _, _ in
                            if let last = history.last { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                }
                HStack {
                    TextField("status, diag, get volume…", text: $line)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.body.monospaced())
                        .onSubmit(send)
                    Button("Send", action: send).disabled(line.isEmpty || sending)
                }
                .padding()
            }
            .navigationTitle("Console")
        }

        private func send() {
            let text = line
            guard !text.isEmpty, !sending else { return }
            line = ""
            append("> " + text)
            sending = true
            Task {
                defer { sending = false }
                do {
                    let reply = try await gadgets.send(try ConsoleCommand(raw: text), to: id, retryOnBusy: false)
                    switch reply {
                    case .ok(let s): append("@ok " + s)
                    case .error(let s): append("@error " + s)
                    case .tagged(let tag, let body): append("@\(tag) \(body)")
                    case .text(let s): append(s)
                    }
                } catch {
                    append("! " + GadgetText.error(error))
                }
            }
        }

        private func append(_ text: String) { history.append(Line(id: history.count, text: text)) }
    }
#endif
