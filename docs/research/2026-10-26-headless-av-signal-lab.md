# Headless audio/video signal experiment

**Status:** Bounded implementation complete (`downloads/overhaul` / 1.8.0); canonical commands live in
[Headless playback testing](../HEADLESS-PLAYBACK-TESTING.md). This note retains only the unresolved
research questions tracked under [#422](https://github.com/jlipworth/Labstream/issues/422); the
full chronological iteration log lives in Git history.

## What is proven vs. unresolved

- **Proven (active tooling):** Generated SDR/stereo HLS/fMP4 and 5.1 tone fixtures run headlessly
  through `scripts/playback-regression.py`, `scripts/playback-signal-lab.py`,
  `scripts/playback-signal-matrix.py`, `scripts/playback-multichannel-lab.py`, and
  `scripts/playback-native-control.py` on macOS 27 / Xcode 27, sharing `DebugPlaybackSignalCapture`
  and `DebugPlaybackAudioTap` with the opt-in visionOS/macOS raw-URL probe.
- **Not established by this harness:** `PlaybackController` live-backend packaging, physical
  speaker output or lip sync (decoded audio arrival timestamps are not speaker timestamps), HDR/DV
  display accuracy, or universal codec acceptance.

## Remaining open research questions (#422)

1. **Seek freshness & native original-file capture:** `AVPlayerItemSampleBufferOutput` on the
   current OS-27 SDK covers decoded HLS audio only; native original-file capture and post-seek
   frame/audio freshness boundaries remain open.
2. **Absolute A/V sync:** OS-27 mixed-track audio taps capture player-mix samples with unresolved
   API timing offsets relative to video frames.
3. **Codec/packaging gaps:** Broader codec families and cross-backend real-media acceptance remain
   governed by [Media corpus testing](../MEDIA-CORPUS-TESTING.md) and hardware checks in
   `TESTING-CHECKLIST.md`.
