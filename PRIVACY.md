# Privacy Policy for Mercury Chat

**Last updated:** December 31, 2026

Mercury Chat is a client app for [Hermes Agent](https://github.com/NousResearch/hermes-agent). It connects to the Hermes Agent server you choose. You do not need a Mercury Chat account. The developer operates the optional Mercury Push relay described below.

This policy explains what Mercury Chat stores, what it sends, and where it sends it.

## The short version

- If you turn on push notifications, the developer's push relay receives a device token, a pairing record for each profile you pair (labelled with the profile's name and your server's hostname), the IP addresses of your device and your server, and notifications in transit, whose commands and replies it can't read, and updates to Live Activities, which say whether your agent is working (see below); nothing else is transmitted to the developer.
- Mercury Chat contains **no** analytics, advertising, tracking, or crash-reporting services, and no
  third-party SDKs of any kind.
- Your messages go to your Hermes server. Voice features may contact speech providers directly. Loading a remote image in a message contacts the image host.
- Mercury Chat saves credentials in the device Keychain and server addresses in app preferences. Messages you haven't sent yet are saved on your device.

## Information stored on your device

Mercury Chat stores the following information on your device.

| What | Where | Why |
|---|---|---|
| Addresses of servers you have connected to | App preferences (`UserDefaults`) | So the connect screen can list them and reconnect on launch |
| The most recently used server | App preferences | To reconnect automatically when you reopen the app |
| Servers you explicitly allowed over plaintext HTTP | App preferences | So Mercury Chat does not re-prompt for a warning you already accepted |
| Access tokens, passwords, and OAuth credentials for those servers | Device Keychain | To authenticate to your server without asking every time |
| Push notification choices and the profile and device ID for any pending removal | App preferences (`pushSettings`) | To remember notification settings and retry failed removals |
| The server, profile and session ID of each chat with a Live Activity, and of the last ten that ended | App preferences (`agentActivities`) | To update it, and to open the right chat when you tap it. Deleted when you disconnect from the server or remove it |
| Whether App Lock is on, and how soon it locks | App preferences | So the lock is still on when you reopen the app |
| Messages you haven't sent yet, with their attached files and quoted reply | The app's own storage, not included in device backups | So a draft is still there when you reopen the app. Deleted when you send or clear it, delete its chat in Mercury Chat, or remove the server |
| Text, links and files you share to Mercury Chat from another app | A folder shared by Mercury Chat and its share extension, not included in device backups | So you can choose a chat for them when you open the app. Moved into the message you're writing once you choose, or deleted when you choose Delete |
| The push installation ID and secret, a pairing record for each paired profile, and the key that decrypts its notifications | Device Keychain | To authenticate to the Mercury Push relay, manage pairings with your server and show commands and replies in notifications |

Keychain items are written with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: they are
available only after the device has been unlocked once, and they are **not** synchronized to iCloud
Keychain or to your other devices.

Conversation transcripts are held in memory while the app is running and are re-fetched from your
server when you resume a session. Mercury Chat does not maintain its own separate on-device archive of
your conversations.

App Lock (optional, off until you turn it on) asks for Face ID, Touch ID, Optic ID, your device passcode or your Mac password before showing the app. Your device does the check: Mercury Chat learns only whether it succeeded, and never receives your biometric data, passcode or password. The lock covers the app's screen. Notifications, calls and Live Activities outside the app still show what they normally do.

Removing a saved server from the connect screen deletes its stored credentials from the Keychain and
its address from app preferences, along with the drafts you left there. Deleting the app removes its app preferences, but Keychain items
(saved credentials and push pairing records) can remain on the device afterward. To remove them, turn notifications off, wait for any pending removals to finish, then forget each server before deleting the app.

## Information sent to your Hermes Agent server

When you use Mercury Chat, your Hermes Agent server receives the following information.

- The prompts and messages you type.
- Images, files and clips you attach to a message (chosen from your photo library or files, pasted,
  dragged in, or shared from another app). Mercury Chat resizes large images before sending. Until
  you send the message, they stay on your device as described above.
- Authentication credentials (a token, a username and password, or an OAuth authorization result).
- Session, profile, and project selections, and control actions such as interrupting, renaming,
  branching, or deleting a session.
- Responses to prompts your server raises, including tool-approval decisions and any values you
  supply to administrator-password or secret requests.
- On a Mac, about once a minute: how long ago the keyboard or pointer was last used in any app (not
  what was typed or where), and whether Mercury Chat is the active app. Your server uses this to tell
  whether you are at your computer.

That server is operated by you or by whoever you obtained it from. **Mercury Chat does not control what
happens to data once it reaches your server.** Hermes Agent may in turn send your conversation
content to model providers or other services according to how you have configured it. Those
services' handling of your data is governed by their own terms and privacy policies, not by this
one.

During OAuth sign-in, Mercury Chat also contacts the authorization endpoint advertised by your server.

## Voice (optional)

When you use voice input, Mercury Chat uses your microphone to capture speech. For transcription, it sends microphone audio. To read a response aloud, it sends the text to be spoken and receives synthesized audio.

Your Hermes profile settings determine the route for each feature. In relay mode, Mercury Chat sends the audio or text to your Hermes server, which may process it locally or forward it to a speech provider. In direct mode, your device sends audio to the configured transcription provider or text to the configured speech synthesis provider. When you send a transcribed message, the transcript goes to your Hermes server. A voice message you record in a chat goes to your Hermes server twice: once to be turned into text there, which may forward it to a speech provider, and as an attachment when you send it. Your server keeps the attachment, and an unsent recording is saved with your draft on your device. Check your profile settings and the providers’ privacy policies before using voice.

## Remote images in messages

Mercury Chat waits for you to choose “Load image” before fetching a remote image in a message. The button shows the image host. If you load the image, that host can see your IP address and the requested path and query parameters, which may contain identifiers. The request may also follow redirects to other hosts.

## Push notifications (optional)

Push notifications are off until you turn them on in **Notifications**. When they're on:

- Your device's Apple push token is sent to the Mercury Push relay at `mpns.angelsolutionsnm.com`, which is operated by the developer; the relay gives the app an installation ID and secret. For each profile you turn on, your Hermes server pairs with the relay under a label made of the profile's name and the server's hostname (for example `coder@my-mac`). Your Hermes server keeps a matching record and sends notifications through the relay.
- The relay sees the IP addresses of your device and of your Hermes server when they connect to it, and uses them for rate limiting.
- Notifications carry short generic text (for example "Needs your approval" or "Response ready"), a session title or cron job name, and identifiers the app uses to open the right session. The relay passes them to Apple for delivery as they arrive and doesn't store them. If **Show commands and replies** is on (it is by default), an approval also carries its command and session title, and a finished reply carries its first few hundred characters. Your Hermes server encrypts these with a key that only it and your device hold, so neither the relay nor Apple can read them. Your device decrypts them to show the notification. Turn the switch off in **Notifications** and your server stops adding them.
- Live Activities show a turn you start on your iPhone's Lock Screen and in the Dynamic Island. Mercury Chat draws them on your device. When notifications are on, your Hermes server can also keep them up to date while the app is closed. For that, Mercury Chat gives your server the activity's own Apple push token, and your server sends it to the relay with each update, which the relay passes to Apple. These updates can't be encrypted, so the relay and Apple can read them. An update says whether Hermes is working, needs approval, needs an answer, has finished, has failed or was stopped, and when the turn began. Together with when updates arrive, that shows when your agent is at work. An update never contains a chat title, message, command, file name or reply, and doesn't name the chat; as with notifications, the relay knows which pairing sent it. The relay stores neither the token nor the updates. Your server deletes the token when the turn ends, and after 12 hours at most while Hermes is running. **Show chat titles** is off by default: titles stay on your device, but anyone who can see your Lock Screen can read them. Turn Live Activities off in **Notifications**.
- The installation ID, its secret, and the pairing records are stored in the device Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synchronized).
- Turning notifications off requests removal of each pairing. If the server cannot confirm removal, notifications may still arrive. Mercury shows pending removals in notification settings and retries when it reconnects. You can also retry there manually. The relay deletes installations that have no pairings, and ones idle for 90 days.

## Hermes Gadgets (Bluetooth, optional)

If you add a gadget, Mercury Chat talks to it over Bluetooth only. Wi-Fi network names and passwords go to the gadget and nowhere else, and Mercury Chat doesn't keep the passwords. The Hermes address you enter is sent to the gadget, and Mercury Chat uses it only to carry that gadget's connection, as described below. It remembers each gadget's name and ID on this device.

When a gadget can't reach Hermes over its own Wi-Fi, Mercury Chat can carry its connection: it connects to the Hermes address the gadget is set up with, and nowhere else, and passes the gadget's messages through, including microphone audio, without keeping them.

## Network and transport

Mercury Chat requests **Local Network** access on iOS and visionOS so it can reach a Hermes Agent server
running on your Mac or elsewhere on your LAN. It uses this permission for no other purpose — it does
not scan, enumerate, or catalog devices on your network.

Mercury Chat uses HTTPS wherever the address you supply is HTTPS. If you enter a plaintext `http://`
address for a host that is not a loopback address, Mercury Chat warns you that your credentials and
message content would cross the network unencrypted and requires an explicit override before
connecting. Whether your connection is encrypted is determined by the address you choose.

On macOS, signing in with OAuth briefly opens a listener on a loopback address (`127.0.0.1`) to
receive the authorization redirect, as described in RFC 8252. It accepts only that redirect and
closes immediately afterward.

## What Mercury Chat does not do

- No analytics or usage telemetry of any kind.
- No advertising, advertising identifiers, or tracking across apps or websites.
- No third-party crash-reporting or attribution SDKs.
- No sale of personal information.
- No user accounts, registration, or user profiles with the developer.

Mercury Chat does not collect data as defined by Apple's App Tracking Transparency framework and does not
present a tracking prompt.

## Children

Mercury Chat is a developer tool and is not directed to children under 13 (or the equivalent minimum age
in your jurisdiction). The developer does not knowingly collect personal information from children.

## Your rights

For questions about data held by the Mercury Push relay, contact the developer below. To remove push pairings, turn notifications off and check for pending removals before forgetting your server. Deleting the app alone can leave Keychain items behind. For data held by your Hermes server or a speech provider, contact the operator of that service.

## Changes to this policy

If this policy changes, the updated version will be posted at this address with a revised "Last
updated" date. Material changes will be noted in the app's release notes.

## Contact

Questions about this policy can be sent to <spencermcguire@gmail.com>.
