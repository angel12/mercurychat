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
        guard let shareInbox, isConnected, !sharesDeferred, navigation.shareOffer == nil,
            !liveWindows.contains(where: { $0.shareOffer != nil })
        else { return }
        let onItsWay = liveWindows.compactMap { window in
            window.route == window.incomingShare?.route ? window.incomingShare?.share.id : nil
        }
        guard let offer = shareInbox.pending().first(where: {
            !placedShares.contains($0.id) && !onItsWay.contains($0.id)
        }) else { return }
        // The chat it was meant for was left before it opened.
        for window in liveWindows where window.incomingShare?.share.id == offer.id { window.incomingShare = nil }
        navigation.shareOffer = offer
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
        shareInbox?.remove(share)
        offerShare(in: navigation)
    }

    /// The chat was chosen: open it. Its view then calls `deliverShare`.
    func sendShare(to route: Route, in navigation: WindowNavigation) {
        guard let share = navigation.shareOffer else { return }
        navigation.shareOffer = nil
        navigation.incomingShare = IncomingShare(share: share, route: route)
        navigation.route = route
    }

    /// Put the window's share in its chat's composer, for the user to send.
    /// Called once the chat has opened and brought back its own draft.
    func deliverShare(to chat: ChatController, in navigation: WindowNavigation) async {
        guard let incoming = navigation.incomingShare, let shareInbox, !chat.isInvalidated else { return }
        navigation.incomingShare = nil
        guard incoming.route == navigation.route else { return }
        let share = incoming.share
        placedShares.insert(share.id)
        guard await chat.takeShare(share, files: shareInbox.urls(of: share)) else {
            placedShares.remove(share.id)
            sharesDeferred = true
            return
        }
        // The inbox has the only copy until the draft is saved.
        saveDrafts { saved in
            if saved { shareInbox.remove(share) }
        }
        offerShare(in: navigation)
    }
}

extension ChatController {
    /// False, with the reason shown, when its files don't fit: none are taken.
    func takeShare(_ share: ShareInbox.Share, files: [URL]) async -> Bool {
        let attachments = attachments
        attachments.beginBatch()
        guard files.count <= attachments.availableSlots else {
            attachments.error =
                "Up to \(ComposerAttachments.maxAttachments) attachments per message. What you shared is waiting: send or remove some, then open Mercury Chat again."
            return false
        }
        if !share.text.isEmpty {
            let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            composerText = typed.isEmpty ? share.text : composerText + "\n" + share.text
        }
        attachments.reserveSlots(files.count)
        for file in files { await attachments.addReserved(contentsOf: file) }
        return true
    }
}
