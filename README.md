# BoraMin

Test Flight: [here](https://testflight.apple.com/join/9WQzbHVj)

bo-ra! (보라!) == Look! (Korean)  
Min = minimal

A native SMB and HTTP(S) video player for Apple TV, iPhone, and Mac. Stream from a NAS or other remote server, save favorite folders, and resume unfinished videos across devices using iCloud.

No metadata: this is not Plex or Infuse. It doesn't look up IMDB info or match files to shows. It shows full filenames and the actual contents of SMB/HTTP folders.

Hardware VP9 playback: for those of us with older Apple TVs (like 4K 2nd Gen (2021)), the CPU is not fast enough for playback of 4K 60fps HDR videos. Aside from YouTube (due to an entitlement), until a few months ago it was impossible for tvOS apps to use the hardware decoder. It is possible now and BoraMin supports this.

![Screenshot of BoraMin tvOS](screenshots/boramin-tvos-1.png)
![Screenshot of BoraMin tvOS](screenshots/boramin-tvos-2.png)

## Features

Use the bottom tab bar on iOS or the sidebar on tvOS to switch between Favorites, Watching, Connections, and Settings. On tvOS, BoraMin launches on the **Home** screen. Choose **Sidebar** or **No Bar** in **Settings → Developer → Navigation Style**. Sidebar is the default, including for installs that previously used Tab Bar. With **No Bar**, choose a section from Home and press Back at the section root to return to its tile. On iOS, SMB and HTTP folder lists show the current folder name in the title and include a row for going back or up one level. On tvOS, use Siri Remote Back or the **‹ Parent** row to go up one level. Favorites and Connections open folder levels as navigation screens and keep their listings while you browse deeper. Going Back shows the parent listing and refreshes it. Switching away from Favorites or Connections resets that tab to its root list. At the top level of a tab, Back from the sidebar returns to BoraMin Home. On tvOS, folder headings and breadcrumbs are left-aligned. In **No Bar**, library section titles and folder headings with breadcrumbs stay fixed above the scrolling rows. In Sidebar mode, the folder heading scrolls with the list. Settings uses the full content width and displays descriptions below their controls.

- **No metadata:** this is not Plex or Infuse. It doesn't look up IMDB info or match files to shows.
- **Connections:** save SMB shares/folders or HTTP(S) as connections. Connections open on demand and reconnect for browsing when needed. For a self-signed HTTPS server, enable **Allow Untrusted Certificate** when adding or editing the connection. The hostname and certificate dates still have to be valid. This setting syncs with the connection through iCloud. Use it only on a trusted network.
- **Favorites:** save folder/share paths. Favorite selected folders for quick access. On tvOS, Favorites and Connections show the parent path as a breadcrumb above the current folder heading.
- **Home Screen (tvOS):** In **Settings → Developer → Home Screen**, choose **Old** for the four-button layout or **New** for horizontal shelves of Favorites and Currently Watching. Old is the default and is always used in **No Bar** mode.
- **Search:** find videos and folders by name across saved connections, shares, and subfolders. Results appear as folders are scanned. You can cancel at any time, and unavailable locations are skipped. Open **Search…** from a connection, favorite, or folder’s context menu. Search starts at that location, and **Search All Connections** broadens the scope.
- **Video thumbnails:** Enable **Show Thumbnails** in Settings to display thumbnails for visible videos in folder lists and Watching. This setting is off by default. On Apple TV, **Settings → Developer → Throttle Background Tasks** is on by default. It loads cached thumbnails as rows become visible and starts missing thumbnails one at a time after 400 ms without a focus change. Turning it off allows up to two thumbnail jobs at a time without the focus wait.
- **Thumbnail cache:** While **Show Thumbnails** is on, **Clear Thumbnail Cache** shows the local cache size and clears the cache when selected. Turning **Show Thumbnails** off also clears the cache. On Apple TV these actions also clear images published to Top Shelf. Top Shelf artwork and snapshot files are published in the background.
- **iCloud sync:** synchronize saved connections, credentials, favorites, and playback positions of watching videos.
- **Watching → Currently Watching:** resume unfinished videos from their saved positions. On Apple TV, choose **Recently Viewed** at the bottom of the **Watching** list to open completed videos.
- **Watching → Recently Viewed:** replay completed videos, ordered by completion time. Recently Viewed syncs through iCloud. Choose **Mark as Watched** from a video’s context menu to add it without playing it. Saving a resume position during a replay moves the video back to Currently Watching. Use **Reset Playback** in the context menu to clear its watched status. Completed videos show a checkmark on their film icon in folder lists.
- **Codec labels:** File lists show the detected video codec and the first audio codec. A suffix such as `AAC +2` means two more audio tracks are available. On Mac, folder listings and both Watching tables show **Codecs**, **Duration**, and **Size** in separate columns. On Apple TV, folder listings, Currently Watching, and Recently Viewed show codecs above duration and size when **Show Thumbnails** is on. With thumbnails off, all three appear on one line. **Show Debug Info** shows each codec on its own line during playback.
- **Column sorting (Mac):** Click a column header in folder listings, Favorites, Currently Watching, or Recently Viewed to sort that table. Click again to reverse the order. Sorting applies only to the current view and does not sync through iCloud.
- **Long filenames (tvOS):** Files and Watching keep unfocused filenames on one line. When a filename expands on focus, the row highlight grows with it.
- **Folder sorting (tvOS):** choose **List View sort by…** in Settings to sort folder contents by filename or date. Date uses SMB creation time when available and modification time otherwise. Items without a date appear last. This setting is saved on Apple TV. The navigation title shows the current folder name.
- **OLED mode (tvOS):** automatically dim screen when inactive for 10 seconds. Dimmable by 25%, 50%, 75%. Undims automatically on user action.
- **Throttle Background Tasks (tvOS):** Gives scrolling priority for three seconds after closing playback by deferring new metadata and artwork reads. Cached thumbnails can still display immediately.
- **Speed test:** on any file, measure the bytes received in about ten seconds, including data from a read still in progress when time runs out.
- **Audio files:** The browser lets you open remote MP3, M4A, FLAC, WAV, AAC, Opus, OGA, M4B, and MKA files in the existing player.
- **Repeat:** Under **Repeat** in app Settings or the playback Settings menu, choose **Off**, **Repeat One**, or **Repeat All**. Repeat All starts with the selected file and loops through the playable files in its source folder. If you start playback from Watching or search, BoraMin uses the video’s folder instead of the displayed list. With one file, it repeats that file.
- **Update check:** BoraMin checks GitHub Releases in the background at launch. It shows a dismissible alert once per newer version, after any active playback ends.
- **Send Feedback:** Open **Settings → Send Feedback** to send a message to the developer. The app sends BoraMin’s name and the text you enter, followed by the app version, build number, OS version, and device model or Mac architecture shown on the form.
- **Test Patterns (tvOS):** Open **Settings → Developer → Test Patterns** for **50% Gray**, **Starfield Custom**, and two **0.005%** starfield presets. **RGB + White** uses full brightness. **White with Colored Accents · Variable Brightness** gives each star a random brightness from 30% to 100%. The custom pattern previews density, palette, brightness range, and twinkle speed before you open it full-screen. Each starfield picks unused pixels at random until about half have been used, then shuffles the rest and goes black once all stars have gone out. Press Back on the Siri Remote to exit the full-screen pattern.

## Playback Engines

- **VP9 in MKV / MP4 / M4V / MOV / WebM:** Apple TV uses the dedicated VideoToolbox decoder and separate video layer with AVKit controls. iOS and Mac use AetherEngine.
- **MP4 / M4V / MOV:** native AVPlayer playback
- **Other formats:** AetherEngine handles this; uses native AVPlayer when supported, otherwise its software video surface with app-written controls built from standard SwiftUI components.


## Build

| Platform | Minimum OS | Xcode scheme |
| --- | --- | --- |
| Apple TV | tvOS 26.2 | BoraMin tvOS |
| iPhone / iPad | iOS 26.0 | BoraMin iOS |
| Apple Silicon Mac | macOS Sequoia 15.0 | BoraMin macOS |

Requires Xcode, Python 3, `make`, and network access for the first build.

1. Build FFmpeg for your target with `python3 tools/build_ffmpeg.py --platform macos`. Substitute `ios`, `tvos`, or `tvos-simulator` as needed.
2. For signed builds, copy [the example config](Config/Identity.example.xcconfig) to `Config/Identity.local.xcconfig` and fill in your registered Apple Developer team and app identifiers. Reuse the existing identifiers when building for an existing installation.
3. Open `BoraMin.xcodeproj`, choose the scheme above, and build for a physical arm64 device, an Apple Silicon Mac, or an arm64 tvOS simulator. Keep signing enabled for the tvOS simulator so Xcode embeds its CloudKit entitlements.

See the [licences](Licences/README.md) and [dependency distribution requirements](vendor/DEPENDENCIES.md).

## Development notes

- [Agent guidance and project boundaries](AGENTS.md)
- [Playback logs and crash reports](docs/Diagnostics.md)
- [Subtitle regression fixtures and checks](docs/subtitles.md#local-regression-probe)
- [Device probes and investigations](Tests/README.md)

Connection and browsing errors translate SMB/POSIX codes, HTTP statuses, and URLSession network codes into guidance, with numeric codes retained for diagnostics. Missing locations and access failures do not imply a specific server-side cause. Failed navigation keeps the previous directory visible.
The connection error screen shows the validated connection URL and, when available, the SMB share. Default ports are implicit.
Connection opening retries eligible network failures once before showing an error. After a failure, use Retry or reopen the saved connection to try again.

### Testing the update check

Build the current source with an `xcodebuild` override for `MARKETING_VERSION` below the version returned by GitHub’s [latest-release endpoint](https://api.github.com/repos/jonpurdy/boramin/releases/latest). Launch the build and verify that the alert names both versions. Dismiss it and relaunch to verify it stays dismissed. Build again with a version equal to or newer than the GitHub release and verify that no alert appears. The build-time override lets you test against the existing release without changing the checked-in version.

### Local TestFlight archives

Run `python3 tools/prepare_testflight.py ios --organizer --build-number 21` to create a signed Release archive in Xcode Organizer’s default Archives folder. Substitute `tvos` or `macos` for the corresponding app, and use an available build number for the release. Add `--export` to also save a local distribution under `build/TestFlight/<platform>/Export/`. The script leaves uploading to you.
