import Foundation
import SwiftUI

// Target-exclusive visionOS transport chrome and Cinema controls. All Cinema mutation is delegated
// to the typed transition coordinator; this leaf supplies visionOS gaze-sized controls and
// SwiftUI's environment actions.
extension CustomPlayerChrome {
    var regularControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            regularControlsHeader

            if scrubStore.isDragging, trickPlayProvider != nil {
                trickPlayPreview
                    .frame(maxWidth: .infinity, alignment: .center)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 16) {
                playPauseButton

                skipControls

                PlayerScrubObservedView(scrubStore: scrubStore) { state in
                    HStack(spacing: 16) {
                        Text(format(ms: state.displayedPositionMs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .trailing)

                        timelineSlider(for: state)

                        Text(format(ms: state.durationMs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .leading)
                    }
                }
            }
        }
    }

    @ViewBuilder
    var regularControlsHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            regularTitleLabel

            Spacer(minLength: 6)

            cinemaButton
                .fixedSize(horizontal: true, vertical: false)

            cinemaScreenButton
                .fixedSize(horizontal: true, vertical: false)

            menuStrip
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    var regularTitleLabel: some View {
        Text(title)
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(minWidth: 120, idealWidth: 260, maxWidth: 360, alignment: .leading)
            .accessibilityLabel(title)
    }

    var playPauseButton: some View {
        Button(action: {
            revealChrome()
            controller.togglePlayback()
            scheduleChromeHideIfNeeded()
        }) {
            Image(systemName: controller.transport.showsPausedControl ? "play.fill" : "pause.fill")
                .font(.title2.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel(controller.transport.showsPausedControl ? "Play" : "Pause")
        .accessibilityHint("Toggles playback")
    }

    var skipControls: some View {
        HStack(spacing: 8) {
            skipButton(seconds: -30)
            skipButton(seconds: -10)
            skipButton(seconds: 10)
            skipButton(seconds: 30)
        }
    }

    func skipButton(seconds: Int) -> some View {
        let isForward = seconds > 0
        let amount = abs(seconds)
        // Keep every visible skip target at least 44pt; the old 38pt regular/visionOS
        // square was too small for reliable gaze/pinch acquisition.
        let side: CGFloat = 44
        return Button {
            performRelativeSkip(seconds: seconds)
        } label: {
            Label(isForward ? "Forward \(amount) seconds" : "Back \(amount) seconds",
                  systemImage: isForward ? "goforward.\(amount)" : "gobackward.\(amount)")
                .labelStyle(.iconOnly)
                .font(.title3.weight(.semibold))
                .frame(width: side, height: side)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .disabled(!scrubStore.hasDuration)
        .accessibilityLabel(isForward ? "Skip forward \(amount) seconds" : "Skip back \(amount) seconds")
    }

    @ViewBuilder var cinemaButton: some View {
        if !CustomCinemaMode.isUserVisible {
            EmptyView()
        } else if cinemaSession.presentationState == .open {
            Button {
                revealChrome(keepVisible: true)
                Task { @MainActor in await toggleCinemaMode() }
            } label: {
                Label("Exit Cinema", systemImage: "rectangle.on.rectangle.slash")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.semibold))
                    .frame(minWidth: 112)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!cinemaSession.hasActivePlayer || cinemaSession.presentationState == .inTransition)
        } else {
            Button {
                revealChrome(keepVisible: true)
                Task { @MainActor in await toggleCinemaMode() }
            } label: {
                Label("Cinema", systemImage: "theatermasks")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.semibold))
                    .frame(minWidth: 82)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!cinemaSession.hasActivePlayer || cinemaSession.presentationState == .inTransition)
        }
    }

    @ViewBuilder var cinemaScreenButton: some View {
        if CustomCinemaMode.isUserVisible && cinemaSession.presentationState == .open {
            Button {
                openMenu(.screen)
            } label: {
                Label("Screen position", systemImage: "rectangle.arrowtriangle.2.outward")
                    .labelStyle(.iconOnly)
                    .font(.callout.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!cinemaSession.hasActivePlayer || cinemaSession.presentationState == .inTransition)
            .accessibilityLabel("Screen position")
            .help("Adjust Cinema screen position")
        }
    }

    @ViewBuilder var menuStrip: some View {
        HStack(spacing: 8) {
            ForEach(availableMenus) { menu in
                Button {
                    openMenu(menu)
                } label: {
                    Label(menu.shortTitle, systemImage: menu.systemImage)
                        .labelStyle(.titleAndIcon)
                        .font(.callout.weight(.semibold))
                        .frame(minWidth: menu.minChromeWidth)
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    func toggleCinemaMode() async {
        let coordinator = cinemaSession.transitionCoordinator
        switch coordinator.presentationState {
        case .closed:
            await coordinator.enter(
                openImmersiveSpace: {
                    switch await openImmersiveSpace(id: CustomCinemaMode.immersiveSpaceID) {
                    case .opened:
                        return .opened
                    case .userCancelled:
                        return .userCancelled
                    case .error:
                        return .failed
                    @unknown default:
                        return .failed
                    }
                },
                detachPlayerWindow: {
                    // Detach only after the generation-fenced open result succeeds. The same
                    // PlaybackController/AVPlayer remains retained by the Cinema session.
                    onClose?()
                    dismissWindow(id: CustomCinemaMode.mainWindowID)
                })
        case .open:
            guard let generation = coordinator.activeGeneration else { return }
            await coordinator.requestExit(
                generation: generation,
                request: .explicit(origin: cinemaSession.origin,
                                   hasCurrentItem: cinemaSession.item != nil),
                stageReturn: { cinemaSession.stageReturnItem(cinemaSession.item) },
                dismissImmersiveSpace: { await dismissImmersiveSpace() })
        case .inTransition:
            break
        }
    }
}

struct CinemaScreenAdjustmentView: View {
    let session: CustomCinemaSessionStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Button { session.applyReclinedScreenPreset() } label: {
                        Label("I'm reclined", systemImage: "chair.lounge")
                    }
                    .buttonStyle(.bordered)

                    Button { session.applyLyingDownScreenPreset() } label: {
                        Label("Lying down", systemImage: "bed.double")
                    }
                    .buttonStyle(.bordered)
                }

                Button { session.resetScreenAdjustment() } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
            }

            adjustmentRow(title: "Tilt",
                          valueText: formatDegrees(session.screenAdjustment.pitchDegrees),
                          lowerLabel: "Top away",
                          lowerSystemImage: "arrow.up.backward",
                          upperLabel: "Top toward",
                          upperSystemImage: "arrow.down.forward",
                          lowerAction: { session.nudgeScreenAdjustment(pitchDegrees: -2) },
                          upperAction: { session.nudgeScreenAdjustment(pitchDegrees: 2) }) {
                Slider(value: pitchBinding,
                       in: Double(CustomCinemaScreenAdjustment.pitchDegreesRange.lowerBound)...Double(CustomCinemaScreenAdjustment.pitchDegreesRange.upperBound),
                       step: 1)
            }

            adjustmentRow(title: "Height",
                          valueText: formatMeters(session.screenAdjustment.verticalDeltaMeters),
                          lowerLabel: "Lower",
                          lowerSystemImage: "arrow.down",
                          upperLabel: "Raise",
                          upperSystemImage: "arrow.up",
                          lowerAction: { session.nudgeScreenAdjustment(verticalDeltaMeters: -0.10) },
                          upperAction: { session.nudgeScreenAdjustment(verticalDeltaMeters: 0.10) }) {
                Slider(value: heightBinding,
                       in: Double(CustomCinemaScreenAdjustment.verticalDeltaRange.lowerBound)...Double(CustomCinemaScreenAdjustment.verticalDeltaRange.upperBound),
                       step: 0.05)
            }

            adjustmentRow(title: "Distance",
                          valueText: formatMeters(session.screenAdjustment.distanceDeltaMeters),
                          lowerLabel: "Closer",
                          lowerSystemImage: "minus.magnifyingglass",
                          upperLabel: "Farther",
                          upperSystemImage: "plus.magnifyingglass",
                          lowerAction: { session.nudgeScreenAdjustment(distanceDeltaMeters: -0.25) },
                          upperAction: { session.nudgeScreenAdjustment(distanceDeltaMeters: 0.25) }) {
                Slider(value: distanceBinding,
                       in: Double(CustomCinemaScreenAdjustment.distanceDeltaRange.lowerBound)...Double(CustomCinemaScreenAdjustment.distanceDeltaRange.upperBound),
                       step: 0.05)
            }

        }
    }

    private var pitchBinding: Binding<Double> {
        Binding {
            Double(session.screenAdjustment.pitchDegrees)
        } set: { newValue in
            var next = session.screenAdjustment
            next.pitchDegrees = Float(newValue)
            session.updateScreenAdjustment(next)
        }
    }

    private var heightBinding: Binding<Double> {
        Binding {
            Double(session.screenAdjustment.verticalDeltaMeters)
        } set: { newValue in
            var next = session.screenAdjustment
            next.verticalDeltaMeters = Float(newValue)
            session.updateScreenAdjustment(next)
        }
    }

    private var distanceBinding: Binding<Double> {
        Binding {
            Double(session.screenAdjustment.distanceDeltaMeters)
        } set: { newValue in
            var next = session.screenAdjustment
            next.distanceDeltaMeters = Float(newValue)
            session.updateScreenAdjustment(next)
        }
    }

    private func adjustmentRow<Control: View>(title: String,
                                              valueText: String,
                                              lowerLabel: String,
                                              lowerSystemImage: String,
                                              upperLabel: String,
                                              upperSystemImage: String,
                                              lowerAction: @escaping () -> Void,
                                              upperAction: @escaping () -> Void,
                                              @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button(action: lowerAction) {
                    Label(lowerLabel, systemImage: lowerSystemImage)
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(lowerLabel)

                control()

                Button(action: upperAction) {
                    Label(upperLabel, systemImage: upperSystemImage)
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(upperLabel)
            }
        }
    }

    private func formatDegrees(_ value: Float) -> String {
        String(format: "%+.0f°", value)
    }

    private func formatMeters(_ value: Float) -> String {
        String(format: "%+.2fm", value)
    }
}
