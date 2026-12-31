import Foundation

/// Something another app shared, on its way to the chat a window is opening.
struct IncomingShare: Equatable {
    var share: ShareInbox.Share
    /// Only this chat takes it: the user may move on before it has opened.
    var route: AppModel.Route
}

extension AppModel {
    /// Ask in this window which chat gets the oldest waiting share.
    func offerShare(in navigation: WindowNavigation) {
        guard let shareInbox, isConnected, !isLocked, !sharesDeferred, navigation.shareOffer == nil,
            !liveWindows.contains(where: { $0.shareOffer != nil }),
            // One still going to its chat comes first: another choice here
            // would take the user away from it.
            arrivingShares.isEmpty, navigation.incomingShare == nil || navigation.incomingShare?.route != navigation.route
        else { return }
        let onItsWay = liveWindows.compactMap { window in
            window.route == window.incomingShare?.route ? window.incomingShare?.share.id : nil
        }
        guard let offer = shareInbox.pending().first(where: {
            placedShares[$0.id] == nil && !onItsWay.contains($0.id)
        }) else { return }
        // The chat it was meant for was left before it opened.
        for window in liveWindows where window.incomingShare?.share.id == offer.id { window.incomingShare = nil }
        navigation.shareOffer = offer
    }

    /// Another app just shared something; the window on screen asks about it.
    func shareArrived() {
        sharesDeferred = false
        shareArrivals += 1
    }

    /// Not now: ask again the next time the app is opened.
    func deferShares(in navigation: WindowNavigation) {
        guard navigation.shareOffer != nil else { return }
        navigation.shareOffer = nil
        sharesDeferred = true
    }

    func discardShare(in navigation: WindowNavigation) {
        guard let share = navigation.shareOffer else { return }
        navigation.shareOffer = nil
        shareInbox?.remove(share.id)
        offerShare(in: navigation)
    }

    /// The chat was chosen: open it. Its view then calls `deliverShare`.
    func sendShare(to route: Route, in navigation: WindowNavigation) {
        guard let share = navigation.shareOffer else { return }
        navigation.shareOffer = nil
        navigation.incomingShare = IncomingShare(share: share, route: route)
        navigation.route = route
    }

    /// The user left the chosen chat before it had opened: ask again.
    func routeChanged(in navigation: WindowNavigation) {
        guard let incoming = navigation.incomingShare, incoming.route != navigation.route else { return }
        navigation.incomingShare = nil
        offerShare(in: navigation)
    }

    /// Put the window's share in its chat's composer, for the user to send.
    /// Called once the chat has opened and brought back its own draft.
    func deliverShare(to chat: ChatController, in navigation: WindowNavigation) async {
        guard let incoming = navigation.incomingShare, let shareInbox, !chat.isInvalidated else { return }
        navigation.incomingShare = nil
        guard incoming.route == navigation.route else { return }
        let share = incoming.share
        arrivingShares.insert(share.id)
        let taken = await chat.takeShare(share, files: shareInbox.urls(of: share))
        arrivingShares.remove(share.id)
        guard taken else {
            // Its composer says why. One closed meanwhile can't: ask again.
            if chat.isInvalidated { offerShare(in: navigation) } else { sharesDeferred = true }
            return
        }
        placedShares[share.id] = chat.draftID
        saveDrafts()
        offerShare(in: navigation)
    }
}

extension ChatController {
    /// All of it at once, when its files are ready. False, with nothing taken
    /// and the reason shown, when they don't fit or none could be read, and
    /// when the chat was closed meanwhile: its draft is already on its way.
    func takeShare(_ share: ShareInbox.Share, files: [URL]) async -> Bool {
        attachments.beginBatch()
        guard files.count <= attachments.availableSlots else {
            attachments.error =
                "Up to \(ComposerAttachments.maxAttachments) attachments per message. What you shared is waiting: send or remove some, then open Mercury Chat again."
            return false
        }
        // Holds Send until they're in.
        attachments.reserveSlots(files.count)
        defer { for _ in files { attachments.endPreparation() } }
        let ready = ComposerAttachments()
        ready.reserveSlots(files.count)
        for file in files { await ready.addReserved(contentsOf: file) }
        guard !isInvalidated else { return false }
        guard !ready.items.isEmpty || !share.text.isEmpty else {
            attachments.error = ready.error
            return false
        }
        attachments.take(from: ready)
        if !share.text.isEmpty {
            let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            composerText = typed.isEmpty ? share.text : composerText + "\n" + share.text
        }
        return true
    }
}
