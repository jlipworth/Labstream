import PMSKit
import SwiftUI
import Testing
@testable import Labstream

/// #331: the Stats signal chain presents existing diagnostics without changing their
/// meaning. Color/`converted` means only "the server changed this stream"; problems are only
/// real stalls; the expanded view keeps every row the old grid showed; Copy stays private.
@MainActor
struct PlaybackStatsSummaryTests {
    private func base() -> PlaybackDiagnostics {
        let d = PlaybackDiagnostics()
        d.sourceResolution = "3840×2160"
        d.sourceWidth = 3840
        d.sourceHeight = 2160
        d.videoCodec = "hevc"
        d.audioCodec = "truehd"
        d.sourceAudioProfile = "atmos"
        d.sourceAudioChannels = 8
        d.audioFormatText = "Dolby TrueHD Atmos 7.1"
        d.sourceBitrateKbps = 58_200
        d.connectionHost = "192.168.1.20:32400"
        d.playbackExplanation = .plex(decision: nil, maxVideoBitrateKbps: 0,
                                      subtitleBurnRequested: false, dolbyVisionGuardActive: false)
        return d
    }

    private func rows(_ summary: PlaybackStatsSummary) -> [PlaybackStatsSummary.Row] {
        PlaybackStatsSummary.Section.allCases.flatMap { summary.groups(for: $0) }.flatMap(\.rows)
    }

    /// #654: every surface agrees that nothing is playing, and none of them names a method.
    private func expectNeutral(_ summary: PlaybackStatsSummary, title: String) {
        #expect(summary.path.title == title)
        #expect(summary.path.color(for: .dark) == .gray)
        #expect(summary.path.color(for: .light) == .gray)
        #expect(rows(summary).first { $0.label == "Mode" }?.value == title)
        #expect(summary.accessibilitySummary.hasPrefix(title + ". "))
        #expect(summary.copyText.contains("\n\(title) — "))
        #expect(summary.copyText.contains("Mode: \(title)"))
        #expect(summary.device == .init(video: .init(value: "—"), hdr: .init(value: "—"),
                                        audio: .init(value: "—")))
        #expect(summary.bitrate.value == "—")
        for text in [summary.copyText, summary.accessibilitySummary] {
            for claim in ["Direct", "original file", "Original", "copied", "same streams", "video copy"] {
                #expect(!text.contains(claim), "\(title) still says \(claim)")
            }
        }
    }

    @Test func nothingIsClaimedBeforeADeliveryMethodIsChosen() {
        let d = PlaybackDiagnostics()
        expectNeutral(.make(d), title: "Not playing yet")
        #expect(PlaybackStatsSummary.make(d).source.hdr.value == "—") // Unknown file, not SDR.
        d.videoTranscodeConsent.generation = 1
        expectNeutral(.make(d), title: "Waiting for permission to transcode")
        d.videoTranscodeConsent.generation = nil
        expectNeutral(.make(d), title: "Not playing yet")
    }

    @Test func aChosenMethodReplacesTheNeutralState() {
        let d = PlaybackDiagnostics()
        let item = MediaItem(ratingKey: "item", title: "Test", type: "movie")
        d.applyStatic(item: item, decision: nil, server: nil, targetBitrateKbps: 0)
        #expect(PlaybackStatsSummary.make(d).path == .direct)
        #expect(rows(.make(d)).first { $0.label == "Mode" }?.value == "Direct")
        d.applyMediaBrowserSource(.init(videoCodec: "av1"), playMethod: .transcode,
                                  transcodeReasons: ["VideoCodecNotSupported"])
        #expect(PlaybackStatsSummary.make(d).path == .encode)
        #expect(rows(.make(d)).first { $0.label == "Mode" }?.value == "Transcoding")
    }

    @Test func clearingTheMethodLeavesNoOldAnswerButKeepsTheSourceFile() {
        let d = base()
        d.modeText = "Direct Play"
        d.decisionText = "video copy · audio copy"
        d.dvGuardReason = "DV P5 guard"
        d.sourceHDRFormat = .hdr10
        d.targetBitrateKbps = 0
        d.isTranscoding = true
        d.indicatedBitrateKbps = 58_200
        d.applyRuntimeHDRProbe(.init(containsHDRVideo: true, transferFunction: "PQ",
                                     eligibleForHDRPlayback: true, sawVideoFormatDescriptions: true,
                                     videoCodecFourCC: "hvc1", audioCodecFourCC: "ec-3", audioChannels: 6))
        d.deliveredWidth = 3840
        d.deliveredHeight = 2160
        d.clearDelivery()
        let summary = PlaybackStatsSummary.make(d)
        expectNeutral(summary, title: "Not playing yet")
        #expect(summary.source.video.value == "4K HEVC")
        #expect(!rows(summary).contains { ["Decision", "Reasons", "Stream signal", "Codec"].contains($0.label) })
        #expect(d.runtimeEligibleForHDR == true) // A display fact, not part of the old stream.
        #expect(d.isTranscoding) // The subtitle prompt still knows encoding was already accepted.
    }

    @Test func audioOutputRowNamesTheSystemRoute() {
        #expect(PlaybackAudioOutput.label(channels: 6, connection: "HDMI") == "5.1 \u{00B7} HDMI")
        #expect(PlaybackAudioOutput.label(channels: 2, connection: nil) == "Stereo")
        #expect(PlaybackAudioOutput.label(channels: 8, connection: "HDMI") == "7.1 \u{00B7} HDMI")
        #expect(PlaybackAudioOutput.label(channels: 4, connection: nil) == "4 channels")
        #expect(PlaybackAudioOutput.label(channels: 0, connection: "HDMI") == nil)

        var tracks = PlaybackStatsSummary.Tracks()
        tracks.audioOutput = "5.1 \u{00B7} HDMI"
        let rows = PlaybackStatsSummary.make(base(), tracks: tracks).audio[0].rows
        #expect(rows.last == .init(label: "Output", value: "5.1 \u{00B7} HDMI"))
        #expect(!PlaybackStatsSummary.make(base()).audio[0].rows.contains { $0.label == "Output" })
    }

    @Test func directPlayDeliversTheSourceUnchanged() {
        let d = base()
        d.playbackExplanation = .plex(decision: nil, maxVideoBitrateKbps: 0,
                                      subtitleBurnRequested: false, dolbyVisionGuardActive: false)
        d.bufferedAheadSeconds = 42
        let summary = PlaybackStatsSummary.make(d)
        #expect(summary.path == .direct)
        #expect(summary.reason == "Playing the original file")
        #expect(summary.source.video.value == "4K HEVC")
        #expect(summary.source.audio.value == "TrueHD Atmos")
        #expect(summary.device == summary.source)
        #expect(![summary.device.video, summary.device.hdr, summary.device.audio].contains { $0.converted })
        #expect(summary.bitrate.value == "58.2 Mbps")
        #expect(summary.bitrate.context == "Original")
        #expect(summary.buffer.value == "42 s")
        #expect(summary.buffer.context == "No stalls")
        #expect(!summary.buffer.isProblem)
        #expect(summary.connection.value == "Local")
    }

    @Test func encodeMarksOnlyServerConvertedStreamsFromRuntimeFacts() {
        let d = base()
        d.playbackExplanation = .plex(decision: nil, maxVideoBitrateKbps: 20_000,
                                      subtitleBurnRequested: false, dolbyVisionGuardActive: false,
                                      decisionUnavailableMeansTranscode: true)
        d.plexAudioDecision = "copy"
        d.targetBitrateKbps = 20_000
        d.indicatedBitrateKbps = 20_000
        d.deliveredWidth = 1920
        d.deliveredHeight = 1080
        d.applyRuntimeHDRProbe(.init(containsHDRVideo: false, transferFunction: nil,
                                     eligibleForHDRPlayback: true, sawVideoFormatDescriptions: true,
                                     videoCodecFourCC: "avc1"))
        d.stalls = 1
        let summary = PlaybackStatsSummary.make(d)
        #expect(summary.path == .encode)
        #expect(summary.reason == "Labstream requested a 20 Mbps quality cap")
        #expect(summary.device.video == .init(value: "1080p H.264", converted: true))
        #expect(summary.device.hdr == .init(value: "SDR", converted: true))
        // Plex says audio is copied: the device receives the source audio, uncolored.
        #expect(summary.device.audio == .init(value: "TrueHD Atmos", converted: false))
        #expect(summary.bitrate.value == "20 Mbps")
        #expect(summary.bitrate.context == "from 58.2")
        #expect(summary.buffer.context == "1 stall")
        #expect(summary.buffer.isProblem)
    }

    @Test func encodeBeforeRuntimeFactsDoesNotGuessTheOutput() {
        let d = base()
        d.playbackExplanation = .plex(decision: nil, maxVideoBitrateKbps: 8_000,
                                      subtitleBurnRequested: false, dolbyVisionGuardActive: false,
                                      decisionUnavailableMeansTranscode: true)
        d.plexAudioDecision = "transcode"
        let summary = PlaybackStatsSummary.make(d)
        #expect(summary.device.video == .init(value: "—", converted: true))
        #expect(summary.device.hdr == .init(value: "—", converted: true))
        #expect(summary.device.audio == .init(value: "Converted", converted: true))
    }

    @Test func audioOnlyCopyConvertsAudioAndReportsTheObservedFormat() {
        let d = base()
        d.playbackExplanation = .mediaBrowser(playMethod: .transcode,
                                              transcodeReasons: ["AudioCodecNotSupported"],
                                              maxVideoBitrateKbps: 0, dolbyVisionGuardActive: false)
        d.applyRuntimeHDRProbe(.init(containsHDRVideo: false, transferFunction: nil,
                                     eligibleForHDRPlayback: true, sawVideoFormatDescriptions: false,
                                     videoCodecFourCC: nil, audioCodecFourCC: "ec-3", audioChannels: 6))
        let summary = PlaybackStatsSummary.make(d)
        #expect(summary.path == .copy)
        #expect(summary.device.video == .init(value: "4K HEVC", converted: false))
        #expect(summary.device.audio == .init(value: "E-AC-3 5.1", converted: true))
        #expect(summary.audioTrack.context == "E-AC-3 5.1")
    }

    @Test func observedCopyThatLosesDolbyVisionIsFlagged() {
        let d = base()
        d.sourceHDR = VideoHDRMetadata.classify(
            colorTransfer: "smpte2084", colorPrimaries: "bt2020", colorSpace: nil, colorRange: nil,
            bitDepth: 10,
            dolbyVision: VideoDolbyVisionInfo(profile: 8, level: nil, blCompatibilityID: 1,
                                              rpuPresent: nil, elPresent: nil, blPresent: nil),
            hdr10PlusPresent: nil, rangeDescribesHDR: true)
        d.playbackExplanation = PlaybackExplanation(
            lane: .directStream, evidence: [.init(reason: .videoCopy, provenance: .serverReported)])
        #expect(PlaybackStatsSummary.make(d).device.hdr == .init(value: "DV P8", converted: false))
        d.applyRuntimeHDRProbe(.init(containsHDRVideo: true, transferFunction: "PQ",
                                     eligibleForHDRPlayback: true, sawVideoFormatDescriptions: true,
                                     videoCodecFourCC: "hvc1"))
        #expect(PlaybackStatsSummary.make(d).device.hdr == .init(value: "HDR PQ", converted: true))
    }

    @Test func proxiedThroughputIsNotPresentedAsNetworkSpeed() {
        let d = base()
        d.playbackExplanation = PlaybackExplanation(
            lane: .directStream, evidence: [.init(reason: .videoCopy, provenance: .serverReported)])
        d.observedBitrateState = .localProxy
        #expect(PlaybackStatsSummary.make(d).connection.context == "Not measured")
        d.observedBitrateState = .active
        d.observedBitrateKbps = 18_400
        let connection = PlaybackStatsSummary.make(d).connection
        #expect(connection.context == "18.4 Mbps")
        #expect(connection.contextSymbol == "arrow.down")
    }

    @Test func routeIsNamedOnlyWhenTheHostProvesIt() {
        typealias Route = PlaybackConnectionRoute
        #expect(Route.classify(host: "Local file") == .downloaded)
        #expect(Route.classify(host: "192.168.1.20:32400") == .local)
        #expect(Route.classify(host: "10.0.0.5") == .local)
        #expect(Route.classify(host: "172.20.1.1:8096") == .local)
        #expect(Route.classify(host: "[fe80::1]:32400") == .local)
        #expect(Route.classify(host: "nas.local:8096") == .local)
        #expect(Route.classify(host: "192-168-1-20.0123abcd.plex.direct:32400") == .local)
        #expect(Route.classify(host: "198-51-100-7.0123abcd.plex.direct:32400") == .remote)
        #expect(Route.classify(host: "198.51.100.7:32400") == .remote)
        #expect(Route.classify(host: "media.example.com") == .unknown)
        #expect(Route.classify(host: "—") == .unknown)
    }

    @Test func resolvedAddressClassifiesAgainstDeviceInterfaces() {
        typealias R = PlaybackConnectionRouteResolver
        func a(_ s: String) -> R.Address { R.Address(literal: s)! }
        let wifi = R.Interface(name: "en0", address: a("192.168.1.30"), netmask: a("255.255.255.0"))
        let tailscale = R.Interface(name: "utun4", address: a("100.101.102.103"),
                                    netmask: a("255.255.255.255"))
        let systemTunnel = R.Interface(name: "utun0", address: a("fe80::1"),
                                       netmask: a("ffff:ffff:ffff:ffff::"))

        // Same physical subnet, loopback.
        #expect(R.classify(a("192.168.1.20"), interfaces: [wifi, tailscale]) == .local)
        #expect(R.classify(a("127.0.0.1"), interfaces: []) == .local)
        // A name published for a Tailscale address (IPv4 CGNAT or Tailscale IPv6).
        #expect(R.classify(a("100.88.1.2"), interfaces: [wifi, tailscale]) == .vpn)
        #expect(R.classify(a("fd7a:115c:a1e0::12"), interfaces: [wifi]) == .vpn)
        // The home LAN reached from elsewhere through a subnet router.
        #expect(R.classify(a("10.0.0.20"), interfaces: [wifi, tailscale]) == .vpn)
        // Another private subnet with no VPN up (a routed home VLAN); system-only link-local
        // tunnels do not count as a VPN.
        #expect(R.classify(a("10.0.0.20"), interfaces: [wifi, systemTunnel]) == .local)
        #expect(R.classify(a("198.51.100.7"), interfaces: [wifi, tailscale]) == .remote)
    }

    @Test func resolverKeepsHostOnlyAnswersItCannotImprove() async {
        #expect(await PlaybackConnectionRouteResolver.resolve(host: "Local file") == .downloaded)
        #expect(await PlaybackConnectionRouteResolver.resolve(host: "—") == .unknown)
        #expect(await PlaybackConnectionRouteResolver.resolve(host: "127.0.0.1:32400") == .local)
        #expect(await PlaybackConnectionRouteResolver.resolve(host: "198.51.100.7:32400") == .remote)
    }

    @Test func resolvedRouteReplacesHostOnlyClassification() {
        let d = base()
        d.connectionHost = "media.example.com:32400"
        #expect(PlaybackStatsSummary.make(d).connection.value == "Unknown")
        #expect(PlaybackStatsSummary.make(d, route: .vpn).connection.value == "VPN")
    }

    @Test func expandedViewKeepsEveryLegacyStatsRow() {
        let d = base()
        d.decisionText = "video transcode · audio copy"
        d.indicatedAverageBitrateKbps = 17_000
        d.averageVideoBitrateKbps = 16_000
        d.sourceHDRFormat = .hdr10
        let summary = PlaybackStatsSummary.make(d)
        let labels = PlaybackStatsSummary.Section.allCases
            .flatMap { summary.groups(for: $0) }.flatMap(\.rows).map(\.label)
        for legacy in ["Mode", "Summary", "Decision", "Reasons", "Format", "Resolution", "Container",
                       "HDR", "Stream signal", "Display", "Source", "Target", "Observed",
                       "Indicated", "Indicated avg", "Avg video", "Dropped frames", "Stalls",
                       "Buffer ahead", "Keep up", "Route"] {
            #expect(labels.contains(legacy), "missing \(legacy)")
        }
        // The old Connection row showed host:port; the player UI now names only the route.
        let values = PlaybackStatsSummary.Section.allCases
            .flatMap { summary.groups(for: $0) }.flatMap(\.rows).map(\.value)
        #expect(!values.contains { $0.contains("192.168.1.20") })
    }

    @Test func copyTextOmitsServerAddressAndTrackTitles() {
        let d = base()
        let summary = PlaybackStatsSummary.make(
            d, tracks: .init(audioName: "Commentary track", subtitleName: "Forced signs",
                             subtitlesOff: false))
        let text = summary.copyText
        #expect(!text.contains("192.168.1.20"))
        #expect(!text.contains("Commentary track"))
        #expect(!text.contains("Forced signs"))
        #expect(text.contains("Server file: 4K HEVC"))
        #expect(text.contains("Dropped frames: 0"))
        #expect(summary.audioTrack.value == "Commentary track") // on screen only
    }

    @Test func bitrateAndBufferFormatting() {
        typealias F = PlaybackStatsSummary.Format
        #expect(F.bitrate(20_000) == "20 Mbps")
        #expect(F.bitrate(58_240) == "58.2 Mbps")
        #expect(F.bitrate(850) == "850 kbps")
        #expect(F.bitrate(0) == "—")
        #expect(F.bitrateNumber(58_200) == "58.2")
        #expect(F.seconds(9.54) == "9.5 s")
        #expect(F.seconds(42.4) == "42 s")
        #expect(F.resolutionName(width: 1920, height: 800) == "1080p")
        #expect(F.resolutionName(width: 3840, height: 1600) == "4K")
        #expect(F.resolutionName(width: 720, height: 480) == "480p")
    }
}
