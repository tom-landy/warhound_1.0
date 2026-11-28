# Orbit

By Warhound.

A podcast player for iPhone, iPad, Apple Watch and CarPlay. Built with SwiftUI and SwiftData, targeting iOS 17+ / watchOS 10+ (Xcode 16 or later).

| Latest | Library | Player | Search |
|---|---|---|---|
| ![](docs/screenshots/1-latest.png) | ![](docs/screenshots/2-library.png) | ![](docs/screenshots/3-player.png) | ![](docs/screenshots/4-search.png) |

| Settings | Violet | Blue |
|---|---|---|
| ![](docs/screenshots/5-settings.png) | ![](docs/screenshots/6-player-violet.png) | ![](docs/screenshots/7-library-blue.png) |

Screenshots use built-in demo data. Regenerate them from Actions → iOS build → Run workflow.

## What it does

- **iPhone & iPad**: Dedicated phone tabs plus a multi-pane iPad workspace showing downloaded shows, player, full show notes and chapters side by side.
- **Discovery & feeds**: Search Apple's podcast directory, add any RSS feed by URL (including private and paid feeds), and import or export OPML.
- **Playback**: Background audio, Lock Screen and Control Centre controls, AirPlay, back 15 / forward 30 seconds, 0.8× to 2× speed (global default or per-show), per-show intro skip, and automatic handling of audio interruptions, route changes and stream errors with one-tap retry.
- **Offline downloads**: Background `URLSession` downloads with Wi-Fi-only automatic downloads for new episodes, configurable per-show retention, and automatic cleanup of played downloads.
- **Up Next & sleep timer**: Reorderable Up Next queue (`Play Next`, `Add to Up Next`, `Play in Order`) and a sleep timer with gentle fade-out or End of Episode stop.
- **Chapters & show notes**: Reads Podcasting 2.0 JSON chapters, MP3 ID3 `CHAP` frames and AAC chapter tracks; renders rich show notes with tappable links and seekable timestamps.
- **Smart Playlists**: Custom rule-based playlists filtered by shows, unplayed status, downloaded status, maximum duration and sort order.
- **iCloud Listening Sync**: Optional private CloudKit sync (end-to-end encrypted payloads and silent push updates) for followed shows, playback positions, played status and smart playlists.
- **Apple Watch, CarPlay & Widgets**: Watch companion app (`WatchConnectivity`), CarPlay tabs (Latest, Downloaded, Library, Up Next and Chapters), interactive Home Screen / Lock Screen widgets, Siri / App Shortcuts, Spotlight search, Home Screen Quick Actions, background feed refresh and listening stats.
- **Themes**: Ten colour themes (orange by default) with Light, Dark and System appearance, plus matching alternate Home Screen app icons.

App Store submission pack (listing text, privacy, screenshots, upload from Xcode): [docs/APPSTORE.md](docs/APPSTORE.md).

Full step-by-step device setup, testing checklist and the TestFlight path: [docs/DEPLOYING.md](docs/DEPLOYING.md).

## Run on your Mac

    git clone -b release_Nov26 https://github.com/tom-landy/warhound_1.0.git
    cd warhound_1.0
    open Orbit.xcodeproj

Pick an iPhone or iPad simulator in the toolbar and press Cmd+R. To see the app full of sample shows,
Product → Scheme → Edit Scheme → Run → Arguments, and add `-demo`.

## Run on your iPhone

1. Plug the phone in (or pair it over Wi-Fi in Window → Devices and Simulators).
2. On the phone: Settings → Privacy & Security → Developer Mode → on, then restart.
3. In Xcode: select the Orbit target → Signing & Capabilities → Team → your Apple ID
   (add it under Xcode → Settings → Accounts if it isn't listed). Signed device builds with
   Listening Sync need a development team with access to the Orbit CloudKit container. See
   [CloudKit setup](docs/DEPLOYING.md#configure-cloudkit).
4. The bundle ID is `com.warhound.orbit` (one setting, `ORBIT_BUNDLE_ID`, in the project's
   build settings; the watch app, widgets and app group follow it). It can't change after
   the first TestFlight upload.
5. Pick the phone as the run destination and press Cmd+R. The first time, trust the developer
   on the phone under Settings → General → VPN & Device Management.

## Layout

    Orbit/
      OrbitApp.swift             app entry, SwiftData container, background refresh, silent push
      Models/                    Podcast, Episode, ListeningDay, SmartPlaylist, ListeningSyncRevision
      Player/AudioPlayer.swift   AVPlayer, audio session, chapters, Up Next, sleep timer, Lock Screen
      CarPlay/                   CarPlaySceneDelegate (tabs, Now Playing, Up Next, Chapters)
      Services/                  RSS/OPML, feeds, downloads, chapters, show notes, artwork cache,
                                 CloudKit sync, Watch/Widget sync, Spotlight, App Shortcuts, stats
      Views/                     iPhone & iPad layouts, lists, player, notes, chapters, playlists, settings
      DemoData.swift             sample library for screenshots (-demo)
      PrivacyInfo.xcprivacy      App Store privacy manifest
    OrbitWatch/                  watchOS companion app (WatchConnectivity remote & library)
    OrbitWidgets/                WidgetKit extension (Home Screen & Lock Screen widgets)
    Shared/                      shared phone/watch message types
    WidgetShared/                shared widget snapshots, views and App Intents
    Config/                      entitlements and widget Info.plist
    Orbit-Info.plist             background audio, CarPlay scene config, export compliance
    tools/                       version bump script, feedcheck and featurecheck CLI harnesses
    design/                      logo template, theme colours, icon renderer
    docs/                        App Store pack, deployment guide and screenshots

To change the logo or add a theme: edit `design/logo-template.svg` or `design/themes.json`,
run `node design/render-icons.js` (needs Playwright) to regenerate every app icon, and mirror
the change in `Orbit/Views/AccentTheme.swift` (colours and the in-app `LogoView`).

The Xcode project uses a synchronised folder, so any file added under `Orbit/` is picked up
automatically with no project-file edits.

Version: shown in Settings → About. Each update goes up by one (0.43, 0.44, 0.45…);
run `tools/bump-version.sh` before committing an update. It bumps the iPhone, iPad, watch
and widget targets together and keeps the build number in step (0.44 → build 44), which
TestFlight needs.

`.github/workflows/ios.yml` builds for the simulator on every push to `main` and on pull requests.
Running it by hand also takes screenshots and commits them to `docs/screenshots`.
