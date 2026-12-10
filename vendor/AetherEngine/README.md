# AetherEngine dependency

Source: https://github.com/superuser404notfound/AetherEngine
Pinned release: 7.79.1
Pinned revision: 1695b352f177ee58af8c93fb675cabc421724ced
License: LGPL v3 with upstream Apple Store / DRM exception, retained in LICENSE and bundled as AetherEngine-LICENSE.txt.

Only Sources/AetherEngine and its package target are included. BoraMin supplies SMB through IOReader; upstream SMB, command-line, examples and test targets are omitted. Optional package traits remain disabled. Dependencies are resolved by SwiftPM and pinned in the application's Package.resolved.

Local playback correction: SoftwarePlaybackHost parks excess VOD audio as compressed packets instead of stopping all demuxing at the decoded-audio target. The queue is limited to 4 MiB / 2,048 packets (plus one indivisible packet), drains at the existing audio lead target, and is cleared on seek or teardown. Queued audio can drain while the video packet queue is full, and new audio packets join the back of the queue even if the clock crosses the audio lead threshold during a demux read. EOF waits for queued audio. Live playback retains upstream scheduling. The patch keeps the upstream VOD video FIFO bounds and seek-generation checks, and addresses the reproducible K-Pop startup stall and the packet reordering reproduced with an AVI/MP3 episode.

BoraMin's adapter is Player/AetherMKVPlayback.swift. Existing C/FFmpeg code is linked inside BoraMinMedia.framework, exporting only media_*; this prevents its static FFmpeg symbols from overriding the engine's dynamic frameworks.

BoraMin sets the upstream engine’s maximumSubtitleAdvanceSeconds to zero to avoid the extra speculative reader for subtitle advance. Ordinary software subtitles still use the main demuxer. Upstream can open an auxiliary reader for active negative delay, OCR, or bitmap cue recovery near a seek landing.

Non-VP9 MKV and supported fallback containers use this engine automatically. Native sessions retain AVKit; alternate sessions use the public AetherPlayerSurface. See ../../docs/AetherEngine-playback.md for validation and limitations.

On tvOS, the FFmpeg audio-only host retains a bounded history of buffers accepted by the renderer. BoraMin reads the window at the renderer clock for the spectrum, including audio queued before the visualization opens. The bounded audio preview uses a separate demuxer and decoder with a clone of the custom source reader.
