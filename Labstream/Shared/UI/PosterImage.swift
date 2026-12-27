import SwiftUI
import PMSKit

/// Async artwork loader for Plex thumbnails / art.
///
/// Plex serves images through the photo transcoder at
/// `/photo/:/transcode?url=<encoded-image-path>&width=&height=&X-Plex-Token=`.
/// Passing the image path through the transcoder lets the server resize for us
/// (cheaper to download a poster-sized image than the full-res source).
///
/// All inputs come from `AppModel` (base URL + token). If any are missing we
/// render a neutral placeholder so the grid still lays out.
///
/// Visual polish: empty/loading state shows a soft shimmering skeleton (rather than a
/// bare spinner) and successful images fade in, so a scrolling rail never "pops" —
/// it settles. The failure/missing state shows a tasteful film glyph on a material.
struct PosterImage: View {
    /// The Plex image path, e.g. an item's `thumb` or `art` (`/library/metadata/…/thumb/…`).
    let path: String?
    /// Target render size in points; used to size the transcode request.
    var width: CGFloat = 200
    var height: CGFloat = 300
    var cornerRadius: CGFloat = DS.Radius.poster
    /// Optional request-scale override. Ordinary posters use the environment's actual display
    /// scale; decorative blurred/backdrop art can retain its explicit @1x request.
    var requestScale: CGFloat? = nil
    /// Home crops into a uniform shelf frame after fetching at the source aspect.
    var requestAspectRatio: Double? = nil
    /// SF Symbol shown when there's no artwork (or it fails). Defaults to the film glyph
    /// for video posters; music cells pass a `music.*` glyph so an art-less artist/album
    /// reads as "no cover" rather than "broken" (#111).
    var placeholderSymbol: String = "film"
    /// Decorative blurred washes pass false: a sweeping highlight under a large blur is
    /// invisible but still invalidates (and re-blurs) the layer on every shimmer tick.
    var showsLoadingShimmer: Bool = true
    #if DEBUG || PERFORMANCE_AUDIT
    /// Narrow audit role supplied only by the stable first library-grid slot.
    var measurementRole: PosterArtworkMeasurementRole?
    #endif

    @Environment(AppModel.self) private var appModel
    @Environment(\.artworkPipeline) private var artworkPipeline
    @Environment(\.displayScale) private var displayScale

    @State private var loaded: Image?
    @State private var failed = false
    /// Raised when the server moved to another address after this image failed at the old one.
    @State private var addressRetries = 0
    #if DEBUG || PERFORMANCE_AUDIT
    @State private var loadedMeasurementMilestone = false
    #endif

    var body: some View {
        Group {
            // Hide old pixels immediately on sign-out, path removal, or facade loss; do not wait
            // for the replacement task to run and clear state.
            artworkContent
        }
        // Retry transient image failures and restart when source, size, or authority changes.
        .task(id: loadKey) { await load() }
        .onChange(of: appModel.serverBaseURL) { if failed { addressRetries += 1 } }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var artworkContent: some View {
        if artworkDescriptor == nil || artworkPipeline == nil {
            placeholder
        } else if let loaded {
            loaded
                .resizable()
                .aspectRatio(contentMode: .fill)
                .transition(.opacity)
                #if DEBUG || PERFORMANCE_AUDIT
                .macLoadedArtworkMeasurementMilestone(loadedMeasurementMilestone)
                #endif
        } else if failed {
            placeholder
        } else {
            skeleton
        }
    }

    private func load() async {
        loaded = nil
        failed = false
        #if DEBUG || PERFORMANCE_AUDIT
        loadedMeasurementMilestone = false
        #endif
        guard let descriptor = artworkDescriptor,
              let artworkPipeline else { return }

        #if DEBUG || PERFORMANCE_AUDIT
        let claimedMeasurementTarget = measurementRole == .coldFirstPoster
            && ArtworkMeasurementTargetGate.processLifetime.claim()
        var attempts = 0
        var completed = false
        let span = PerformanceInstrumentation.begin(.artworkLoad,
                                                     backend: artworkBackendLabel,
                                                     fields: [
                                                        "width": Int(width),
                                                        "height": Int(height),
                                                        "pixel_width": pixelDimensions.width,
                                                        "pixel_height": pixelDimensions.height,
                                                     ])
        defer {
            if !completed {
                var fields: [String: Any] = ["attempts": attempts]
                if claimedMeasurementTarget {
                    fields["scoped"] = 1
                    fields["milestone"] = "library_first_poster"
                }
                span.end(result: Task.isCancelled ? "cancelled" : "failure",
                         fields: fields)
            }
        }
        #endif

        var lastAddress = appModel.serverBaseURL
        for attempt in 0..<3 {
            #if DEBUG || PERFORMANCE_AUDIT
            attempts = attempt + 1
            #endif
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(300 << attempt))
            }
            guard !Task.isCancelled else { return }
            do {
                // The server's address can change between attempts. The image's identity does not.
                lastAddress = appModel.serverBaseURL
                let descriptor = currentAddress(for: descriptor)
                let response = try await artworkPipeline.fetch(descriptor)
                try Task.checkCancellation()
                // `.task(id:)` requests cancellation when identity changes, but the transport may
                // not cooperate. Fence publication against the exact current backend authority,
                // purpose, source, and size as well as the Task cancellation bit.
                guard PosterLoadPublicationPolicy.canPublish(
                    expectedIdentity: descriptor.taskIdentity,
                    currentIdentity: artworkDescriptor?.taskIdentity,
                    expectedPipeline: artworkPipeline,
                    currentPipeline: self.artworkPipeline,
                  isCancelled: Task.isCancelled) else { return }
                #if DEBUG || PERFORMANCE_AUDIT
                completed = true
                var fields: [String: Any] = [
                    "attempts": attempts,
                    "bytes": response.byteCount,
                    "status": response.statusCode,
                    "width": Int(width),
                    "height": Int(height),
                    "pixel_width": pixelDimensions.width,
                    "pixel_height": pixelDimensions.height,
                    "delivery": response.delivery.rawValue,
                ]
                if claimedMeasurementTarget {
                    fields["scoped"] = 1
                    fields["milestone"] = "library_first_poster"
                }
                span.end(fields: fields)
                withAnimation(.easeOut(duration: 0.35)) {
                    loaded = Image(decodedImage: response.image)
                    loadedMeasurementMilestone = claimedMeasurementTarget
                }
                #else
                withAnimation(.easeOut(duration: 0.35)) {
                    loaded = Image(decodedImage: response.image)
                }
                #endif
                return
            } catch is CancellationError {
                return
            } catch let error as ArtworkPipelineError where error.isDefinitiveClientFailure {
                break // missing/forbidden art — don't hammer
            } catch {
                continue // transient (timeout, reset under burst load) — retry
            }
        }
        guard PosterLoadPublicationPolicy.canPublish(
            expectedIdentity: descriptor.taskIdentity,
            currentIdentity: artworkDescriptor?.taskIdentity,
            expectedPipeline: artworkPipeline,
            currentPipeline: self.artworkPipeline,
            isCancelled: Task.isCancelled) else { return }
        failed = true
        // The server moved during the last attempt, before there was a failure to retry.
        if appModel.serverBaseURL != lastAddress { addressRetries += 1 }
    }

    #if DEBUG || PERFORMANCE_AUDIT
    private var artworkBackendLabel: String {
        MediaArtwork.backendLabel(for: path)
    }
    #endif

    /// Neutral fallback when there's no artwork or it fails to load.
    private var placeholder: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.regularMaterial)
            .overlay {
                Image(systemName: placeholderSymbol)
                    .font(.system(size: min(width, height) * 0.22))
                    .foregroundStyle(.secondary)
            }
    }

    /// Shimmering load skeleton: a material fill with a slow sweeping highlight so a
    /// rail filling in feels alive rather than stalled.
    private var skeleton: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.regularMaterial)
            .overlay {
                if showsLoadingShimmer {
                    ShimmerView().clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            }
    }

    /// Build the `/photo/:/transcode` URL for `path` at the requested size.
    private var loadKey: PosterLoadKey {
        PosterLoadKey(identity: artworkDescriptor?.taskIdentity,
                      pipelineIdentity: artworkPipeline.map(ObjectIdentifier.init),
                      addressRetries: addressRetries)
    }

    /// The same image at the server's address right now.
    private func currentAddress(for descriptor: ArtworkRequestDescriptor) -> ArtworkRequestDescriptor {
        guard let latest = artworkDescriptor,
              latest.taskIdentity == descriptor.taskIdentity else { return descriptor }
        return latest
    }

    /// Authenticated, non-loggable descriptor for `path` at the requested pixel size.
    private var artworkDescriptor: ArtworkRequestDescriptor? {
        MediaArtwork.descriptor(path: path,
                                appModel: appModel,
                                pixelWidth: pixelDimensions.width,
                                pixelHeight: pixelDimensions.height)
    }

    private var pixelDimensions: (width: Int, height: Int) {
        MediaArtwork.pixelDimensions(width: width,
                                     height: requestAspectRatio.map { width / CGFloat($0) } ?? height,
                                     displayScale: displayScale,
                                     requestScale: requestScale)
    }
}

#if DEBUG || PERFORMANCE_AUDIT
private extension View {
    /// This literal exists only on the decoded Image branch after the process-lifetime target
    /// gate succeeds. Skeletons, placeholders, failures, and later loads expose no marker.
    @ViewBuilder
    func macLoadedArtworkMeasurementMilestone(_ isTarget: Bool) -> some View {
        #if os(macOS)
        if isTarget {
            accessibilityIdentifier("performance.mac.library-grid.first-poster.loaded")
        } else {
            self
        }
        #else
        self
        #endif
    }
}
#endif

private struct PosterLoadKey: Hashable {
    let identity: ArtworkTaskIdentity?
    let pipelineIdentity: ObjectIdentifier?
    let addressRetries: Int
}

/// Thread-safe process-lifetime admission for the single cold first-poster attempt. Claiming before
/// the span starts labels that attempt's success, failure, or cancellation consistently and prevents
/// a recreated first-slot view from hiding an earlier terminal result behind a later success.
#if DEBUG || PERFORMANCE_AUDIT
final class ArtworkMeasurementTargetGate: @unchecked Sendable {
    static let processLifetime = ArtworkMeasurementTargetGate()

    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
#endif

/// Pure publication fence shared by success and terminal failure. Cancellation is advisory for
/// transports, so publication also requires the exact current descriptor and facade instance.
enum PosterLoadPublicationPolicy {
    static func canPublish(expectedIdentity: ArtworkTaskIdentity,
                           currentIdentity: ArtworkTaskIdentity?,
                           expectedPipeline: ArtworkPipeline,
                           currentPipeline: ArtworkPipeline?,
                           isCancelled: Bool) -> Bool {
        !isCancelled
            && currentIdentity == expectedIdentity
            && currentPipeline === expectedPipeline
    }
}

/// A reusable animated shimmer overlay used by loading skeletons. A diagonal
/// highlight sweeps across translucently, the standard "content is on its way" cue.
struct ShimmerView: View {
    static let leaseDelay: Duration = .milliseconds(300)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.artworkShimmerClock) private var shimmerClock
    @State private var subscribedClock: ArtworkShimmerClock?
    @State private var subscription: ArtworkShimmerClock.Subscription?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            if !reduceMotion, let shimmerClock {
                // Read the shared phase only once leased: an unleased skeleton (still inside
                // its lease delay) parks the highlight off-screen and is not invalidated by
                // every clock tick.
                shimmerGradient(highlightOpacity: 0.18)
                .frame(width: w * 1.4)
                .offset(x: (subscription == nil ? -1 : shimmerClock.phase) * w * 1.6)
            } else {
                shimmerGradient(highlightOpacity: 0.10)
                .frame(width: w * 1.4)
                .offset(x: -0.2 * w)
            }
        }
        .allowsHitTesting(false)
        .task {
            // Skeletons replaced quickly — cache hits, fast responses, cells flung past — never
            // lease the 60 Hz clock at all; only a genuinely pending load starts the sweep.
            try? await Task.sleep(for: Self.leaseDelay)
            guard !Task.isCancelled else { return }
            updateSubscription()
        }
        .onDisappear { releaseSubscription() }
        .onChange(of: reduceMotion) { _, _ in updateSubscription() }
    }

    private func shimmerGradient(highlightOpacity: Double) -> LinearGradient {
        LinearGradient(
            colors: [.clear, .white.opacity(highlightOpacity), .clear],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private func updateSubscription() {
        if subscribedClock !== shimmerClock || reduceMotion {
            releaseSubscription()
        }
        guard subscription == nil, let shimmerClock else { return }
        subscription = shimmerClock.subscribe(reduceMotion: reduceMotion)
        if subscription != nil {
            subscribedClock = shimmerClock
        }
    }

    private func releaseSubscription() {
        if let subscription {
            subscribedClock?.unsubscribe(subscription)
        }
        subscription = nil
        subscribedClock = nil
    }
}
