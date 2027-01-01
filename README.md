# Mercury Chat

[![MercuryCore Tests](https://github.com/angel12/mercurychat/actions/workflows/mercurycore-tests.yml/badge.svg)](https://github.com/angel12/mercurychat/actions/workflows/mercurycore-tests.yml)
[![App Tests](https://github.com/angel12/mercurychat/actions/workflows/app-tests.yml/badge.svg)](https://github.com/angel12/mercurychat/actions/workflows/app-tests.yml)

A native SwiftUI client for [Hermes Agent](https://github.com/NousResearch/hermes-agent) on iOS 17+, macOS 14+, and visionOS 2+. Mercury Chat speaks the same protocol as the official Hermes Desktop app: the `hermes serve` backend's JSON-RPC 2.0 WebSocket gateway at `/api/ws` plus its `/api/*` REST surface.

"Mercury Chat" is the App Store / user-facing name (bundle ID `com.spencermcguire.mercurychat`); the repo, Xcode targets, and `MercuryCore` package keep the short internal name "Mercury".

Requires desktop contract **7** or newer (`AppModel.contractRequirement`; the backend reports `desktop_contract`). Since contract 7, blocking prompts are server→client requests, and each socket advertises `client.capabilities {server_requests: true}` to receive them. An older backend gets a notice, and its prompts won't appear.

Mercury Chat has no backend of its own — see [PRIVACY.md](PRIVACY.md) for what the app stores and where it sends it. The same policy is published at <https://angel12.github.io/mercurychat/>.

## Architecture

```
Mercury.xcodeproj              — Mercury (iPhone/iPad/Mac/Vision), MercuryWidgets (iOS Live Activities),
                                 and MercuryTests (headless macOS tests)
MercuryTests/                  — app-layer tests (AppModel glue); Xcode target only, not part
                                 of `swift test` — run with:
                                 xcodebuild test -scheme MercuryTests -destination 'platform=macOS'
Packages/MercuryCore/
  Sources/ChatCore/            — platform-free transcript reducer
    TranscriptStore            — @MainActor @Observable; events + hydration → ordered items
    TranscriptItem             — user / assistant (markdown+reasoning) / tool row / notice
    BotChatPolicy+Composer     — the canonical Bot Chat's /new, /reset, /compact rule
  Sources/GadgetCore/          — Bluetooth console, provisioning and relay protocols
  Tests/GadgetCoreTests/       — protocol fixtures and relay fakes shared with MercuryTests
  Tests/ChatCoreTests/         — transcript reducer + hydration, attachment markers + uploads,
                                 Bot Chat composer rule
```

The protocol layer is **MercuryKit** ([angel12/mercurykit](https://github.com/angel12/mercurykit)), the Swift client for Hermes shared with Mercury Voice: endpoints, credentials and Keychain storage, authentication (including native PKCE), the JSON-RPC gateway and its supervisor, REST, session and Bot Mode RPCs, and the wire models. It is pinned exactly to `0.26.0` in two places that must move together: `Packages/MercuryCore/Package.swift` (for ChatCore) and `project.yml` (for the app and `MercuryTests`). Its own tests run in its repository. Chat keeps app UI and composer rules, such as `BotChatPolicy.isCompactCommand`.

Saved credentials live in the Keychain under the service `com.mercury.tokens` (`AppModel.keychainService`). Keep that string: it predates the rename to Mercury Chat, and changing it strands every saved sign-in.

## CI

GitHub Actions tests PRs targeting `main`, pushes to `main`, and manual dispatches on GitHub-hosted **macOS** runners (`macos-26`) — the tests exercise Network.framework and the Keychain, so they cannot build on Linux runners. Each workflow cancels an in-progress run for the same ref when a newer one starts.

- Each workflow's path filters skip changes that cannot affect it. A test that starts reading a file elsewhere in the repo needs that file added to the filters.
- A push to `main` skips the tests when its PR already passed them with identical files (`scripts/ci-needs-tests.sh`). Manual dispatch always runs everything.

- `.github/workflows/mercurycore-tests.yml` — the MercuryCore suite (`swift test --package-path Packages/MercuryCore`).
- `.github/workflows/app-tests.yml` — the app-layer `MercuryTests` bundle, driven by `xcodebuild` because `swift test` cannot see an Xcode target. Before running tests, `scripts/check-app-tests.py` checks every Swift file under `MercuryTests/` against the target’s Sources phase, including nested folders. Regenerate the committed project with XcodeGen after adding or removing files. A second job builds the app for the iOS Simulator, arm64 only.
- `.github/workflows/pages.yml` — not a test job: on a push to `main` that touches the policy page, it publishes only `docs/index.html` (the privacy policy) and its icon to GitHub Pages at <https://angel12.github.io/mercurychat/>.

Both test workflows fetch MercuryKit from GitHub.

## Two-ID session model

`session_id` is the **runtime** id (8 hex chars, recycled on backend restart) used for `prompt.submit`/`session.interrupt` and event filtering. `stored_session_id` (aka `session_key`) is the **durable** DB id used for `session.resume` and REST hydration. After every reconnect, re-resume by stored id; re-anchor the stored id from the resume result's `resumed`/`session_key`.

## Deviations from the desktop app / spec notes

- Blocking prompts (approval, clarify, sudo, secret) arrive as contract-7 server requests and are answered with `request.answer`: `{choice}`, `{answer}` and `{value}` results. Batch clarify locks each answer with `clarify.lock`. A late answer returns `{"status":"expired"}`, which leaves a transcript notice. A reconnect restores open prompts from `open_requests`.
- Scheduled-job approvals (hermes v1.1.0+) show the job, or each change to it. A card with several jobs lists them with switches, and an allow keeps only the ones left on.
- Command approvals show what Hermes says about them, worded as Desktop does: where the command runs and what it can reach (nothing for the agent's own machine), the change for a guarded file write, whom a connector call reaches, and why it asked. Lines in these diffs that start with `---` or `+++` are changes, as Hermes sends no file headers.
- Paid videos (Hermes after v1.1.2) ask before they start and show the price: allow it once, or deny (MercuryKit 0.22.0).
- Stop also pauses the chat's running goal on a session authority: it always sends `hold_queue`, true only when messages are queued.
- All Servers (the Server menu, and the sidebar once there are two) lists every saved server with its five latest chats (`Mercury/ServerList.swift`). Only one server has the live connection. The others are read over REST with their saved sign-ins when the page opens or is pulled to refresh. A server on unencrypted HTTP you haven't agreed to isn't contacted. Opening a chat on another server switches to it the way a tapped notification does, and asks first if that would lose work. A server's ⋯ menu renames it or removes it from this device. The name shows wherever Chat names the server, but sign-in and unencrypted-connection prompts show the address.
- Forgetting a server also ends its browser sign-in on the gateway (`/auth/native/logout`, hermes v1.1.0+), if the gateway can be reached.
- Requests Chat doesn't answer (`vault.*`, `terminal.read`, `tour`, `display.install.sudo`, …) are left open for another attached client, such as Hermes Desktop. If Chat is the only client, the agent waits out that request's deadline.
- Connection operations (`connection.request`: MCP installs, connector sign-ins, catalog plugins and skills) can only be skipped from Chat, which lets the agent continue without them.
- Subagent activity (`subagent.start/tool/complete` on the parent session) is flattened to labeled tool rows in v1, not rendered as a nested spawn tree.
- Slash commands run the way Desktop runs them (MercuryKit 0.7.0, hermes v0.23): `complete.slash` suggestions above the composer, then `slash.exec` with a `command.dispatch` fallback. Output shows as a monospaced note, a skill's bubble shows the invocation rather than its expanded body, and `/undo` returns its draft to the composer. Attachments and a quoted reply go with the prompt a command sends (a skill, `/goal`, `/plan`). On a session authority (hermes v1.0.7 or later) `/btw`, `/review`, `/refine` and your own commands that stand for the last two take them too (MercuryKit 0.21.1). The server gives `/btw` the text of a file that fits in the message; it can't open any other file there, such as a Word document. Any other command leaves them in the composer, and one that would act without them or leave the chat (`/steer`, `/bg`, `/loop`, `/new`) isn't run. `/queue` with files sends its text as an ordinary prompt. Chat handles `/new` and `/reset` itself, as the server's slash worker can't start a session over this socket. A session authority refuses the commands that act on the client or the chat's history, so there Chat runs the useful ones itself (MercuryKit 0.23.0): `/undo [N]` takes back your newest messages and returns the oldest of them to the composer (files the agent changed stay), `/retry` takes back your last message and sends it again (not one with files, which it leaves alone), `/stop` also ends the chat's background processes and subagents, and `/steer`, `/queue` and `/compress` work as in Desktop. The others (`/skin`, `/branch`, …) aren't suggested, and typing one shows Hermes's hint for what to use instead. `/btw` asks a side question through `prompt.btw`, and bare `/model` or `/reasoning` open Session Settings.
- Leaving a chat keeps its session open until what you sent has gone out, uploads included. If it fails, it waits for the next chat opened on that session (or, for a new chat's first message, the next new chat in that folder), until you disconnect: a message or command shows as not delivered, with its files, to retry or to delete from its menu. A draft (text, files and a quoted reply) waits for the same chat too, even after you quit or switch servers: `DraftStore` saves it in Application Support as you type, until you send it, clear it, delete its chat or forget the server.
- Session Settings (the model chip or the ⋯ menu) changes the chat's model (session-scoped: the profile default stays), reasoning effort and YOLO, and the profile's approval mode.
- On a v0.23 gateway listener (the Webapp, reached with Nous sign-in over the native PKCE flow), every socket speaks the canonical `hermes-gateway-v1` protocol. Mercury adopts it per socket when `gateway.ready` says `session_authority: true` (MercuryKit 0.9.0): sends carry a stable `submission_id`, approvals and single clarifies arrive as `approval.request` / `clarify.request` events answered by `prompt_id`, and the chat's shared queue shows above the composer with the owner's Steer now, Edit and Remove for each row (prompts other apps queued included). A prompt waiting in the queue shows there, not in the transcript, until its turn starts.
- A bot's Routines (its row's menu, or ⋯ in its chat) can be run now, stopped, created and edited, with past runs that open as chats. This uses the dashboard's `/api/cron` routes; on a server without them the sheet only lists, pauses and deletes. Schedule times are the server's (or the routine's pinned zone), not the phone's. Running a paused routine turns its schedule back on, so Chat asks first.
- One gateway owns each chat (hermes v0.22+). A message sent while another app, bot or cron holds the turn joins that owner's queue and runs after it: Chat marks it queued and says why. An unconfirmed forward (`SESSION_OWNER_UNCONFIRMED`) may already be queued, so it offers no retry. On the dashboard socket (`hermes serve`) the queue isn't visible; it is on a gateway listener (above).
- A message sent from another device shows in an open chat when its turn starts (hermes v1.1.1+, `user_text` on `message.start`), not only after a reload. A steer another device sends into a running turn, and a prompt the frame leaves out (a very long text, a voice note from a messaging app), still need a reload.
- Reply (long-press or right-click a message, hermes v1.0.8+) quotes one line of it to the agent (`reply_to`). A reply sent while a turn runs is queued, never steered in. Another device's reply shows its quote when its turn ends, as `message.start` leaves it out. On an older server the message goes without the quote, and the chat says so.
- After a turn, Hermes can suggest your next message (`prompt.suggestion`, on a session-authority gateway). It shows dimmed in the empty composer; its button, or Tab or → on a Mac, fills it in to edit or send. Hermes makes one extra model request per suggestion; `display.prompt_suggestions: false` on the server turns them off.
- One socket per connection; profile scoping via the `profile` param (no per-profile socket pooling).
- Voice messages (`Mercury/VoiceMessageRecorder.swift`): the microphone button in an empty composer, or its + menu, records up to 15 minutes. The recording lands in the tray as an audio clip, and the server's `/api/audio/transcribe` puts its words in the message field to check before sending. Both are sent: Hermes tells a model that can't take audio only where the file is, so without the words it would have nothing to answer. If transcription fails, the recording can still be sent. Recording stops, and is kept, when the app leaves the screen (on a Mac: is hidden) or locks, a call comes in, a voice conversation or clip starts, or the chat closes. `VoiceMessageRecorder.Turn` hands the microphone over: whatever needs the audio session next, or drops the chat, awaits its `end()`.
- Voice supports new and resumed conversations. Speech recognition and synthesis use the server relay or configured providers as described in [the privacy policy](PRIVACY.md).
- iOS push notifications via Mercury Push (angel12/mercury-push). The Hermes plugin must be enabled in each profile. Each server can limit notifications to "Only this device's" sessions (mercury-push 0.2.0+): sessions created or messaged from this device are claimed for it, and claims are best effort. "This device's, and others when I'm away" (mercury-push `4c77db2`+) adds the other sessions while no computer is in use: Hermes Desktop, its Webapp, or Mercury Chat on a Mac, which reports how long the Mac has been idle and counts only while it is the active app. This needs Hermes 1.0.1 or later; an older one can't tell, so the other sessions always notify. With mercury-push 0.3.0+, an approval's notification shows its command and a finished reply's shows how it starts, both encrypted for the device (AES-256-GCM, one key per pairing) and decrypted by the `MercuryNotifications` extension. Approve once, Deny and Reply work from the notification and need the phone unlocked. Approve is offered only when the whole command is shown.
- A turn sent from an iPhone or iPad shows as a Live Activity once it has run 4 seconds, or as soon as the app is left (`Mercury/AgentActivity`, `MercuryWidgets/AgentLiveActivityWidget`): working, needs approval, needs an answer, then how it ended. At most three show, one per chat, and none for the chat in the voice conversation, which has its own. While Mercury runs it updates them itself, good for 2 minutes at a time. With mercury-push 0.4.0+ and a relay that supports it, the plugin gets each activity's push token and keeps it right while Mercury is suspended, good for 20 minutes at a time. After that an activity says "Out of date". The plugin can't see connection cards, so while one waits a pushed activity says "Working". These pushes can't be encrypted, so they carry only the state and when the turn began. Titles come from the app and are off by default: they would show on the Lock Screen, even while an app lock is on.

## Connection recipes

- **Remote (recommended):** the gateway's Webapp on port 9120 behind Tailscale Serve or a Cloudflare Tunnel, with Nous sign-in. Follow steps 1 to 4 of the [Hermes Mobile guide](https://github.com/NousResearch/hermes-agent/blob/main/apps/docs/content/en/user-guide/mobile.md), then connect to the `https://` address with no port.
- **Same Mac (token mode):** start `hermes serve` with `HERMES_DASHBOARD_SESSION_TOKEN` set to a token you choose, then connect to `http://127.0.0.1:9119/?token=<token>` (the token is lifted automatically). Without the variable the token is random and never shown: the link Hermes prints is a one-use browser link, which can't sign Mercury in.
- **Tailscale:** `tailscale serve` on the Mac presents a loopback peer, so token mode works across devices.
- **SSH tunnel:** `ssh -L 9119:127.0.0.1:9119 user@mac` then connect to `localhost:9119` with the token.
- **Gated server (non-loopback bind):** username/password or PKCE sign-in; WS dials mint a single-use 30 s ticket per attempt.

## Manual verification checklist

Live checks below were run against `hermes serve` 0.20.0 in token mode on 2026-08-11 unless noted. The client has since adopted newer `hermes serve` surfaces and now requires desktop contract 7; changes not re-verified live below are covered by the automated suites.

### Milestone 1 — MercuryKit port

*(Historical. The embedded kit has since moved to the shared [MercuryKit](https://github.com/angel12/mercurykit) package; see #27, Phase 2.5.)*
- [x] `swift test` green — now enforced by CI on every PR (historical count at Milestone 1: 199 tests — 110 MercuryKitTests + 89 ChatCoreTests: endpoint parsing, credentials/cookie extraction, payload wrappers, PKCE vectors + live loopback-listener round trips, real-socket networking against loopback HTTP/WebSocket test servers, transcript reducer + hydration, attachment markers + upload sequencing).
- [x] App-layer suite (`MercuryTests` Xcode target, AppModel glue) green — enforced by CI on every PR (historical count at Milestone 1: 51 tests). Not run by `swift test`; run it locally with `xcodebuild test -scheme MercuryTests -destination 'platform=macOS'`.

### Milestone 2 — connect + browse
- [x] Token-mode connect (pasted dashboard URL auto-lifts `?token=`), auto-reconnect on relaunch from Keychain.
- [x] Both HTTP probe (`/api/profiles/active`) and WS dial succeed before a connection saves.
- [x] Sessions/profiles/projects listed (camelCase `projects.tree` shape); `-32601` fallback code path in place (not exercisable against this backend).
- [x] iOS simulator + macOS verified interactively; visionOS renders the connect flow.

### Milestone 3 — chat v1
- [x] Create → prompt → stream → tool row (collapse to summary+duration) → complete; end-of-turn on `session.info.running == false`; session auto-title.
- [x] Approval card: allow-once and deny both exercised; four-choice derivation.
- [x] Resume with REST hydration; tool rows and reply ordering preserved.
- [x] Contract-7 prompts triggered live on 2026-09-23 against `hermes serve` 0.21.4 (#27, M2): clarify answered through `clarify.lock`; approval Allow Once ran the command; sudo Decline let the agent continue; an unanswered approval timed out and its card cleared.
- [ ] Not triggered live: the secret sheet (the agent has no tool that requests one) and the connection card (the agent installed an MCP server through the terminal instead). Both are unit-tested.
- [ ] Known gap: a request answered from another client gets no `request.cancel` from upstream, so its card stays until the turn ends. An answer from it then comes back expired, with a notice.
- [ ] With a chat open on the phone, a message sent into it from Desktop appears above its reply, once, and stays once after reopening the chat.
- [x] New Bot quick path live on 2026-09-23 against `hermes serve` 0.21.4 (#27 Phase 3): created "M3 Check" (id `m3-check`) from the simulator. On disk: the composed SOUL, the "Title — Description" profile description, the look's title and `created`, shared auth, and the inherited model. The Bot Chat opened and the bot introduced itself once. The test profile was then deleted.
- [x] Advanced bot editor live on 2026-09-23 against `hermes serve` 0.21.4 (#27 Phase 3), on a CLI-created test profile: a SOUL edit reached `SOUL.md`, turning off a skill wrote `skills.disabled`, and a model pick pinned `model.default`. Each change round-tripped when the screen reopened, and nothing else was sent. The test profiles were then deleted.
- [ ] Not exercised live: the expensive-model confirmation (the chosen model wasn't guarded) and MCP toggles (no servers configured). Both are unit-tested.
- [ ] Toolsets are read-only while hermes reports every one disabled. That happens whenever a named profile exists: `profiles.describe` swallows an unscoped-secret error on the multiplexing gateway. Editing from that state would strip the bot's real toolsets.

### Milestones 4–6 — polish + resilience
- [x] macOS split view, sidebar selection → resume, rename/pin/delete context menus, workspace `+` buttons, keyboard shortcuts.
- [x] Kill backend mid-turn → banner + backoff → restart → auto re-resume by stored id with context intact (verified with a follow-up turn).
- [x] Revoked token → terminal auth-expired (no retry storm), connect screen with "paste a fresh dashboard URL" message.
- [x] 4403 Host/Origin guard mapped to a terminal, explanatory disconnect.
- [x] Contract-drift notice (v5 server vs v6 build) as a transient, hit-transparent toast. *(Since #27 M2 it warns only below the required contract 7.)*
- [x] PKCE against a real OAuth provider — native `native_pkce` sign-in exercised end to end (loopback listener → code exchange → authenticated WS dial) on 2026-08-20.
- [ ] iOS 10-minute background → foreground poke-reconnect (wired via scenePhase; not soak-tested).

### Sharing from other apps (iOS)
The share extension (`MercuryShare`) saves what's shared into the app group `group.com.spencermcguire.mercurychat`; the app asks for a chat and puts it in the composer, unsent (`Mercury/Share`). A device build needs that group registered to the signing team. In an unsigned build, the share sheet says sharing isn't set up.

- [ ] Share a photo from Photos, a page from Safari, a PDF from Files and selected text. Each time, open the app, choose a chat, and find it in the composer.
- [ ] Choose the chat already open, with something typed in it: what was typed stays above what was shared.
- [ ] "Not Now" asks again the next time the app is opened.

### App Lock
App Lock (`Mercury/Lock`) covers the app's windows and nothing else: connections, drafts, push and calls keep going. `AppLock` decides when, and `LockCovers` covers each scene on iOS and visionOS, and each window, sheet and alert on a Mac. It's in the Server menu, on the connect screen, and in Settings › General on a Mac. Without a device passcode it can't be turned on. If the passcode is removed later, the lock screen says so and offers to turn the lock off and open.

- [ ] Turning it on or off asks for Face ID, Touch ID or the passcode. Cancelling changes nothing.
- [ ] A cold launch is locked from the first frame and asks once. After Cancel the Unlock button stays, and nothing asks again by itself.
- [ ] The app switcher shows the cover with a chat, a sheet, an alert or the keyboard up. Coming back shows no chat before it's unlocked.
- [ ] With "After 1 minute", returning sooner opens straight away and returning later asks. Changing the device's clock makes no difference.
- [ ] A tapped notification, a Voice Shortcut or something shared opens after unlocking, not before. Approve once, Deny and Reply on a notification work while it's locked.
- [ ] A voice conversation keeps going while the app locks and unlocks.
- [ ] iPad: every window is covered, and ⌘N and typing do nothing while locked.
- [ ] Mac: switching to another app locks every window, Settings and sheets included, after the time chosen. Window titles in the Window menu read "Mercury Chat", and ⌘N, ⌘V and Edit menu commands do nothing.
- [ ] VoiceOver reads only the lock screen while it's locked.
- [ ] Remove the device passcode while it's locked: the lock screen explains, and opening turns the lock off.

### Push notifications (iOS)
Push delivery follows the embedded provisioning profile. A development `aps-environment` uses the APNs sandbox even for a Release build. Other values and missing or unreadable profiles use production.

- [ ] Enable notifications, accept the permission, and every profile shows Paired.
- [ ] `hermes mercury-push test` delivers a banner.
- [ ] With the app in the background, an approval arrives as a time-sensitive banner. Tapping it opens the session with its approval card.
- [ ] With the app open on another session, a response banner appears. On the same session, no banner appears.
- [ ] A notification from a second saved server switches servers when tapped.
- [ ] With one profile switched off, events there don't push.
- [ ] Against mercury-push 0.2.0+, Settings shows the Sessions section. Against an older plugin, it says to update the server.
- [ ] With "Only this device's" selected, a session started or messaged from this device pushes here. A session used only from another client (CLI, desktop) does not. Cron and test notifications still arrive.
- [ ] With "This device's, and others when I'm away" selected, a session used only on the computer doesn't push while Mercury Chat is the active app on a Mac, and does after switching to another app or 5 minutes without input.
- [ ] A question from the agent pushes, and doesn't with "Questions and password prompts" switched off.
- [ ] Against mercury-push 0.3.0+, an approval's notification shows its command, and a finished reply's shows its start. This needs a real iPhone: `simctl push` doesn't run the extension.
- [ ] On the lock screen, Approve once, Deny and Reply ask for Face ID first, and work with Mercury closed. Approving twice says the approval isn't waiting any more.
- [ ] A command too long to show offers Deny but not Approve. A 600-character command that does offer Approve can be read to its end in the expanded notification.
- [ ] A finished reply that contains a percent sign, such as "50% done", shows it and can be answered.
- [ ] With "Show commands and replies" off, or iOS "Show Previews" set to Never, no command or reply appears and there are no buttons.
- [ ] Sending a message from another device that is set to "All sessions" moves that session's notifications to that device.

### Live Activities for running turns (iOS)
The simulator shows activities and the app's own updates. Updates while Mercury is suspended need a real iPhone, mercury-push 0.4.0+ and an updated relay.

- [ ] Send a prompt that runs for a minute. After 4 seconds an activity shows "Working" and the time. A reply that takes 2 seconds shows none.
- [ ] Send a prompt and lock the phone at once: the activity is there.
- [ ] An approval shows "Needs approval" and a question "Needs an answer". Answering goes back to "Working".
- [ ] Finishing in front of you takes the activity away. Finishing while the phone is locked shows "Finished", for 5 minutes or until Mercury is opened.
- [ ] Tapping the activity opens its chat: with another chat open, with Mercury closed, and after it finished.
- [ ] A message queued behind the running turn keeps the same activity, and the time starts again.
- [ ] Stop, Disconnect, removing the server and switching off "Show running turns" each take it away.
- [ ] Swiping it away keeps it away for that turn.
- [ ] During a voice conversation only the voice activity shows. Force-quit Mercury with both kinds on screen, and reopen it: the voice activity goes, and the turn's stays only if pushes update it.
- [ ] Without notifications, lock the phone for 3 minutes during a turn: it says "Out of date".
- [ ] Real iPhone: lock it for 10 minutes during a turn. The activity follows approvals and the ending, and each makes one sound at most, from its notification.
- [ ] Real iPhone: force-quit Mercury during a turn. The activity still shows the ending.
- [ ] Real iPhone: against mercury-push 0.3.0, Settings asks for an update and the activity goes out of date when Mercury is suspended.
