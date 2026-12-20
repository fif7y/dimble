// OnboardingFlow.swift
// M6 — the designed onboarding. Four beats, one signature moment: a live
// miniature menubar that tidies itself, then hands the user the drag.
// Motion rules: springs only (no default easing), choreographed staggers,
// one warm accent. Type is the architecture: display SF at 46pt tight
// tracking against 13pt body.

import PelmetCore
import ServiceManagement
import SwiftUI

// MARK: - Palette

private enum Ink {
    /// Warm near-black, never pure black.
    static let base = Color(red: 0.055, green: 0.05, blue: 0.045)
    static let raised = Color(red: 0.10, green: 0.095, blue: 0.09)
    /// The accent (pelmet purple unless changed in Settings), in its lighter
    /// dark-mode shade for the always-dark surface.
    static var accent: Color { PelmetAccent.onDark }
    static let text = Color(red: 0.96, green: 0.95, blue: 0.93)
    static let textDim = Color(red: 0.96, green: 0.95, blue: 0.93).opacity(0.55)
}

private let springSnappy = Animation.spring(response: 0.45, dampingFraction: 0.82)
private let springSoft = Animation.spring(response: 0.7, dampingFraction: 0.85)

// MARK: - Flow

struct OnboardingFlow: View {
    /// `.intro` is the four-beat first run (five when macOS 27.4 refused
    /// before Access was done: "One more permission." follows Access). `.accessRecovery` is the Access
    /// beat alone, for an install that lost its grant after the intro was
    /// done: no progress line, no Back, and it closes itself once the grant
    /// is back. `.switchAccess` is the Menu Bar switches beat alone, the
    /// same way, for an install that finished the intro before macOS
    /// refused (a Mac updated from 27.3 to 27.4).
    enum Mode { case intro, accessRecovery, switchAccess }

    private enum Beat { case welcome, access, switches, tryIt, ready }

    let appState: AppState
    var mode: Mode = .intro
    let onFinished: () -> Void

    @State private var step = 0
    /// Set on leaving Access when macOS has refused the usual hiding, so a
    /// Mac that still hides the usual way never sees the switches beat.
    @State private var asksSwitches = false

    init(appState: AppState, mode: Mode = .intro, onFinished: @escaping () -> Void) {
        self.appState = appState
        self.mode = mode
        self.onFinished = onFinished
    }

    private var beats: [Beat] {
        switch mode {
        case .accessRecovery: [.access]
        case .switchAccess: [.switches]
        case .intro: asksSwitches
            ? [.welcome, .access, .switches, .tryIt, .ready]
            : [.welcome, .access, .tryIt, .ready]
        }
    }

    private var beat: Beat { beats[min(step, beats.count - 1)] }

    var body: some View {
        ZStack {
            Ink.base.ignoresSafeArea()

            VStack(spacing: 0) {
                ZStack {
                    switch beat {
                    case .welcome: WelcomeStep()
                        .transition(stepTransition)
                    case .access: AccessStep(appState: appState, recovery: mode == .accessRecovery)
                        .transition(stepTransition)
                    case .switches: SwitchesStep(appState: appState)
                        .transition(stepTransition)
                    case .tryIt: TryItStep()
                        .transition(stepTransition)
                    case .ready: ReadyStep(appState: appState)
                        .transition(stepTransition)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                footer
            }
            .padding(36)
        }
        .frame(width: 720, height: 540)
        .preferredColorScheme(.dark)
        .onChange(of: appState.accessibilityGranted) { _, granted in
            // Recovery has one job; once it's done, let the "Access granted"
            // beat land, then get out of the way.
            guard mode == .accessRecovery, granted else { return }
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                onFinished()
            }
        }
        .onChange(of: appState.switchAccessNeeded) { _, needed in
            guard mode == .switchAccess, !needed else { return }
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                onFinished()
            }
        }
    }

    private var stepTransition: AnyTransition {
        .asymmetric(
            insertion: .offset(x: 60).combined(with: .opacity),
            removal: .offset(x: -60).combined(with: .opacity)
        )
    }

    /// The intro's switches beat never blocks Continue: the menu still
    /// offers the permission, and a panel that fails can't trap anyone.
    private var canAdvance: Bool {
        switch beat {
        case .access: appState.accessibilityGranted
        case .switches: mode == .intro || !appState.switchAccessNeeded
        default: true
        }
    }

    private var isLastStep: Bool { step >= beats.count - 1 }

    private var footer: some View {
        HStack(spacing: 0) {
            // Progress: thin accent line that grows — no dots row.
            if mode == .intro {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Ink.text.opacity(0.08)).frame(height: 2)
                        Capsule().fill(Ink.accent)
                            .frame(width: geo.size.width * CGFloat(step + 1) / CGFloat(beats.count), height: 2)
                            .animation(springSoft, value: step)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(width: 120, height: 20)
            }

            Spacer()

            if step > 0, mode == .intro {
                Button("Back") {
                    withAnimation(springSnappy) { step -= 1 }
                }
                .buttonStyle(GhostButtonStyle())
            }

            Button(mode != .intro ? "Done" : isLastStep ? "Start using Dimble" : "Continue") {
                if isLastStep {
                    if mode == .intro {
                        appState.settings.onboardingCompleted = true
                        appState.settingsChanged()
                    }
                    onFinished()
                } else {
                    if beat == .access, appState.switchAccessNeeded { asksSwitches = true }
                    withAnimation(springSnappy) { step += 1 }
                }
            }
            .buttonStyle(AmberButtonStyle())
            .disabled(!canAdvance)
            .opacity(canAdvance ? 1 : 0.35)
            .animation(springSnappy, value: canAdvance)
            .padding(.leading, 14)
        }
        .frame(height: 44)
    }
}

// MARK: - Step 1 · Welcome (the signature moment)

private struct WelcomeStep: View {
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            DemoBar(mode: .loop)
                .frame(height: 44)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 14)

            Spacer().frame(height: 48)

            Text("Your menu bar,\ntucked away.")
                .font(.system(size: 46, weight: .semibold))
                .tracking(-1.2)
                .lineSpacing(2)
                .foregroundStyle(Ink.text)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 16)

            Text("Dimble keeps every icon a hover away — and the ones you never need, out of sight.")
                .font(.system(size: 13))
                .foregroundStyle(Ink.textDim)
                .frame(maxWidth: 380, alignment: .leading)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            withAnimation(springSoft.delay(0.15)) { appeared = true }
        }
    }
}

// MARK: - Step 2 · Access

private struct AccessStep: View {
    let appState: AppState
    var recovery = false
    @State private var appeared = false
    @State private var poll: Timer?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Text(recovery ? LocalizedStringKey("Access got lost.") : "Two permissions.")
                .font(.system(size: 46, weight: .semibold))
                .tracking(-1.2)
                .foregroundStyle(Ink.text)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 16)

            Text(recovery
                 ? (AccessibilityAccess.inOverrideList
                    ? LocalizedStringKey("macOS dropped Dimble's System & App Protection Override permission, which happens after some updates and reinstalls. Grant it again and everything picks up where it left off.")
                    : "macOS dropped Dimble's accessibility permission, which happens after some updates and reinstalls. Grant it again and everything picks up where it left off.")
                 : (AccessibilityAccess.inOverrideList
                    ? "System & App Protection Override is how Dimble sees the icons and moves them, nothing leaves your Mac. Screen Recording is optional: it lets Dimble's animation styles play over the way macOS shows and hides icons. Nothing is recorded or kept."
                    : "Accessibility is how Dimble sees the icons and moves them, nothing leaves your Mac. Screen Recording is optional: it lets Dimble's animation styles play over the way macOS shows and hides icons. Nothing is recorded or kept."))
                .font(.system(size: 13))
                .foregroundStyle(Ink.textDim)
                .frame(maxWidth: 420, alignment: .leading)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 32)

            HStack(spacing: 12) {
                Circle()
                    .fill(appState.accessibilityGranted ? Ink.accent : Ink.text.opacity(0.15))
                    .frame(width: 8, height: 8)
                    .animation(springSnappy, value: appState.accessibilityGranted)
                if appState.accessibilityGranted {
                    Text("Access granted")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Ink.text)
                } else {
                    // 27.3 shows no dialog of its own: the press only opens
                    // System Settings, so the button says that.
                    Button(AccessibilityAccess.inOverrideList
                           ? LocalizedStringKey("Open System Settings") : "Grant Accessibility Access") {
                        requestAccessibility()
                    }
                    .buttonStyle(AmberButtonStyle())
                }
            }
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 18)

            if AccessibilityAccess.inOverrideList, !appState.accessibilityGranted {
                Text("Click +, choose Dimble, then Override System Protections.")
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.textDim)
                    .frame(maxWidth: 420, alignment: .leading)
                    .padding(.leading, 20)
                    .padding(.top, 8)
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 18)
            }

            // Optional second row (issue #6): offered here with context
            // rather than as a surprise system dialog at the first hide.
            // Continue never waits on it. Recovery has one job — Accessibility.
            if !recovery {
                Spacer().frame(height: 14)
                HStack(spacing: 12) {
                    Circle()
                        .fill(appState.screenRecordingGranted ? Ink.accent : Ink.text.opacity(0.15))
                        .frame(width: 8, height: 8)
                        .animation(springSnappy, value: appState.screenRecordingGranted)
                    if appState.screenRecordingGranted {
                        Text("Screen Recording on")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Ink.text)
                    } else {
                        Button("Allow Screen Recording") {
                            NSApp.activate()
                            OnboardingController.shared.lowerForSystemPrompt()
                            ScreenRecordingAccess.request()
                        }
                        .buttonStyle(GhostButtonStyle())
                        Text("Optional")
                            .font(.system(size: 12))
                            .foregroundStyle(Ink.textDim)
                    }
                }
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            withAnimation(springSoft.delay(0.1)) { appeared = true }
            poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                Task { @MainActor in
                    appState.refreshAccessibility()
                    appState.refreshScreenRecording()
                }
            }
        }
        .onDisappear { poll?.invalidate() }
    }

    private func requestAccessibility() {
        NSApp.activate()
        // The system dialog / System Settings must land IN FRONT of the
        // floating onboarding window.
        OnboardingController.shared.lowerForSystemPrompt()
        AccessibilityAccess.request()
    }
}

// MARK: - macOS 27.4 · Menu Bar switches

/// macOS 27.4 refuses Dimble's usual way of hiding, so icons hide by
/// switching their apps off in System Settings › Menu Bar. That needs the
/// switches' folder allowed once in an open panel (`requestSwitchAccess`).
/// Shown only after macOS refused, the same rows as Access.
private struct SwitchesStep: View {
    let appState: AppState
    @State private var appeared = false

    private var granted: Bool { !appState.switchAccessNeeded }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Text("One more permission.")
                .font(.system(size: 46, weight: .semibold))
                .tracking(-1.2)
                .foregroundStyle(Ink.text)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 16)

            Text("On this version of macOS, Dimble can only hide an app's icons by switching the app off in System Settings › Menu Bar. Allow it once, and every app Dimble switches off comes back when Dimble quits.")
                .font(.system(size: 13))
                .foregroundStyle(Ink.textDim)
                .frame(maxWidth: 420, alignment: .leading)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 32)

            HStack(spacing: 12) {
                Circle()
                    .fill(granted ? Ink.accent : Ink.text.opacity(0.15))
                    .frame(width: 8, height: 8)
                    .animation(springSnappy, value: granted)
                if granted {
                    Text("Access granted")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Ink.text)
                } else {
                    Button("Allow Menu Bar Access") {
                        // The panel must land in front of the floating window.
                        OnboardingController.shared.lowerForSystemPrompt()
                        appState.requestSwitchAccess()
                    }
                    .buttonStyle(AmberButtonStyle())
                }
            }
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 18)

            if !granted {
                Text("In the window that opens, click Allow.")
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.textDim)
                    .frame(maxWidth: 420, alignment: .leading)
                    .padding(.leading, 20)
                    .padding(.top, 8)
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 18)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            appState.switchAccessOffered = true
            withAnimation(springSoft.delay(0.1)) { appeared = true }
        }
    }
}

// MARK: - Step 3 · Try it (the drag is the lesson; 4 after the switches beat)

private struct TryItStep: View {
    @State private var appeared = false
    @State private var tucked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            DemoBar(mode: .interactive(tucked: $tucked))
                .frame(height: 44)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 14)

            Spacer().frame(height: 48)

            Text(tucked ? "That's the whole trick." : "Drag the icon left\nof the chevron.")
                .font(.system(size: 46, weight: .semibold))
                .tracking(-1.2)
                .lineSpacing(2)
                .foregroundStyle(Ink.text)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)
                .animation(springSnappy, value: tucked)

            Spacer().frame(height: 16)

            Text(tucked
                 ? "Left of the chevron hides, right stays. In your real bar, hold ⌘ while dragging — or arrange everything in Dimble's settings."
                 : "The chevron is the boundary: everything left of it tucks away.")
                .font(.system(size: 13))
                .foregroundStyle(Ink.textDim)
                .frame(maxWidth: 420, alignment: .leading)
                .opacity(appeared ? 1 : 0)
                .animation(springSnappy, value: tucked)

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            withAnimation(springSoft.delay(0.1)) { appeared = true }
        }
    }
}

// MARK: - Step 4 · Ready (5 after the switches beat)

private struct ReadyStep: View {
    let appState: AppState
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Text("Settled in.")
                .font(.system(size: 46, weight: .semibold))
                .tracking(-1.2)
                .foregroundStyle(Ink.text)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 16)

            Text("Hover the bar to peek, click the chevron to toggle (⌥⌘, does it from anywhere), right-click it for settings. Everything else is arrangeable in Dimble Settings › Menu Bar.")
                .font(.system(size: 13))
                .foregroundStyle(Ink.textDim)
                .frame(maxWidth: 420, alignment: .leading)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)

            Spacer().frame(height: 32)

            Toggle(isOn: Binding(
                get: { appState.settings.launchAtLogin },
                set: { enabled in
                    appState.settings.launchAtLogin = enabled
                    try? enabled
                        ? SMAppService.mainApp.register()
                        : SMAppService.mainApp.unregister()
                    appState.settingsChanged()
                }
            )) {
                Text("Open Dimble at login")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Ink.text)
            }
            .toggleStyle(.switch)
            .tint(Ink.accent)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 18)

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            withAnimation(springSoft.delay(0.1)) { appeared = true }
        }
    }
}

// MARK: - The demo bar

/// A miniature menubar. `.loop` plays the tidy-and-peek choreography;
/// `.interactive` hands the user one draggable icon and lets the drop across
/// the chevron teach the mechanic.
private struct DemoBar: View {
    enum Mode {
        case loop
        case interactive(tucked: Binding<Bool>)
    }

    let mode: Mode

    private let hideableSymbols = ["cube", "leaf", "moon", "paperplane"]
    private let stayingSymbols = ["wifi", "battery.75percent", "clock"]

    @State private var hidden = false
    @State private var loopTask: Task<Void, Never>?
    @State private var dragOffset: CGSize = .zero
    @State private var dragTucked = false

    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)

            // Hideable group — tucks INTO the chevron: right-anchored frames
            // so each icon slides toward the boundary as its slot closes,
            // nearest-to-the-chevron first. (Center-collapse reads wrong —
            // the real bar's right side never moves.)
            HStack(spacing: hidden ? 0 : 10) {
                ForEach(Array(hideableSymbols.enumerated()), id: \.offset) { index, symbol in
                    slot(symbol)
                        .opacity(hidden ? 0 : 1)
                        .scaleEffect(hidden ? 0.5 : 1, anchor: .trailing)
                        .frame(width: hidden ? 0 : 28, alignment: .trailing)
                        .animation(
                            springSnappy.delay(Double(hideableSymbols.count - 1 - index) * 0.05),
                            value: hidden
                        )
                }
                if case .interactive = mode {
                    if dragTucked {
                        // Tucked icon joins the hidden side, dimmed.
                        slot("star")
                            .opacity(0.35)
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                    }
                }
            }

            // The chevron — the boundary, marked in accent.
            Image(systemName: "chevron.compact.left")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Ink.accent)
                .frame(width: 20)

            if case .interactive = mode, !dragTucked {
                slot("star", accent: true)
                    .offset(dragOffset)
                    .zIndex(2)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                dragOffset = CGSize(width: value.translation.width, height: 0)
                            }
                            .onEnded { value in
                                if value.translation.width < -46 {
                                    withAnimation(springSnappy) {
                                        dragTucked = true
                                        if case .interactive(let tucked) = mode {
                                            tucked.wrappedValue = true
                                        }
                                    }
                                }
                                withAnimation(springSnappy) { dragOffset = .zero }
                            }
                    )
                    .help("Drag me left of the chevron")
            }

            // Always-visible group.
            HStack(spacing: 10) {
                ForEach(stayingSymbols, id: \.self) { symbol in
                    slot(symbol)
                }
            }

            Text("14:50")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(Ink.text.opacity(0.8))
        }
        .padding(.leading, 16)
        .padding(.trailing, 22)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Ink.raised)
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        )
        .onAppear {
            if case .loop = mode {
                loopTask = Task {
                    // Choreography: settle, tuck, hold, peek, hold, repeat.
                    try? await Task.sleep(for: .seconds(1.2))
                    while !Task.isCancelled {
                        withAnimation { hidden = true }
                        try? await Task.sleep(for: .seconds(2.2))
                        withAnimation { hidden = false }
                        try? await Task.sleep(for: .seconds(2.6))
                    }
                }
            }
        }
        .onDisappear { loopTask?.cancel() }
    }

    private func slot(_ symbol: String, accent: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(accent ? Ink.accent : Ink.text.opacity(0.85))
            .frame(width: 28, height: 28)
            .background(
                Circle().fill(accent ? Ink.accent.opacity(0.14) : Ink.text.opacity(0.05))
            )
    }
}

// MARK: - Buttons

private struct AmberButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Ink.base)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(Capsule().fill(Ink.accent))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(springSnappy, value: configuration.isPressed)
    }
}

private struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Ink.textDim)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
