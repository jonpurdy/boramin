# Working on BoraMin

- Use supported public APIs and native platform controls. Ask before introducing new custom playback/UI integrations; existing approved integrations may be maintained.
- Share code where practical, while keeping each platform's interface native. Do not change playback routing or add local-file imports incidentally.
- Keep changes focused. Preserve unrelated work and leave `_to do.txt` alone.

## Code and builds

- `Player/`: shared browsing/playback and iOS/tvOS screens. `Shared/`: iCloud. `iOS/`, `tvOS/`, and `MacOS/`: platform code/configuration. `tvOS/TopShelf/`: the tvOS Top Shelf extension, with `TopShelfSnapshot.swift` shared by the tvOS app and extension targets.
- Keep iOS and tvOS navigation, focus, and presentation in `BrowserScreen.swift` and Mac presentation in the platform screens. `Browser.swift` owns browser state and coordinates remote operations through `RemoteSession.swift`. Keep SMB operations in `SMBBrowsingService.swift`, HTTP operations in `HTTPFileService.swift`, metadata reads in `MetadataProbeService.swift`, and opt-in browser probes in `BrowserDiagnostics.swift`.
- Use `BoraMin.xcodeproj` and its three platform schemes. Keep project-definition changes in `tools/create_project.py`; regenerate only when needed. See `README.md` for prerequisites and supported targets.
- Keep signing and runtime identifiers in the ignored `Config/Identity.local.xcconfig`. Use the checked-in example for setup, and preserve existing identifier values when building for an existing installation. Set release versions and build numbers through the project generator.
- Supported build targets are Apple Silicon Mac, physical iOS and tvOS devices, and the arm64 tvOS simulator. See `README.md` for simulator dependencies and signing. Do not silently lower deployment targets to work around SDK warnings.
- Regenerate Mac icons with `swift tools/create_macos_icon.swift`, using the shared Icon Composer artwork. Preserve real transparency.
- Preserve the private `BoraMinMedia` framework boundary: its FFmpeg symbols must not override AetherEngine's. Use `tools/verify_media_linkage.py` when changing media linkage.
- Do not replace ordinary SMB cache locking with timed `try()` polling: that caused confirmed hardware VP9 stutter. See `Tests/VP9-streaming-investigation.md` before changing this path.

## Behavior to preserve

- HTTP browsing uses JSON directory listings from Caddy or nginx. Keep HTTP read-only, validate bounded `206 Partial Content` responses, and reject redirects that leave the configured origin or base path. Never fall back to a whole-file GET.
- Keep **Speed test…** in file context menus. Use a separate cancellable session that bypasses the playback cache and stops at EOF, 2048 MiB, or about ten seconds of reading. Count bytes received before the deadline, including bytes from an unfinished read. Keep SMB deletion preflight checks and preserve subtitle sidecars that match another video.
- Keep the dedicated VP9 VideoToolbox route on tvOS. Use AetherEngine for VP9 streaming on iOS and macOS. Preserve native AVKit controls where supported. File rows show detected video and audio codecs. Show Debug Info displays each codec on its own line. See [AetherEngine playback](docs/AetherEngine-playback.md) for fallback behavior and [subtitle support](docs/subtitles.md) for track matching and rendering.
- Keep saved connection IDs stable. Scope Keychain credentials by connection ID and preserve Watching and Favorites references across connection edits and sync. Unchanged checkpoints should leave Watching order intact. See [iCloud sync](docs/iCloud-sync.md).
- Preserve saved tvOS navigation and Home Screen choices. Keep Sidebar and Tab Bar native, and use Old Home in No Bar mode so all sections remain reachable. Keep folder headings and breadcrumbs fixed in No Bar mode and return focus to the originating Home tile when backing out of a section.
- Let cached thumbnails bypass the focus wait. Keep missing-thumbnail requests cancellable and respect **Throttle Background Tasks** on tvOS. Give browsing and playback priority over thumbnail generation.

## Validation and delivery

- Build affected platforms and run relevant checks. The main suite is `python3 tools/run_tests.py`; offline browser checks are `python3 tools/run_playback_probe.py browsing offline` and `python3 tools/run_playback_probe.py cancellation offline`.
- Use `python3 tools/run_tests.py --offline` when live SMB and HTTP fixtures are unavailable. Keep private fixture paths and profile IDs in the ignored `Config/PlaybackFixtures.local.json`.
- Run playback probes sequentially: they share a generated project/product. See `Tests/README.md`. Remove the generated diagnostic app afterward to avoid duplicate BoraMin copies; retain useful logs.
- Report what was actually verified. Compilation or an advancing audio clock does not prove visible video playback. Do not interrupt device playback unless requested.
- For tvOS navigation changes, check Siri Remote focus, Back, scrolling, and transitions in the affected navigation modes. Report whether each check ran on Apple TV or in the simulator, or whether verification was limited to a build.
- Never bundle or print credentials. Ignored `default_*.txt` files are local-only and must remain unused by app builds. Do not modify source media while debugging playback.
- Follow personal TestFlight notes in the ignored local folder when available. Use development builds for direct device installs. For TestFlight, use `tools/prepare_testflight.py` for signed Release archives and local exports. Save archives in Xcode’s standard Archives folder when the user wants them in Organizer. Upload only when requested. Preserve archives and dSYMs for crash symbolication during build cleanup. Development and Production iCloud data are separate. Keep source entitlements on Development.
- Publish a regular GitHub Release only once that version is available to users. BoraMin uses the latest published release tag for its launch update check. Use a local build-time version override for testing.
- Update existing docs when behavior changes. Keep personal release status in the ignored local folder and detailed test output under ignored `build/`.
