# Dolby Vision P7 decoder boundary

**Status:** Active investigation ([issue #316](https://github.com/jlipworth/Labstream/issues/316)
is closed for the bounded Mac decoder-boundary isolation, while the DEBUG-only P7 HDR10-base
fallback candidate `--vp-probe-p7-hdr10-candidate` and the physical/cross-backend exit criteria
below remain open and unshipped). General HDR validation lives in
[native-hdr-validation.md](native-hdr-validation.md) and shipping invariants live in
[PLAYBACK-ARCHITECTURE.md](../PLAYBACK-ARCHITECTURE.md). The full chronological experiment log
lives in Git history.

## Verified technical findings

1. **Decoder admission gate:** On macOS 27, Plex's P7 HEVC video-copy fMP4 initialization
   (`hvc1` + `hvcC` + `dvcC` profile 7, PQ/BT.2020) fails native AVPlayer with AVFoundation `-11855`
   / VideoToolbox `-12910`. Omitting only `dvcC` from the format-description extension atoms allows
   `VTDecompressionSessionCreate` to succeed (`0`), isolating a format-description admission gate.
2. **Profiles are not interchangeable:**
   - **P5** has no HDR10-compatible base layer — keep the P5 safety guard and explicit encoding consent.
   - **P7** MEL and FEL differ (FEL carries nonzero residual data); stripping `dvcC` delivers only
     the base layer, not full P7 reproduction.
   - **P8.1** (HDR10-compatible) and **P8.4** (HLG-compatible) must not be conflated with P7.
3. **Bounded proxy prototype (`MediaSessionProxy` / `P7HDR10*`):** A DEBUG-only loopback proxy
   rewrite path exists to test stripping `dvcC` on single-variant copy playlists under opt-in probes;
   it is not enabled in Release builds or on visionOS/iOS/tvOS.

## Exit criteria before any shipping change

- Visual and HDR-signaling verification across both MEL and FEL P7 sources on physical hardware
  (visionOS, iOS/iPadOS, tvOS, macOS).
- Cross-backend validation (Plex, Jellyfin, Emby) confirming no regression to P5, P8.1, HDR10,
  seeking, or transcode-consent flows.
- Explicit product decision on whether base-layer HDR10 fallback should be offered behind a user
  choice rather than silent downgrade.
