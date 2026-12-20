// OnboardingController.swift
// Presents the onboarding window on first launch / missing permissions.
// The full cinematic flow is M6; this controller owns the window either way.

import AppKit
import SwiftUI

final class OnboardingController {
    static let shared = OnboardingController()
    private var window: NSWindow?

    var isPresented: Bool { window?.isVisible == true }

    func present(appState: AppState, mode: OnboardingFlow.Mode = .intro) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        // A window closed with its close button keeps its old mode and
        // step: build a fresh one for this mode.
        dismiss()
        weak var shown: NSWindow?
        let view = OnboardingFlow(
            appState: appState,
            mode: mode,
            onFinished: { [weak self] in
                // Only the window this flow is in: a flow whose window was
                // closed and replaced must not close the new one when its
                // own wait ends (a grant landing later).
                guard let self, let shown, self.window === shown else { return }
                self.dismiss()
                appState.presentSwitchAccessIfNeeded()
            }
        )
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .fullSizeContentView, .closable]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(red: 0.055, green: 0.05, blue: 0.045, alpha: 1)
        window.setContentSize(NSSize(width: 720, height: 540))
        window.center()
        window.isReleasedWhenClosed = false
        // Onboarding must not get lost behind other apps' windows — an
        // LSUIElement app has no dock icon to recover it from.
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace]
        // Floating again once the user clicks back — pairs with
        // lowerForSystemPrompt(), which must let system dialogs in front.
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated { window?.level = .floating }
        }
        shown = window
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private var keyObserver: NSObjectProtocol?

    /// The system permission dialog (tccd) comes up at normal window level —
    /// a floating onboarding buries it. Drop to normal before triggering any
    /// system prompt; the key observer restores floating on the next click.
    func lowerForSystemPrompt() {
        window?.level = .normal
    }

    func dismiss() {
        // The observer held its window, and the window its flow, which
        // kept waiting after the window was gone.
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        window?.close()
        window = nil
    }
}
