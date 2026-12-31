import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

// MARK: - ClientFirstPlaybackPolicyTests

@Suite struct ClientFirstPlaybackPolicyTests {
    @Test(arguments: ["copy", "directplay", "COPY"])
    func originalVideoCopyNeedsNoConsent(_ decision: String) {
        #expect(!VideoTranscodeConsentPolicy.requiresConsent(selectedQualityKbps: 0,
            approvedForCurrentItem: false, videoDecision: decision, forcesVideoEncoding: false))
    }
    @Test(arguments: ["transcode", "", "unknown"])
    func originalEncodeOrUnknownNeedsConsent(_ decision: String) {
        #expect(VideoTranscodeConsentPolicy.requiresConsent(selectedQualityKbps: 0,
            approvedForCurrentItem: false, videoDecision: decision, forcesVideoEncoding: false))
    }
    @Test func explicitOrApprovedEncodingDoesNotPromptAgain() {
        for quality in [8_000, StreamingQuality.maxTranscodedKbps] {
            #expect(!VideoTranscodeConsentPolicy.requiresConsent(selectedQualityKbps: quality,
                approvedForCurrentItem: false, videoDecision: "transcode", forcesVideoEncoding: true))
        }
        #expect(!VideoTranscodeConsentPolicy.requiresConsent(selectedQualityKbps: 0,
            approvedForCurrentItem: true, videoDecision: nil, forcesVideoEncoding: true))
        #expect(VideoTranscodeConsentPolicy.requiresConsent(selectedQualityKbps: 0,
            approvedForCurrentItem: false, videoDecision: "copy", forcesVideoEncoding: true))
    }
    let base = URL(string: "https://plex.example.internal/start.m3u8")!
    let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=70000000,VIDEO-RANGE=PQ\nchild.m3u8\n"
    @Test func hdrMediaKeepsOriginalBitsAndSameOrigin() {
        #expect(PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: master, baseURL: base,
            hdrDisplayEligible: false)?.path == "/child.m3u8")
        #expect(PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: master, baseURL: base,
            hdrDisplayEligible: true) == nil)
    }
    @Test func rejectsAmbiguousOrCrossOriginMaster() {
        for text in [master + "#EXT-X-STREAM-INF:VIDEO-RANGE=PQ\nother.m3u8",
                     master.replacingOccurrences(of: "child.m3u8", with: "https://other.example/child.m3u8"),
                     master.replacingOccurrences(of: "VIDEO-RANGE=PQ", with: "VIDEO-RANGE=SDR"),
                     master + "#EXT-X-MEDIA:TYPE=AUDIO,URI=audio.m3u8",
                     "#EXTM3U\n#EXT-X-STREAM-INF:VIDEO-RANGE=PQ\n"] {
            #expect(PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: text, baseURL: base,
                hdrDisplayEligible: false) == nil)
        }
    }
    /// #680: Plex converts HDR without tone mapping and does not declare it. The display does not matter.
    @Test(arguments: [false, true])
    func undeclaredHDROpensTheMediaPlaylistOnlyForAnHDRSource(hdrDisplayEligible: Bool) {
        let undeclared = master.replacingOccurrences(of: ",VIDEO-RANGE=PQ", with: "")
        func child(_ text: String, possible: Bool) -> String? {
            PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: text, baseURL: base,
                hdrDisplayEligible: hdrDisplayEligible, undeclaredHDRPossible: possible)?.path
        }
        #expect(child(undeclared, possible: true) == "/child.m3u8")
        #expect(child(undeclared, possible: false) == nil)
        #expect(child(undeclared + "#EXT-X-MEDIA:TYPE=AUDIO,URI=audio.m3u8", possible: true) == nil)
        #expect(child(master.replacingOccurrences(of: "=PQ", with: "=SDR"), possible: true) == nil)
        #expect(child(master, possible: true) == (hdrDisplayEligible ? nil : "/child.m3u8"))
    }
    @Test func transportProgressDeferralHasAHardDeadline() {
        #expect(PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 10, now: 25, interval: 15))
        #expect(!PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 10, now: 40, interval: 15))
        #expect(!PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 10, now: 1, interval: 15))
        #expect(!PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 10, now: .infinity, interval: 15))
        #expect(!PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 10, now: 10, interval: 0))
        // The copy lane retains its longer initial grace, but cannot defer forever either.
        #expect(PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 0, now: 90, interval: 90))
        #expect(!PlaybackStallDeadlinePolicy.allowsDeferral(waitingSince: 0, now: 180, interval: 90))
    }
    @Test func hdrAttributeMayBeFirstButExtraMediaURIsAreRejected() {
        let firstAttribute = "#EXTM3U\n#EXT-X-STREAM-INF:VIDEO-RANGE=PQ,BANDWIDTH=70000000\nchild.m3u8"
        #expect(PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: firstAttribute,
            baseURL: base, hdrDisplayEligible: false) != nil)
        #expect(PlexHLSMediaPlaylistPolicy.mediaPlaylist(in: master + "extra.m3u8",
            baseURL: base, hdrDisplayEligible: false) == nil)
    }

}

// MARK: - PlaybackBufferingPolicyTests

@Suite("Playback buffering policy")
struct PlaybackBufferingPolicyTests {
    @Test func usesSteadyStateBufferForPlexStaticAndInitialRemoteHLS() {
        let staticOrPlex = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: false,
            preferShortRemoteHLSBuffer: false)
        #expect(staticOrPlex.preferredForwardBufferSeconds == PlaybackBufferingPolicy.steadyStateForwardBufferSeconds)
        #expect(staticOrPlex.automaticallyWaitsToMinimizeStalling)
        #expect(!staticOrPlex.canUseNetworkResourcesForLiveStreamingWhilePaused)
        #expect(!staticOrPlex.usesShortRemoteHLSBuffer)

        let initialRemoteHLS = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: true,
            preferShortRemoteHLSBuffer: false)
        #expect(initialRemoteHLS.preferredForwardBufferSeconds == PlaybackBufferingPolicy.steadyStateForwardBufferSeconds)
        #expect(initialRemoteHLS.automaticallyWaitsToMinimizeStalling)
        #expect(initialRemoteHLS.canUseNetworkResourcesForLiveStreamingWhilePaused)
        #expect(!initialRemoteHLS.usesShortRemoteHLSBuffer)
    }

    /// Jellyfin copy and encode share the same seek policy. On Emby the automatic
    /// recovery exception is still limited to video copy.
    @Test(arguments: [(true, false), (false, true)])
    func reopenKeepsAutomaticRecoveryWithoutChangingOtherSettings(isEmbyVideoCopyHLS: Bool,
                                                                  isJellyfinHLS: Bool) {
        let baseline = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: true, preferShortRemoteHLSBuffer: true)
        let reopened = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: true, preferShortRemoteHLSBuffer: true,
            isEmbyVideoCopyHLS: isEmbyVideoCopyHLS,
            isJellyfinHLS: isJellyfinHLS)
        #expect(reopened.automaticallyWaitsToMinimizeStalling)
        #expect(!baseline.automaticallyWaitsToMinimizeStalling)
        #expect(reopened.preferredForwardBufferSeconds == baseline.preferredForwardBufferSeconds)
        #expect(reopened.usesShortRemoteHLSBuffer == baseline.usesShortRemoteHLSBuffer)
        #expect(reopened.canUseNetworkResourcesForLiveStreamingWhilePaused == baseline.canUseNetworkResourcesForLiveStreamingWhilePaused)
    }

    @Test func jellyfinCopyAndEncodeUseTheSameReopenSettings() {
        let copy = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: true, preferShortRemoteHLSBuffer: true,
            isJellyfinVideoCopyHLS: true)
        let encoded = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: true, preferShortRemoteHLSBuffer: true,
            isJellyfinHLS: true)
        #expect(copy == encoded)
    }

    @Test func recognizesServerEncodedHLSPlaylistURLs() {
        // Plex serves ALL playback — Direct Play / Direct Stream included — as a
        // `start.m3u8` transcode-session playlist, which is EVENT-style (live-ish to
        // AVPlayer) while the session runs. Those URLs must be classified as
        // server-encoded HLS so paused pre-buffering keeps loading (GH #195 live test:
        // Buffer ahead pinned at 0.0s while paused on a Plex Direct Stream).
        let plexSession = URL(string: "https://plex.example.internal:32400/video/:/transcode/universal/start.m3u8?protocol=hls")!
        #expect(PlaybackBufferingPolicy.isServerEncodedHLSPlaylist(url: plexSession))

        let localProxy = URL(string: "http://127.0.0.1:8888/proxy/start.m3u8")!
        #expect(PlaybackBufferingPolicy.isServerEncodedHLSPlaylist(url: localProxy))

        // Progressive/static file lanes (Jellyfin/Emby direct play + direct stream,
        // offline files) are true VOD — AVPlayer buffers them while paused natively.
        let jellyfinDirect = URL(string: "https://jf.example.internal/Videos/abc/stream.mkv?Static=true")!
        #expect(!PlaybackBufferingPolicy.isServerEncodedHLSPlaylist(url: jellyfinDirect))
        let localFile = URL(fileURLWithPath: "/tmp/movie.mp4")
        #expect(!PlaybackBufferingPolicy.isServerEncodedHLSPlaylist(url: localFile))
        #expect(!PlaybackBufferingPolicy.isServerEncodedHLSPlaylist(url: nil))
    }

    @Test func usesShortBufferOnlyForExplicitRemoteHLSSeekReopens() {
        let remoteSeekReopen = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: true,
            preferShortRemoteHLSBuffer: true)
        #expect(remoteSeekReopen.preferredForwardBufferSeconds == PlaybackBufferingPolicy.remoteHLSSeekReopenForwardBufferSeconds)
        #expect(!remoteSeekReopen.automaticallyWaitsToMinimizeStalling)
        #expect(!remoteSeekReopen.canUseNetworkResourcesForLiveStreamingWhilePaused)
        #expect(remoteSeekReopen.usesShortRemoteHLSBuffer)

        let nonRemoteLoad = PlaybackBufferingPolicy.configuration(
            isRemoteServerEncodedHLS: false,
            preferShortRemoteHLSBuffer: true)
        #expect(nonRemoteLoad.preferredForwardBufferSeconds == PlaybackBufferingPolicy.steadyStateForwardBufferSeconds)
        #expect(nonRemoteLoad.automaticallyWaitsToMinimizeStalling)
        #expect(!nonRemoteLoad.usesShortRemoteHLSBuffer)
    }
}

// MARK: - PlaybackExplanationRuntimeAudioTests

@Suite("Playback explanation runtime audio conversion")
struct PlaybackExplanationRuntimeAudioTests {
    @Test func directStreamWithRuntimeAudioMismatchBecomesAudioOnlyTranscode() {
        let explanation = PlaybackExplanation.mediaBrowser(playMethod: .directStream,
                                                           transcodeReasons: ["ContainerNotSupported"],
                                                           maxVideoBitrateKbps: 0,
                                                           dolbyVisionGuardActive: false)
        let refined = explanation.refinedWithRuntimeAudioConversion()
        #expect(refined.lane == .audioOnlyTranscode)
        #expect(refined.headline == "Video is copied; audio is converted")
        #expect(refined.evidence.contains(.init(reason: .audioTranscode, provenance: .inferred)))
    }

    @Test func otherLanesAreUnchanged() {
        let explanation = PlaybackExplanation.mediaBrowser(playMethod: .directPlay,
                                                           transcodeReasons: [],
                                                           maxVideoBitrateKbps: 0,
                                                           dolbyVisionGuardActive: false)
        #expect(explanation.refinedWithRuntimeAudioConversion() == explanation)
    }

    @Test func runtimeAudioFamilyComparison() {
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: "dts", runtimeFourCC: "aac ") == true)
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: "truehd", runtimeFourCC: "ec-3") == true)
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: "ac3", runtimeFourCC: "ac-3") == false)
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: "eac3", runtimeFourCC: "ec-3") == false)
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: "aac", runtimeFourCC: "mp4a") == false)
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: nil, runtimeFourCC: "aac ") == nil)
        #expect(PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: "dts", runtimeFourCC: nil) == nil)
    }
}

// MARK: - PlaybackFailureExplanationTests

struct PlaybackFailureExplanationTests {
    @Test(arguments: [-12889, -16830])
    func deadlinesDoNotBlameServerOrExposeCodes(code: Int) {
        let message = PlaybackFailureExplanation.message(for: NSError(domain: "CoreMediaErrorDomain", code: code))
        #expect(message == PlaybackFailureExplanation.deliveryTimeout)
        #expect(message?.contains(String(code)) == false)
        #expect(message?.contains("may") == true)
    }

    @Test(arguments: [-12906, -12910])
    func decoderFailuresExplainCompatibility(code: Int) {
        let underlying = NSError(domain: "NSOSStatusErrorDomain", code: code)
        let wrapper = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                              userInfo: [NSUnderlyingErrorKey: underlying])
        #expect(PlaybackFailureExplanation.message(for: wrapper)?.contains("could not decode") == true)
    }

    @Test(arguments: [NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet,
                      NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
                      NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
                      NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed,
                      NSURLErrorUserAuthenticationRequired])
    func networkFailuresHaveSafeActions(code: Int) {
        let error = NSError(domain: NSURLErrorDomain, code: code,
                            userInfo: [NSLocalizedDescriptionKey: "secret-token https://private.example/media"])
        let message = PlaybackFailureExplanation.message(for: error)
        #expect(message != nil)
        #expect(message?.contains("secret-token") == false)
        #expect(message?.contains("private.example") == false)
    }

    @Test func unknownDomainsAndNilStayUnclassified() {
        #expect(PlaybackFailureExplanation.message(for: nil) == nil)
        #expect(PlaybackFailureExplanation.message(for: NSError(domain: "Unrelated", code: -12910)) == nil)
        #expect(PlaybackFailureExplanation.message(for: NSError(domain: "CoreMediaErrorDomain", code: -1)) == nil)
    }

    @Test func underlyingNetworkCauseOverridesGenericFormatFailure() {
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11855,
                            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain,
                                                                    code: NSURLErrorNotConnectedToInternet)])
        #expect(PlaybackFailureExplanation.message(for: error)?.contains("connection was interrupted") == true)
    }
}

// MARK: - PlaybackFailurePolicyTests

@Suite("Playback failure policy")
struct PlaybackFailurePolicyTests {
    @Test func ignoresStaleItemFailures() {
        let snapshot = PlaybackFailureSnapshot(source: .failedToPlayToEnd,
                                               path: .remoteHLS,
                                               isCurrentItem: false,
                                               isItemReadyToPlay: false,
                                               isPlayerPlaying: false,
                                               bufferedAheadSeconds: 0,
                                               notificationErrorCode: -66681,
                                               itemErrorCode: nil,
                                               playerErrorCode: nil)

        #expect(PlaybackFailurePolicy.action(for: snapshot) == .ignoreStaleItem)
    }

    @Test func suppressesFirstBufferedRemoteHLSFailedToEndCodeOnly() {
        let snapshot = PlaybackFailureSnapshot(source: .failedToPlayToEnd,
                                               path: .remoteHLS,
                                               isCurrentItem: true,
                                               isItemReadyToPlay: true,
                                               isPlayerPlaying: true,
                                               bufferedAheadSeconds: 4.7,
                                               notificationErrorCode: -66681,
                                               itemErrorCode: nil,
                                               playerErrorCode: nil)

        #expect(PlaybackFailurePolicy.action(for: snapshot) == .ignoreRecoverableBufferedRemoteHLS)
    }

    @Test func surfacesRepeatedOrUnbufferedRemoteHLSFailures() {
        let repeated = PlaybackFailureSnapshot(source: .failedToPlayToEnd,
                                               path: .remoteHLS,
                                               isCurrentItem: true,
                                               isItemReadyToPlay: true,
                                               isPlayerPlaying: true,
                                               bufferedAheadSeconds: 4.7,
                                               notificationErrorCode: -66681,
                                               itemErrorCode: nil,
                                               playerErrorCode: nil,
                                               ignoredRecoverableFailureCount: 1)
        let unbuffered = PlaybackFailureSnapshot(source: .failedToPlayToEnd,
                                                 path: .remoteHLS,
                                                 isCurrentItem: true,
                                                 isItemReadyToPlay: true,
                                                 isPlayerPlaying: true,
                                                 bufferedAheadSeconds: 0.5,
                                                 notificationErrorCode: -66681,
                                                 itemErrorCode: nil,
                                                 playerErrorCode: nil)

        #expect(PlaybackFailurePolicy.action(for: repeated) == .surface)
        #expect(PlaybackFailurePolicy.action(for: unbuffered) == .surface)
    }

    @Test func surfacesNonNotificationAndCurrentItemFailures() {
        let statusFailed = PlaybackFailureSnapshot(source: .itemStatusFailed,
                                                   path: .remoteHLS,
                                                   isCurrentItem: true,
                                                   isItemReadyToPlay: false,
                                                   isPlayerPlaying: false,
                                                   bufferedAheadSeconds: 0,
                                                   notificationErrorCode: -66681,
                                                   itemErrorCode: -66681,
                                                   playerErrorCode: nil)
        let otherCode = PlaybackFailureSnapshot(source: .failedToPlayToEnd,
                                                path: .remoteHLS,
                                                isCurrentItem: true,
                                                isItemReadyToPlay: true,
                                                isPlayerPlaying: true,
                                                bufferedAheadSeconds: 4.7,
                                                notificationErrorCode: -1008,
                                                itemErrorCode: nil,
                                                playerErrorCode: nil)

        #expect(PlaybackFailurePolicy.action(for: statusFailed) == .surface)
        #expect(PlaybackFailurePolicy.action(for: otherCode) == .surface)
    }

    @Test func surfacesNonRemoteHLSFailures() {
        let snapshot = PlaybackFailureSnapshot(source: .failedToPlayToEnd,
                                               path: .other,
                                               isCurrentItem: true,
                                               isItemReadyToPlay: true,
                                               isPlayerPlaying: true,
                                               bufferedAheadSeconds: 4.7,
                                               notificationErrorCode: -66681,
                                               itemErrorCode: nil,
                                               playerErrorCode: nil)

        #expect(PlaybackFailurePolicy.action(for: snapshot) == .surface)
    }
}

// MARK: - PlaybackProbeSelectionTests

struct PlaybackProbeSelectionTests {
    @Test func identityAssertionsFailClosed() {
        #expect(PlaybackProbeSelection.matchesExpectedIdentity("source-A", actual: "source-A"))
        #expect(!PlaybackProbeSelection.matchesExpectedIdentity("source-A", actual: "source-a"))
        #expect(!PlaybackProbeSelection.matchesExpectedIdentity("source-A", actual: nil))
        #expect(!PlaybackProbeSelection.matchesExpectedIdentity(nil, actual: "source-A"))
        #expect(!PlaybackProbeSelection.matchesExpectedIdentity("", actual: ""))
    }

    @Test func explicitMediaBrowserIdentityDisambiguatesOnlyExactTitles() {
        let first = MediaItem(ratingKey: "A", title: "Fixture", type: "movie")
        let second = MediaItem(ratingKey: "B", title: "Fixture", type: "movie")
        func select(_ items: [MediaItem], _ id: String?) -> Int? {
            PlaybackProbeSelection.mediaBrowserItemIndex(items: items, query: "fixture", expectedItemID: id)
        }
        #expect(select([first, second], "B") == 1)
        #expect(select([second, first], "B") == 0)
        #expect(select([first, second], nil) == nil)
        #expect(select([first], nil) == 0)
        #expect(select([first, second], "") == nil)
        #expect(select([first, second], "b") == nil)
        #expect(select([first, second], "C") == nil)
        #expect(select([second, second], "B") == nil)
        #expect(select([MediaItem(ratingKey: "B", title: "Fixture Extended", type: "movie")], "B") == nil)
        #expect(select([MediaItem(ratingKey: "B", title: "Fixture", type: "show")], "B") == nil)
    }

    @Test func plexBindsExactItemAndVersionRatherThanFirstEncode() {
        let first = Media(id: 10, part: [Part(id: 100, key: "/fixture/first")])
        let intended = Media(id: 20, part: [Part(id: 200, key: "/fixture/intended")])
        func select(_ media: [Media]?, title: String = "Fixture", key: String = "42",
                    type: String = "movie") -> Int? {
            PlaybackProbeSelection.plexMediaIndex(
                item: MediaItem(ratingKey: key, title: title, type: type, media: media),
                query: "Fixture", ratingKey: "42", mediaID: 20, partID: 200)
        }
        #expect(select([first, intended]) == 1)
        #expect(select([intended, first]) == 0)
        #expect(select([first]) == nil)
        #expect(select([intended], title: "Fixture Extended") == nil)
        #expect(select([intended], key: "43") == nil)
        #expect(select([intended], type: "clip") == nil)
        #expect(select(nil) == nil)
        #expect(select([intended, intended]) == nil)
        #expect(select([Media(id: 20, part: [])]) == nil)
        #expect(select([Media(id: 20, part: first.part)]) == nil)
        #expect(select([Media(id: 20, part: intended.part + first.part)]) == nil)
    }
}

// MARK: - PlaybackProgressEvidenceTests

struct PlaybackProgressEvidenceTests {
    private func fixture() -> PlaybackProgressEvidence {
        .init(evidenceKind: "synthetic", backend: "fixture", generation: 1, holdSeconds: 60,
              stallToleranceSeconds: 10, samples: (0...60).map {
            .init(elapsedSeconds: Double($0), positionSeconds: Double($0), phase: .playing, generation: 1)
        })
    }
    @Test func sustainedProgress() { #expect(fixture().evaluate().status == .passed) }
    @Test(arguments: [PlaybackProgressEvidence.Phase.paused, .waiting, .playing])
    func threeSecondsThenFrozenFails(phase: PlaybackProgressEvidence.Phase) {
        var evidence = fixture()
        evidence.samples = evidence.samples.map {
            .init(elapsedSeconds: $0.elapsedSeconds, positionSeconds: min(3, $0.positionSeconds),
                  phase: $0.elapsedSeconds > 3 ? phase : .playing, generation: 1)
        }
        #expect(evidence.evaluate().reason == .sustainedNonprogress)
    }
    @Test func staleGenerationAndSeekAndGapsBlock() {
        var evidence = fixture()
        evidence.samples[60] = .init(elapsedSeconds: 60, positionSeconds: 60, phase: .playing, generation: 2)
        #expect(evidence.evaluate().reason == .staleGeneration)
        evidence.samples[60] = .init(elapsedSeconds: 60, positionSeconds: 600, phase: .playing, generation: 1)
        #expect(evidence.evaluate().reason == .timelineDiscontinuity)
        evidence.samples = [evidence.samples[0], evidence.samples[60]]
        #expect(evidence.evaluate().reason == .observationGap)
    }
    @Test func cancellationFailureAndInvalidNumbersNeverPass() {
        for phase in [PlaybackProgressEvidence.Phase.cancelled, .failed] {
            var evidence = fixture()
            evidence.samples[60] = .init(elapsedSeconds: 60, positionSeconds: 60, phase: phase, generation: 1)
            #expect(evidence.evaluate().status != .passed)
        }
        var evidence = fixture()
        evidence.samples[1] = .init(elapsedSeconds: 1, positionSeconds: .nan, phase: .playing, generation: 1)
        #expect(evidence.evaluate().reason == .invalidEvidence)
    }
    @Test func jsonHasOnlyContractFields() throws {
        let data = try JSONEncoder().encode(fixture())
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == Set(["schemaVersion", "evidenceKind", "backend", "generation", "holdSeconds", "stallToleranceSeconds", "samples"]))
    }
}

// MARK: - PlaybackSafetyContractTests

@Suite("Playback safety contracts")
struct PlaybackSafetyContractTests {
    @Test func itemlessReopenCloseKeepsHeldTerminalProgress() {
        let terminal = PlaybackTerminalPositionPolicy.position(
            liveClockMs: 0,
            liveClockIsTrustworthy: false,
            heldTargetMs: 127_000,
            lastTrustworthyMs: 126_500,
            savedOffsetMs: 45_000)

        #expect(terminal == 127_000)
    }

    @Test func terminalProgressFallsBackWithoutRegressingToDetachedZero() {
        let terminal = PlaybackTerminalPositionPolicy.position(
            liveClockMs: 0,
            liveClockIsTrustworthy: false,
            heldTargetMs: nil,
            lastTrustworthyMs: 126_500,
            savedOffsetMs: 45_000)

        #expect(terminal == 126_500)
    }

    @Test func explicitTrustworthySeekToStartRemainsAuthoritative() {
        let terminal = PlaybackTerminalPositionPolicy.position(
            liveClockMs: 0,
            liveClockIsTrustworthy: true,
            heldTargetMs: 127_000,
            lastTrustworthyMs: 126_500,
            savedOffsetMs: 45_000)

        #expect(terminal == 0)
    }

    @Test func mediaBrowserPlayingIsCommittedOnlyAfterAccepted2xx() async throws {
        var authority = MediaBrowserPlaybackStartAuthority()
        let request = URLRequest(url: URL(string: "https://media.example.test/Sessions/Playing")!)

        let firstAttempt = authority.event(for: .playing)
        #expect(firstAttempt == .playing)

        let rejected = MediaBrowserRequestExecutor { _ in
            (Data(), Self.httpResponse(status: 500))
        }
        do {
            _ = try await rejected.send(request)
            authority.recordAccepted(event: firstAttempt)
            Issue.record("Expected the rejected Playing request to throw")
        } catch let error as MediaBrowserRequestError {
            #expect(error == .httpStatus(500))
        }

        // A rejected send cannot reach recordAccepted, so the next coalesced heartbeat remains
        // the required Playing handshake instead of skipping ahead to Progress.
        let retryAfterFailure = authority.event(for: .buffering)
        #expect(retryAfterFailure == .playing)

        let accepted = MediaBrowserRequestExecutor { _ in
            (Data(), Self.httpResponse(status: 204))
        }
        _ = try await accepted.send(request)
        authority.recordAccepted(event: retryAfterFailure)
        #expect(authority.event(for: .playing) == .progress)
    }

    /// Servers add a play for every accepted start, so sessions opened later in the viewing by a
    /// quality change, a seek or Retry report progress (#523, #712).
    @Test(arguments: [true, false])
    func laterSessionsStartOnlyWhenNoStartWasAccepted(startAccepted: Bool) {
        var authority = MediaBrowserPlaybackStartAuthority()
        #expect(authority.event(for: .playing) == .playing)
        if startAccepted { authority.recordAccepted(event: .playing) }

        // Neither a stop nor an accepted stop counts as a start.
        #expect(authority.event(for: .stopped) == .stopped)
        authority.recordAccepted(event: .stopped)
        #expect(authority.event(for: .playing) == (startAccepted ? .progress : .playing))

        authority.recordAccepted(event: .playing)
        #expect(authority.event(for: .buffering) == .progress)
        #expect(authority.event(for: .stopped) == .stopped)
        #expect(MediaBrowserPlaybackStartAuthority().event(for: .playing) == .playing, "a new viewing starts again")
    }

    /// Emby saves the position of a session that was replaced and never stopped (#810).
    @Test func replacedSessionsAreDueUntilConfirmedOrOutOfAttempts() {
        var sessions = MediaBrowserReplacedSessions<String>()
        func due(before id: String, isFinalStop: Bool = false) -> [String] {
            sessions.takeDue(before: id, isFinalStop: isFinalStop).map { "\($0.session)@\($0.positionMs)" }
        }
        #expect(due(before: "a").isEmpty)
        sessions.recordReport("A", playSessionID: "a", positionMs: 1)
        sessions.recordReport("A", playSessionID: "a", positionMs: 2)
        #expect(due(before: "a").isEmpty, "the current session is never stopped here")

        #expect(due(before: "b") == ["A@2"], "at its own last position")
        sessions.recordReport("B", playSessionID: "b", positionMs: 9)
        #expect(due(before: "c") == ["A@2", "B@9"], "an unconfirmed stop outlives another reopen")
        sessions.recordStopped(playSessionID: "b")
        #expect(due(before: "c") == ["A@2"])
        #expect(due(before: "c").isEmpty, "three attempts at most")
        #expect(due(before: "c", isFinalStop: true) == ["A@2"], "and one more before the final stop")
        sessions.recordStopped(playSessionID: "a")

        sessions.recordReport("C", playSessionID: "c", positionMs: 10)
        sessions.recordStopped(playSessionID: "c")
        #expect(due(before: "d").isEmpty, "a session that ended with its own stop")
    }

    private static func httpResponse(status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://media.example.test/Sessions/Playing")!,
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil)!
    }
}

// MARK: - RemoteSeekModePolicyTests

@Suite("Remote seek mode policy")
struct RemoteSeekModePolicyTests {
    @Test func derivesStreamKindsWithoutProxyKnowledge() {
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: true,
                                                isPlexStreaming: false,
                                                hasRemoteStream: false,
                                                mediaBrowserPlayMethod: nil) == .localFile)
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: false,
                                                isPlexStreaming: true,
                                                hasRemoteStream: false,
                                                mediaBrowserPlayMethod: nil) == .plexStreamingHLS)
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: false,
                                                isPlexStreaming: true,
                                                isPlexVideoCopyLane: true,
                                                hasRemoteStream: false,
                                                mediaBrowserPlayMethod: nil) == .plexStreamingCopyHLS)
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: false,
                                                isPlexStreaming: false,
                                                hasRemoteStream: true,
                                                mediaBrowserPlayMethod: .directPlay) == .mediaBrowserDirectOrStatic)
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: false,
                                                isPlexStreaming: false,
                                                hasRemoteStream: true,
                                                mediaBrowserPlayMethod: .directStream) == .mediaBrowserDirectOrStatic)
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: false,
                                                isPlexStreaming: false,
                                                hasRemoteStream: true,
                                                mediaBrowserPlayMethod: .transcode) == .mediaBrowserServerEncodedHLS)
        #expect(RemoteSeekModePolicy.streamKind(isLocalFile: false,
                                                isPlexStreaming: false,
                                                hasRemoteStream: true,
                                                mediaBrowserPlayMethod: nil) == .otherRemote)
    }

    @Test func bufferedTargetsAlwaysUseNativeSeek() {
        let kinds: [RemoteSeekModePolicy.StreamKind] = [
            .localFile,
            .plexStreamingHLS,
            .plexStreamingCopyHLS,
            .mediaBrowserDirectOrStatic,
            .mediaBrowserServerEncodedHLS,
            .otherRemote,
        ]

        for kind in kinds {
            #expect(RemoteSeekModePolicy.seekMode(streamKind: kind,
                                                  targetIsWithinLoadedRange: true) == .nativeAVPlayerSeek)
        }
    }

    @Test func onlyServerEncodedHLSKindsReopenForOutOfBufferTargets() {
        #expect(RemoteSeekModePolicy.seekMode(streamKind: .plexStreamingHLS,
                                              targetIsWithinLoadedRange: false) == .reopenStreamAtTarget)
        #expect(RemoteSeekModePolicy.seekMode(streamKind: .mediaBrowserServerEncodedHLS,
                                              targetIsWithinLoadedRange: false) == .reopenStreamAtTarget)

        // GH #196: the Plex video-copy lane seeks natively even out of buffer — its VOD
        // playlist lets PMS jump the transcoder on request; a reopen breaks the session.
        #expect(RemoteSeekModePolicy.seekMode(streamKind: .plexStreamingCopyHLS,
                                              targetIsWithinLoadedRange: false) == .nativeAVPlayerSeek)
        #expect(RemoteSeekModePolicy.seekMode(streamKind: .localFile,
                                              targetIsWithinLoadedRange: false) == .nativeAVPlayerSeek)
        #expect(RemoteSeekModePolicy.seekMode(streamKind: .mediaBrowserDirectOrStatic,
                                              targetIsWithinLoadedRange: false) == .nativeAVPlayerSeek)
        #expect(RemoteSeekModePolicy.seekMode(streamKind: .otherRemote,
                                              targetIsWithinLoadedRange: false) == .nativeAVPlayerSeek)
    }
}
