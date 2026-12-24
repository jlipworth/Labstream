import Foundation
import PMSKit
import SwiftUI

/// A hold can skip minutes at a time. A correction or a new seek starts at ten seconds.
struct TVScrubSteps {
    private var lastDirection: MoveCommandDirection?
    private var lastStep: TimeInterval = 0
    private var streak = 0

    mutating func next(_ direction: MoveCommandDirection, continuing: Bool,
                       at now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> Int {
        let interval = now - lastStep
        if continuing, direction == lastDirection, (0..<0.4).contains(interval) {
            streak += 1
        } else {
            streak = 0
        }
        lastDirection = direction
        lastStep = now
        return switch streak {
        case ..<5: 10_000
        case ..<12: 30_000
        case ..<30: 60_000
        default: 120_000
        }
    }
}

// Target-exclusive TV presentation, focus, and remote-input leaf for the shared player chrome.
/// Explicit focus ownership keeps a hidden player surface in the remote responder chain, then
/// restores focus to real chrome controls when any directional command reveals them.
enum TVPlayerFocus: Hashable {
    case menu(CustomPlayerMenuKind)
    /// The remote-driven timeline scrubber (its own full-width row, so Left/Right have no
    /// horizontal focus candidates and the scrub handler is the only actor for those presses).
    case timeline
    /// The nonvisual full-screen input owner shown only while the chrome is hidden. Without a
    /// focusable item in the player subtree, tvOS delivers presses to the window with
    /// `focusedItem == nil` and none of SwiftUI's command/gesture handlers ever fire, so hidden
    /// chrome could never be revealed by the remote (TVUI-024).
    case hiddenSurface
    /// Skip Intro / Skip Credits. Rendered whether or not the chrome is visible.
    case skipMarker
    /// Both choices must claim focus so a pending focus retry cannot override Cancel.
    case upNextPrimary
    case upNextCancel
    /// The consent and failure cards can replace each other in one render.
    case transcodeAllow
    case transcodeDecline
    /// Retry on failure or Close while reconnecting.
    case statusPrimary
    case failureClose
    case failureReport
}
/// Renders nothing but the label, focused or not. The hidden-chrome input owner must be
/// invisible: every built-in tvOS button style paints a focused platter over its label,
/// which on a full-screen clear button becomes an opaque wash over the video.
struct TVHiddenSurfaceButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

extension CustomPlayerChrome {
    /// Television chrome is a remote control surface, not the iPad/visionOS row scaled up by
    /// tvOS's focus engine. Keep a compact information/actions header and a symmetric transport
    /// row with time labels that cannot wrap.
    var tvControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 22) {
                // body (29pt) over headline (38pt) plus the tighter menu strip below buys
                // the title roughly twice the characters before truncating.
                Text(title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 220, idealWidth: 520, maxWidth: 760, alignment: .leading)
                    .layoutPriority(1)

                Spacer(minLength: 18)

                tvMenuStrip
            }
            // The focus section must span the full row — title and spacer included — so an Up
            // press from the timeline (whose vertical projection may miss the trailing menu
            // strip) is routed into the strip's nearest button.
            .focusSection()

            // TV-native timeline: no on-screen transport buttons — the remote IS the
            // transport (hardware play/pause, ±10s side presses while chrome is hidden,
            // Select-on-timeline). The scrubber must be the ONLY focusable in the row: a
            // Left/Right press then has no horizontal focus candidate, which is what lets
            // `onMoveCommand` scrub instead of fighting the engine's geometric resolution
            // (see tvTimelineMove).
            PlayerScrubObservedView(scrubStore: scrubStore) { state in
                HStack(spacing: 14) {
                    // Never truncate the clocks: size to content (h:mm:ss needs more than the
                    // old fixed 100pt at tvOS type sizes) with a floor so the slider doesn't
                    // jiggle at ordinary digit changes.
                    Text(format(ms: state.displayedPositionMs))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 100, alignment: .trailing)

                    tvTimelineScrubber(for: state)

                    Text(format(ms: state.durationMs))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 100, alignment: .leading)
                }
            }
            .focusSection()
        }
    }

    /// Remote-driven scrubber (the chrome's default focus). Left/Right steps
    /// the draft position with press-streak acceleration, Select commits the seek, and moving
    /// focus away (Up) abandons the draft (cleanup in the tvPlayerFocus onChange). While a
    /// draft is open the trick-play preview floats above the thumb.
    func tvTimelineScrubber(for state: PlaybackScrubState) -> some View {
        GeometryReader { geometry in
            let fraction = scrubberBinding(for: state).wrappedValue
            let isFocused = tvPlayerFocus == .timeline
            Button {
                tvTimelineSelect()
            } label: {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(isFocused ? 0.34 : 0.22))
                    Capsule()
                        .fill(.white.opacity(isFocused ? 1.0 : 0.72))
                        .frame(width: max(0, geometry.size.width * fraction))
                }
                .frame(height: isFocused ? 13 : 7)
                .frame(maxHeight: .infinity, alignment: .center)
                .overlay(alignment: .leading) {
                    if isFocused {
                        Circle()
                            .fill(.white)
                            .frame(width: 22, height: 22)
                            .shadow(radius: 6)
                            .offset(x: max(0, geometry.size.width * fraction - 11))
                    }
                }
                .animation(.easeOut(duration: 0.15), value: isFocused)
            }
            // Bare label only: the system focused-button platter would white-wash the row.
            .buttonStyle(TVHiddenSurfaceButtonStyle())
            .focusEffectDisabled()
            .focused($tvPlayerFocus, equals: .timeline)
            .disabled(state.durationMs <= 0)
            .onMoveCommand { tvTimelineMove($0) }
            .accessibilityIdentifier("tv.player.timeline")
            .accessibilityLabel("Timeline")
            .accessibilityValue(format(ms: state.displayedPositionMs))
            .overlay(alignment: .topLeading) {
                if state.isDragging, isFocused {
                    // Keep the bottom edge above the entire menu strip, whether
                    // the preview is just a clock or also has a thumbnail.
                    let center = TrickPlayPreviewGeometry.cardCenterX(
                        pointerX: Double(geometry.size.width * fraction),
                        trackWidth: Double(geometry.size.width),
                        cardWidth: 210)
                    trickPlayPreview
                        .fixedSize()
                        .position(x: CGFloat(center), y: trickPlayProvider == nil ? -138 : -198)
                        .zIndex(20)
                }
            }
        }
        .frame(minWidth: 40, minHeight: 32, idealHeight: 32, maxHeight: 32)
    }

    /// Left/Right while the timeline is focused: open/extend a scrub draft. The row has no
    /// other focusable, so the engine cannot move focus for these presses — this handler is
    /// the sole actor (unlike the chrome-root onMoveCommand, which observes presses the
    /// engine ALSO resolves). Up/Down fall through to the engine untouched.
    func tvTimelineMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .left, .right:
            guard scrubStore.durationMs > 0 else { return }
            let strideMs = tvScrubSteps.next(direction, continuing: scrubStore.isDragging)
            if !scrubStore.isDragging {
                // Seed from the displayed position, not the raw player clock: while a prior
                // committed seek is still rebuilding the stream, currentResumeMs can report
                // the pre-seek offset and a rapid second scrub would restart from there.
                scrubStore.beginDrag(livePositionMs: scrubStore.displayedPositionMs)
            }
            let delta = direction == .right ? strideMs : -strideMs
            let target = min(max(scrubStore.displayedPositionMs + delta, 0), scrubStore.durationMs)
            scrubStore.updateDrag(fraction: Double(target) / Double(scrubStore.durationMs))
            updateTrickPlayPreview(for: scrubStore.draftPositionMs, debounce: false)
            revealChrome(keepVisible: true)
            tvEvidenceLog("timeline scrub \(direction) -> \(target)ms stride=\(strideMs)")
        default:
            // Up/Down are engine-resolved focus moves (into the menu strip), but this
            // handler still consumes the command chain, so the chrome-root onMoveCommand
            // never sees the press and cannot restart the auto-hide countdown — captured
            // evidence showed the chrome hiding mid-strip-traversal 5s after the reveal.
            scheduleChromeHideIfNeeded()
        }
    }

    /// A repeat from a held Left/Right (`TVDirectionHoldMonitor`). Only the focused timeline
    /// scrubs; a hold anywhere else (menu strip, open menu, hidden chrome) is left alone.
    func tvTimelineHoldRepeat(_ direction: MoveCommandDirection) {
        guard shouldShowChrome, selectedMenu == nil, tvPlayerFocus == .timeline else { return }
        tvTimelineMove(direction)
    }

    /// Select on the timeline: commit an open scrub draft, else toggle playback (matching the
    /// system player's click-to-pause on the touch surface).
    func tvTimelineSelect() {
        if scrubStore.isDragging {
            if let target = scrubStore.commit() {
                tvEvidenceLog("timeline commit \(target)ms")
                controller.performUserSeek(toMs: target)
            }
            clearTrickPlayPreview()
            revealChrome()
        } else {
            revealChrome()
            controller.togglePlayback()
            scheduleChromeHideIfNeeded()
        }
    }

    var tvMenuStrip: some View {
        HStack(spacing: 8) {
            ForEach(availableMenus) { menu in
                Button {
                    openMenu(menu)
                } label: {
                    Label(menu.shortTitle, systemImage: menu.systemImage)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .frame(minWidth: menu.minChromeWidth, minHeight: 34)
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .focused($tvPlayerFocus, equals: .menu(menu))
                .accessibilityLabel(menu.title)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Full-screen, visually empty focus owner rendered only while the chrome is hidden. It keeps
    /// a focusable item alive in the player subtree so directional/Select/Play-Pause presses keep
    /// routing into the SwiftUI handlers (see `TVPlayerFocus.hiddenSurface`). A `Button` rather
    /// than a tap gesture: button activation is not subject to the tvOS 18+ SwiftUI
    /// first-press-after-focus-change regression.
    var tvHiddenChromeInputOwner: some View {
        Button {
            tvEvidenceLog("hiddenSurface select")
            revealTVChrome()
        } label: {
            Color.clear
        }
        // Even `.plain` (and `.focusEffectDisabled()`) still paints tvOS's focused-button
        // platter — a full-screen white wash over the video the moment the chrome hides.
        // A custom style renders only the (clear) label, with no focused appearance at all.
        .buttonStyle(TVHiddenSurfaceButtonStyle())
        .focusEffectDisabled()
        .contentShape(Rectangle())
        .focused($tvPlayerFocus, equals: .hiddenSurface)
        .accessibilityLabel("Show playback controls")
        .accessibilityIdentifier("tv.player.hiddenSurface")
    }

    /// Focus must land on the hidden-surface owner only after the render pass that inserts it.
    func tvFocusHiddenSurface() {
        tvEnsureFocus(.hiddenSurface)
    }

    /// Single dpad press while the chrome is hidden = this many seconds of instant skip
    /// (the tvOS platform standard; larger jumps come from the scrubber's stride
    /// acceleration, so 10 stays the fine-grained default).
    var tvRemoteSkipSeconds: Int { 10 }

    /// Where focus lands when the chrome reveals: a priority action when one is on screen,
    /// else the timeline (the only transport surface), unless there is no seekable duration,
    /// in which case the menu strip.
    var tvDefaultChromeFocus: TVPlayerFocus {
        if let priority = tvPriorityFocusTarget { return priority }
        if scrubStore.hasDuration { return .timeline }
        return availableMenus.first.map { .menu($0) } ?? .timeline
    }

    /// The one-shot action the remote should reach first, in priority order: a center dialog
    /// (failure, reconnecting, transcode consent), Skip Intro/Credits, then Up Next. These are
    /// what the viewer most likely wants to press, and their screen positions (centered card,
    /// trailing-pinned buttons) are not geometrically adjacent to most chrome buttons, so
    /// focus is moved onto them instead of requiring an exact dpad path (Siri Remote reports,
    /// 2026-12). `nil` while a submenu owns focus.
    var tvPriorityFocusTarget: TVPlayerFocus? {
        selectedMenu == nil ? tvPriorityFocusCandidate : nil
    }

    /// `tvPriorityFocusTarget` ignoring an open submenu. The chrome observes THIS for
    /// appearance changes, so closing a submenu (which restores focus to its strip button)
    /// is not mistaken for a priority action appearing.
    var tvPriorityFocusCandidate: TVPlayerFocus? {
        if controller.videoTranscodeConsent.isPending { return .transcodeAllow }
        if tvStatusPrimaryTakesFocus { return .statusPrimary }
        if controller.skipMarker.active != nil { return .skipMarker }
        if tvUpNextPrimaryAvailable { return .upNextPrimary }
        return nil
    }

    /// Whether a center dialog with a focusable primary action is on screen. The buffering
    /// card's Pause button is deliberately excluded: a transient stall must not steal focus.
    var tvStatusPrimaryAvailable: Bool {
        if tvStatusPrimaryTakesFocus { return true }
        if case .reconnecting = controller.transportStatus.activeStatus { return onClose != nil }
        return false
    }

    /// Only the failure card takes focus on appearance. The reconnecting card's only action is
    /// Close, which ends playback, so a stray Select during a transient reconnect must not hit
    /// it — that card is reachable (focus section, Up fallback) but never auto-focused.
    var tvStatusPrimaryTakesFocus: Bool {
        if controller.videoTranscodeConsent.isPending { return false }
        if case .failed = controller.transportStatus.activeStatus { return true }
        return false
    }

    var tvUpNextPrimaryAvailable: Bool {
        controller.upNext.isShown && controller.upNext.nextItem != nil
    }

    /// Whether `target` is currently rendered and focusable (see the chrome body's conditions).
    func tvFocusTargetIsValid(_ target: TVPlayerFocus) -> Bool {
        if tvChromeHeldByPrompt {
            return selectedMenu == nil && (target == .transcodeAllow || target == .transcodeDecline)
        }
        switch target {
        case .hiddenSurface:
            return !shouldShowChrome && tvPriorityFocusTarget == nil
        case .menu, .timeline:
            return shouldShowChrome
        case .skipMarker:
            return selectedMenu == nil && controller.skipMarker.active != nil
        case .upNextPrimary, .upNextCancel:
            return selectedMenu == nil && tvUpNextPrimaryAvailable
        case .transcodeAllow, .transcodeDecline:
            return false
        case .statusPrimary:
            return selectedMenu == nil && tvStatusPrimaryAvailable
        case .failureClose, .failureReport:
            return selectedMenu == nil && tvStatusPrimaryTakesFocus
        }
    }

    /// The chrome just hid: keep focus on a still-visible priority action (Skip Intro /
    /// Up Next stay on screen without the chrome), otherwise park it on the hidden surface.
    func tvFocusAfterChromeHide() {
        if let priority = tvPriorityFocusTarget {
            if tvPlayerFocus.map(tvFocusTargetIsValid) != true || tvPlayerFocus == .hiddenSurface {
                tvEnsureFocus(priority)
            }
        } else {
            tvFocusHiddenSurface()
        }
    }

    /// A priority action appeared, changed, or went away. Appearing (or upgrading, e.g. a
    /// failure card over a Skip button) moves focus onto it; disappearing re-homes focus that
    /// was resting on it, since its view just left the hierarchy. An open submenu keeps focus
    /// (Up from the strip reaches the action after it closes), and an open timeline scrub
    /// draft is not abandoned for Skip/Up Next — only a modal dialog interrupts it.
    func tvHandlePriorityFocusTargetChange(from old: TVPlayerFocus?, to new: TVPlayerFocus?) {
        tvEvidenceLog("priorityFocus \(String(describing: old)) -> \(String(describing: new))")
        // A dismissed dialog (e.g. the consent prompt, which held the chrome) releases the
        // chrome: restart the auto-hide countdown it suppressed.
        if old == .statusPrimary || old == .transcodeAllow,
           new != .statusPrimary && new != .transcodeAllow { scheduleChromeHideIfNeeded() }
        guard selectedMenu == nil else { return }
        if let new {
            guard new == .statusPrimary || new == .transcodeAllow || !scrubStore.isDragging else { return }
            tvEnsureFocus(new)
        } else if tvPlayerFocus == nil || tvPlayerFocus.map(tvFocusTargetIsValid) == false {
            tvEnsureFocus(shouldShowChrome ? tvDefaultChromeFocus : .hiddenSurface)
        }
    }

    func revealTVChrome() {
        revealChrome(keepVisible: true)
        // Focus assignment must follow the render that reintroduces the controls. A priority
        // action that already holds focus (Skip Intro focused while the chrome was hidden)
        // keeps it; only the hidden surface / nil focus is re-homed.
        if tvPlayerFocus == nil || tvPlayerFocus == .hiddenSurface {
            tvEnsureFocus(tvDefaultChromeFocus)
        }
        Task { @MainActor in
            await Task.yield()
            scheduleChromeHideIfNeeded()
        }
    }

    /// A write during presentation can be dropped. Only the newest request may
    /// retry it. In particular, a pending timeline retry must not claim focus
    /// after the consent card has appeared (#642).
    func tvEnsureFocus(_ target: TVPlayerFocus) {
        tvFocusRequest?.cancel()
        let priority = tvPriorityFocusTarget
        tvFocusRequest = Task { @MainActor in
            for attempt in 0...4 {
                await Task.yield()
                guard !Task.isCancelled, selectedMenu == nil,
                      tvPriorityFocusTarget == priority, tvFocusTargetIsValid(target) else { return }
                if attempt > 0 {
                    guard tvPlayerFocus == nil else { return }
                    tvEvidenceLog("focus write \(String(describing: target)) dropped; retry \(attempt)")
                }
                tvPlayerFocus = target
                guard attempt < 4 else { return }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    /// Diagonal focus fallback while the chrome is visible: the menu strip sits top-right and
    /// the timeline spans the row below, so Left off the strip's leading edge drops onto the
    /// timeline (a plain Left has no in-row target there).
    ///
    /// `onMoveCommand` fires for EVERY dpad press — engine-resolved or not — and its ordering
    /// against the engine's focus update is inconsistent (captured 2026-07-21: update precedes
    /// the command by ~80-105ms on some presses, trails it by ~5ms on others). Acting on every
    /// command therefore hijacked ordinary in-row moves (one Right press hopped playPause →
    /// skip(10) → Quality). Two guards restrict the fallback to genuinely dead presses: the
    /// focused item must be the row's edge item in the pressed direction (the engine has no
    /// in-row target), and focus must not have just changed (a trailing command for a press
    /// the engine already resolved).
    /// What an Up press off the menu strip should reach, nearest-first: Skip Intro (directly
    /// above the chrome), then Up Next's Play Now, then a center dialog's primary action.
    var tvUpTargetAboveChrome: TVPlayerFocus? {
        guard selectedMenu == nil else { return nil }
        if controller.skipMarker.active != nil { return .skipMarker }
        if tvUpNextPrimaryAvailable { return .upNextPrimary }
        if controller.videoTranscodeConsent.isPending { return .transcodeAllow }
        if tvStatusPrimaryAvailable { return .statusPrimary }
        return nil
    }

    func tvHandleUnresolvedMove(_ direction: MoveCommandDirection) {
        guard selectedMenu == nil else { return }
        guard Date().timeIntervalSince(tvPlayerFocusChangedAt) > 0.15 else { return }
        switch (direction, tvPlayerFocus) {
        case (.left, .menu(let menu)) where menu == availableMenus.first:
            if scrubStore.hasDuration { tvPlayerFocus = .timeline }
        case (.up, .menu):
            // Up off ANY strip button reaches the on-screen action above the chrome, not only
            // from a button whose vertical projection overlaps it. The full-width focus
            // sections around those actions normally resolve this in the engine; this is the
            // fallback for a press the engine left dead.
            if let target = tvUpTargetAboveChrome { tvPlayerFocus = target }
        default:
            break
        }
    }
}
