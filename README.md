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

On iOS, use the bottom tab bar to switch between Favorites, Watching, Connections, and Settings. Folder lists include a row for going back or up one level.

- **No metadata:** this is not Plex or Infuse. It doesn't look up IMDB info or match files to shows.
- **Connections:** save SMB shares/folders or HTTP(S) as connections. Connections open on demand and reconnect for browsing when needed.
- **Favorites:** save folder/share paths. Favorite selected folders for quick access.
- **iCloud sync:** synchronize saved connections, credentials, favorites, and playback positions of watching videos.
- **Watching → Currently Watching:** resume unfinished videos from their saved positions.
- **Watching → Recently Viewed:** replay completed videos, ordered by completion time. Recently Viewed syncs through iCloud. Saving a resume position during a replay moves the video back to Currently Watching. Use **Reset Playback** in the context menu to remove a video from the list.
- **Codec labels:** File lists show the detected video codec and the first audio codec before the duration. A suffix such as `AAC +2` means two more audio tracks are available. **Show Debug Info** shows each codec on its own line during playback.
- **Long filenames (tvOS):** Files and Watching keep unfocused filenames on one line. When a filename expands on focus, the row highlight grows with it.
- **Folder sorting (tvOS):** choose **List View sort by…** in Settings to sort folder contents by filename or date. Date uses SMB creation time when available and modification time otherwise. Items without a date appear last. This setting is saved on Apple TV. The navigation title shows the current folder name.
- **OLED mode (tvOS):** automatically dim screen when inactive for 10 seconds. Dimmable by 25%, 50%, 75%. Undims automatically on user action.
- **Speed test:** on any file, measure the bytes received in about ten seconds, including data from a read still in progress when time runs out.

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
