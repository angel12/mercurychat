#if os(macOS)
    import AppKit
    import SwiftUI

    /// Covers every window of the app while it's locked: chats, Settings, and
    /// each sheet and alert, which are windows too. A Mac's windows stay on
    /// screen when another app is in front, so leaving starts the time and the
    /// lock falls when it's up, not on return.
    @MainActor
    final class LockCovers {
        private let lock: AppLock
        private var covers: [ObjectIdentifier: MacLockCover] = [:]
        private var keyMonitor: Any?
        /// macOS shows a saved picture of these when it reopens them after a restart.
        private let withoutSnapshots = NSHashTable<NSWindow>.weakObjects()

        init(lock: AppLock) {
            self.lock = lock
            lock.onChange = { [weak self] in self?.update() }
            lock.onAway = { [weak lock] limit in
                Task {
                    try? await Task.sleep(for: limit, clock: .continuous)
                    lock?.checkTime()
                }
            }

            let app = NotificationCenter.default
            observe(NSApplication.didResignActiveNotification, app) { $0.lock.left() }
            observe(NSApplication.didBecomeActiveNotification, app) { $0.active() }
            // Mercury can stay the active app behind these.
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
                observe(name, workspace) { $0.lock.left() }
            }
            for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
                observe(name, workspace) { if NSApp.isActive { $0.active() } }
            }
            // Windows that open while it's locked, before they're drawn.
            for name in [
                NSWindow.willBeginSheetNotification, NSWindow.didBecomeKeyNotification,
                NSWindow.didChangeOcclusionStateNotification, NSApplication.didUpdateNotification,
            ] {
                observe(name, app) { if $0.lock.isLocked { $0.update() } }
            }
        }

        private func observe(
            _ name: Notification.Name, _ center: NotificationCenter,
            _ action: @escaping @MainActor (LockCovers) -> Void
        ) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { action(self) }
                }
            }
        }

        private func active() {
            lock.returned()
            Task { await lock.becameActive() }
        }

        func update() {
            // Before launch has finished there is no app, and no window.
            guard let app = NSApp else { return }
            for window in app.windows { updateSnapshots(of: window) }
            guard lock.isLocked else {
                let open = covers.values
                covers = [:]
                for cover in open { cover.remove() }
                if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                keyMonitor = nil
                return
            }
            covers = covers.filter { $0.value.window != nil }
            for window in app.windows where window.isVisible || window.styleMask.contains(.titled) {
                cover(window)
            }
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                    nonisolated(unsafe) let event = event
                    let passes = MainActor.assumeIsolated { self?.allows(event) ?? true }
                    return passes ? event : nil
                }
            }
        }

        /// Called as soon as a window has content, before it's first drawn.
        func windowOpened(_ window: NSWindow) {
            updateSnapshots(of: window)
            if lock.isLocked { cover(window) }
        }

        private func updateSnapshots(of window: NSWindow) {
            guard lock.isEnabled != withoutSnapshots.contains(window) else { return }
            if lock.isEnabled {
                window.disableSnapshotRestoration()
                withoutSnapshots.add(window)
            } else {
                window.enableSnapshotRestoration()
                withoutSnapshots.remove(window)
            }
        }

        private func cover(_ window: NSWindow) {
            let id = ObjectIdentifier(window)
            if let cover = covers[id], cover.window === window {
                cover.keepInFront()
            } else {
                covers[id] = MacLockCover(window: window, lock: lock)
            }
        }

        /// While locked, keys reach nothing but the Unlock button and what works
        /// on the app and its windows: quit, hide, minimize, close, Settings, New
        /// Window and the next window. Menus and views would otherwise act on the
        /// chat behind the cover.
        private func allows(_ event: NSEvent) -> Bool {
            if event.modifierFlags.contains(.command) {
                let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
                if key == "n" { return event.modifierFlags.contains(.shift) }
                return ["q", "h", "m", "w", ",", "`"].contains(key)
            }
            // VoiceOver's own commands are ⌃⌥ with a key.
            if event.modifierFlags.isSuperset(of: [.control, .option]) { return true }
            if event.type == .keyDown, !event.isARepeat, [36, 76, 49].contains(event.keyCode) {  // Return, Enter, Space
                Task {
                    if lock.unlockProblem == .noPasscode {
                        await lock.openWithoutPasscode()
                    } else {
                        await lock.unlock()
                    }
                }
            }
            return false
        }
    }

    /// One window's cover, above its content and its title bar.
    @MainActor
    private final class MacLockCover {
        weak var window: NSWindow?
        private let view: LockCoverView
        private weak var previousResponder: NSResponder?
        private var title: String
        private var titleWatch: NSKeyValueObservation?
        private let miniwindowImage: NSImage?
        /// What's under the cover, hidden from VoiceOver.
        private var silenced: [NSView] = []

        init(window: NSWindow, lock: AppLock) {
            self.window = window
            view = LockCoverView(lock: lock)
            title = window.title
            miniwindowImage = window.miniwindowImage
            // A text field types through the window's shared editor.
            let responder = window.firstResponder
            previousResponder = ((responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil })
                ?? responder
            // The Window menu, the Dock and Mission Control show the title, which
            // can be a chat's, and the Dock a minimized window's picture.
            titleWatch = window.observe(\.title) { [weak self] window, _ in
                MainActor.assumeIsolated { self?.maskTitle(of: window) }
            }
            maskTitle(of: window)
            window.miniwindowImage = NSApp.applicationIconImage
            keepInFront()
        }

        private static let maskedTitle = "Mercury Chat"

        private func maskTitle(of window: NSWindow) {
            guard window.title != Self.maskedTitle else { return }
            title = window.title
            if !title.isEmpty { window.title = Self.maskedTitle }
        }

        func keepInFront() {
            guard let window, let frame = window.contentView?.superview else { return }
            if view.superview !== frame || frame.subviews.last !== view {
                view.frame = frame.bounds
                frame.addSubview(view, positioned: .above, relativeTo: nil)
            }
            for sibling in frame.subviews where sibling !== view && !sibling.isAccessibilityHidden() {
                sibling.setAccessibilityHidden(true)
                silenced.append(sibling)
            }
            // Edit menu commands go to the first responder.
            let responder = window.firstResponder as? NSView
            if responder?.isDescendant(of: view) != true { window.makeFirstResponder(view) }
        }

        func remove() {
            view.removeFromSuperview()
            for sibling in silenced { sibling.setAccessibilityHidden(false) }
            titleWatch = nil
            guard let window else { return }
            if window.title == Self.maskedTitle { window.title = title }
            window.miniwindowImage = miniwindowImage
            if let view = previousResponder as? NSView, view.window === window { window.makeFirstResponder(view) }
        }
    }

    private final class LockCoverView: NSView {
        init(lock: AppLock) {
            super.init(frame: .zero)
            wantsLayer = true
            autoresizingMask = [.width, .height]
            let host = NSHostingView(rootView: LockScreenView(lock: lock))
            // Never resizes the window it covers.
            host.sizingOptions = []
            host.autoresizingMask = [.width, .height]
            addSubview(host)
            // Something dropped here would otherwise go to the chat underneath.
            registerForDraggedTypes([.fileURL, .URL, .string, .png, .tiff, .init("public.image"), .init("public.item")])
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override var isOpaque: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { true }
        /// Edit › Undo would change the message being written.
        override var undoManager: UndoManager? { nil }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
        override func scrollWheel(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
    }

    /// Reports the window it's in, so a new one is covered before it's drawn.
    struct LockWindowHook: NSViewRepresentable {
        let covers: LockCovers

        final class View: NSView {
            var covers: LockCovers?
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let window { covers?.windowOpened(window) }
            }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }

        func makeNSView(context: Context) -> View {
            let view = View()
            view.covers = covers
            return view
        }

        func updateNSView(_ view: View, context: Context) {}
    }
#endif
