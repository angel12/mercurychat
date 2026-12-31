import ChatCore
import MercuryKit
import SwiftUI

/// First-run / connect screen: server field (accepts host, host:port, full
/// URL, or a pasted dashboard URL with ?token=), token secure field, recent
/// servers, and a swap to username/password when the server is gated.
struct ConnectView: View {
    @Environment(AppModel.self) private var model

    /// Server + token, with the token bound to the server it was entered
    /// for so it can never be sent to a different one (#104).
    @State private var form = ConnectFormState()
    @State private var connecting = false
    @State private var showHelp = false
    @State private var appLockShown = false
    #if os(iOS)
        @State private var gadgetsShown = false
    #endif

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                header

                if let pending = model.pendingPasswordLogin {
                    PasswordForm(pending: pending)
                        .id(pending.endpoint.key)
                } else if let oauth = model.pendingOAuthLogin {
                    oauthForm(oauth)
                } else {
                    serverForm
                }

                if let error = model.connectError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }

                if let insecure = model.pendingInsecureConnect {
                    insecureWarning(insecure)
                }

                if !model.savedServers.isEmpty, model.pendingPasswordLogin == nil {
                    recentServers
                }

                // Reachable before sign-in on every platform (#101).
                Link("Privacy Policy", destination: MercuryLinks.privacyPolicy)
                    .font(.footnote)
                #if !os(macOS)
                    // Also in the sidebar's Server menu, once connected.
                    Button("App Lock") { appLockShown = true }
                        .font(.footnote)
                #endif
            }
            .padding()
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showHelp) { ConnectHelpView() }
        #if !os(macOS)
            .sheet(isPresented: $appLockShown) {
                if let lock = model.appLock { AppLockSettingsView(lock: lock) }
            }
        #endif
        #if os(iOS)
            .overlay(alignment: .topTrailing) {
                Button {
                    gadgetsShown = true
                } label: {
                    Label("Gadgets", systemImage: "antenna.radiowaves.left.and.right")
                        .labelStyle(.iconOnly)
                        .padding()
                }
            }
            .sheet(isPresented: $gadgetsShown) { GadgetListView() }
        #endif
        .onAppear { applyPrefill() }
        .onChange(of: model.connectPrefill) { _, _ in applyPrefill() }
    }

    /// A push tap for a server with no saved credentials lands here with the server filled in.
    private func applyPrefill() {
        guard let prefill = model.connectPrefill else { return }
        form.setServer(prefill)
        model.connectPrefill = nil
    }

    private var header: some View {
        VStack(spacing: 8) {
            Image("MercuryIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 80, height: 80)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            Text("Mercury Chat")
                .font(.largeTitle.bold())
            Text("Connect to a Hermes Agent server")
                .foregroundStyle(.secondary)
        }
        .padding(.top, 32)
    }

    private var serverForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(
                "127.0.0.1:9119 or paste the dashboard URL",
                text: Binding(get: { form.server }, set: { form.setServer($0) }))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if !os(macOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif
                .onSubmit(connect)

            SecureField(
                "Session token (from the dashboard URL)",
                text: Binding(get: { form.token }, set: { form.setToken($0) }))
                .textFieldStyle(.roundedBorder)
                .onSubmit(connect)

            if form.tokenWasCleared {
                Text("The token was cleared because the server changed. Paste the token for this server.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text("Gated servers with a username & password skip this — just Connect.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button("How do I connect?") { showHelp = true }
                    .buttonStyle(.borderless)
                Spacer()
                Button(action: connect) {
                    if connecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Connect")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(form.server.isEmpty || connecting)
            }
        }
    }

    @Environment(\.openURL) private var openURL

    private func oauthForm(_ pending: AppModel.PendingOAuthLogin) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                "\(pending.endpoint.displayName) uses \(pending.providerDisplayName) sign-in. Mercury Chat opens your browser; after you approve, it finishes automatically."
            )
            .font(.callout)

            HStack {
                Button("Back") { model.cancelPasswordLogin() }
                    .buttonStyle(.borderless)
                Spacer()
                Button {
                    model.signInWithBrowser { url in openURL(url) }
                } label: {
                    Label("Sign In with Browser", systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func insecureWarning(_ pending: AppModel.PendingInsecureConnect) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Insecure connection", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)
            Text(
                "\(pending.endpoint.displayName) is not local and uses plain HTTP. Your password, tokens, and everything you type would cross the network unencrypted. Use https:// or a tunnel instead."
            )
            .font(.callout)
            HStack {
                Button("Cancel") { model.dismissInsecureConnect() }
                    .buttonStyle(.borderless)
                Spacer()
                Button("Connect Anyway", role: .destructive) {
                    Task { await model.connectInsecureAnyway() }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var recentServers: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent servers")
                .font(.headline)
            ForEach(model.savedServers) { server in
                HStack {
                    Button {
                        Task {
                            connecting = true
                            defer { connecting = false }
                            if let parsed = try? ServerEndpoint.parse(server.urlString) {
                                await model.connect(
                                    endpoint: parsed.endpoint,
                                    credentials: model.savedCredentials(for: parsed.endpoint))
                            }
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(server.name ?? server.urlString)
                                if server.name != nil {
                                    Text(server.urlString).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: "server.rack")
                        }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        model.forgetServer(server)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Forget this server and delete its stored credentials")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func connect() {
        guard !form.server.isEmpty, !connecting else { return }
        form.recordAttempt()
        let server = form.server
        let token = form.connectToken
        Task {
            connecting = true
            defer { connecting = false }
            await model.connect(input: server, token: token)
        }
    }
}

private struct PasswordForm: View {
    @Environment(AppModel.self) private var model
    let pending: AppModel.PendingPasswordLogin
    @State private var username: String
    @State private var password = ""
    @State private var connecting = false

    init(pending: AppModel.PendingPasswordLogin) {
        self.pending = pending
        _username = State(initialValue: pending.prefillUsername)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This server uses \(pending.providerDisplayName) authentication.")
                .font(.callout)

            TextField("Username", text: $username)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if !os(macOS)
                    .textInputAutocapitalization(.never)
                #endif

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(signIn)

            HStack {
                Button("Back") { model.cancelPasswordLogin() }
                    .buttonStyle(.borderless)
                Spacer()
                Button(action: signIn) {
                    if connecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Sign In")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(username.isEmpty || password.isEmpty || connecting)
            }
        }
    }

    private func signIn() {
        guard !username.isEmpty, !password.isEmpty, !connecting else { return }
        connecting = true
        Task {
            defer { connecting = false }
            guard model.pendingPasswordLogin == pending else { return }
            await model.signIn(username: username, password: password)
            password = ""
        }
    }
}

/// Connection recipes, mirroring the shapes that actually work.
struct ConnectHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                recipe(
                    "Same Mac",
                    "Run `hermes serve` on this Mac, then paste the dashboard URL it prints (it contains ?token=…). The token changes on every backend restart.")
                recipe(
                    "iPhone/iPad → Mac over Tailscale",
                    "Run `tailscale serve` on the Mac to proxy the Hermes port — it forwards from loopback on the host, so token mode keeps working. Then connect to the Mac's tailnet name.")
                recipe(
                    "SSH tunnel",
                    "From a machine that can reach the Mac: `ssh -L 9119:127.0.0.1:9119 you@mac`, then connect to localhost:9119 with the token.")
                recipe(
                    "Why can't I reach a remote server directly?",
                    "A backend bound to 127.0.0.1 refuses non-local peers. Either use a tunnel that presents a loopback peer, or run the backend with a non-loopback bind — that enables gated mode, and Mercury Chat signs in with a username & password when the server has one configured.")
            }
            .navigationTitle("How do I connect?")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 440, minHeight: 380)
        #endif
    }

    private func recipe(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(.init(body)).font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}
