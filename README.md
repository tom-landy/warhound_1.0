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

- **iPhone & iPad**: Four phone tabs (Latest, Library, Search, Settings). Latest has an Unplayed / Downloaded switch; Downloaded replaced the old Downloads tab. iPad gets a multi-pane workspace showing downloaded shows, player, full show notes and chapters side by side.
- **Discovery & feeds**: Search Apple's podcast directory, add any RSS feed by URL (including private and paid feeds), and import or export OPML.
- **Playback**: Background audio, Lock Screen and Control Centre controls, AirPlay, back 15 / forward 30 seconds, 0.8× to 2× speed (global default or per-show), per-show intro skip, custom `AVAudioEngine` processing for downloaded episodes (**Voice Boost** EQ + dynamics leveling and **Smart Speed** adaptive silence shortening with time-saved stats), and automatic handling of audio interruptions, route changes and stream errors with one-tap retry.
- **Offline downloads**: Background `URLSession` downloads with Wi-Fi-only automatic downloads for new episodes, configurable per-show retention, and automatic cleanup of played downloads.
- **Up Next & sleep timer**: Reorderable Up Next queue (`Play Next`, `Add to Up Next`, `Play in Order`) and a sleep timer with gentle fade-out or End of Episode stop.
- **Chapters & show notes**: Reads Podcasting 2.0 JSON chapters, MP3 ID3 `CHAP` frames and AAC chapter tracks; renders show notes from feed HTML (paragraphs, bold headings, nested bullets, one link per line, tappable timestamps). Notes take the longest of `description`, `itunes:summary` and `content:encoded`, since Relay-style feeds keep the full notes in the last. Swipe up on the player, or tap the Notes handle, to open them.
- **Smart Playlists**: Custom rule-based playlists filtered by shows, unplayed status, downloaded status, maximum duration and sort order.
- **iCloud Listening Sync**: Optional private CloudKit sync (end-to-end encrypted payloads and silent push updates) for followed shows, playback positions, played status and smart playlists.
- **Apple Watch, CarPlay & Widgets**: Watch companion app (`WatchConnectivity`), CarPlay tabs (Latest, Downloaded, Library, Up Next and Chapters), interactive Home Screen / Lock Screen widgets and iOS 18 Control Centre Play/Pause control, Siri / App Shortcuts, Spotlight search, Home Screen Quick Actions, background feed refresh and listening stats.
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
   build settings; the watch app and widgets follow it). The App Group is written out in full,
   `group.com.warhound.orbit`, because automatic signing can't match a `$(…)` placeholder.
   None of these can change after the first TestFlight upload.
5. Pick the phone as the run destination and press Cmd+R. The first time, trust the developer
   on the phone under Settings → General → VPN & Device Management.

## Layout

    Orbit/
      OrbitApp.swift             app entry, SwiftData container, background refresh, silent push
      Models/                    Podcast, Episode, ListeningDay, SmartPlaylist, ListeningSyncRevision
      Player/                    AudioPlayer, OrbitAudioEngine (Voice Boost, Smart Speed), AudioEffects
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
    Config/                      entitlements (app, widgets), widget and watch Info.plists
    Orbit-Info.plist             background audio, CarPlay scene config, export compliance
    tools/                       version bump script, feedcheck and featurecheck CLI harnesses
    design/                      logo template, theme colours, icon renderer
    docs/                        App Store pack, deployment guide and screenshots

To change the logo or add a theme: edit `design/logo-template.svg` or `design/themes.json`,
run `node design/render-icons.js` (needs Playwright) to regenerate every app icon, and mirror
the change in `Orbit/Views/AccentTheme.swift` (colours and the in-app `LogoView`).

The Xcode project uses a synchronised folder, so any file added under `Orbit/` is picked up
automatically with no project-file edits.

Version: shown in Settings → About. Run `tools/bump-version.sh` (or `tools/bump-version.sh 1.0.1`)
before committing an update; it bumps `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` together
across the iPhone, iPad, Watch and widget targets.

`.github/workflows/ios.yml` builds for the simulator on every push to `main` and on pull requests.
Running it by hand with `screenshots=true` also captures full-resolution App Store PNGs
(`docs/appstore/` — iPhone `1206 × 2622`, iPad 13" `2064 × 2752`, Apple Watch `410 × 502`) and
README previews (`docs/screenshots/`).

## Working on this repo (people and agents)

Several agents work on this at once, so:

- **Branch:** `release_Nov26` is the working branch; Xcode Cloud builds it for TestFlight / App Store
  Connect on every push. `git pull --rebase` before starting and again before pushing. Never force-push.
- **Version:** every change that ships gets `tools/bump-version.sh` (or an explicit version argument) in
  its commit. If someone else pushed a bump first, rebase and bump again rather than reusing their build
  number; App Store Connect rejects duplicate build numbers.
- **Check before saying it works:** CI (Actions → iOS build) must show three `BUILD SUCCEEDED` lines
  (app, watch, widgets). It also checks the widgets and watch app are embedded in Orbit.app, parses the
  public feeds in `tools/feedcheck` (including notes formatting and ID3 chapters) and runs
  `tools/featurecheck`. CI can't sign, so signing problems only show up in Xcode Cloud.
- **Building:** use the shared **Orbit** scheme (`-scheme Orbit -destination "generic/platform=iOS Simulator"`).
  It builds the widgets and watch app for their own platforms and embeds them. Building `-target Orbit -sdk
  iphonesimulator` would compile the watch app against the iPhone SDK.
- **Private data:** the owner's real OPML has private feed tokens. Only the redacted
  `tools/feedcheck/overcast-sample.opml` belongs in the repo.
- **Apple-side setup (done, for reference):** App IDs `com.warhound.orbit` (iCloud with
  `iCloud.com.warhound.orbit`, Push Notifications, App Groups, CarPlay Audio), `com.warhound.orbit.widgets`
  (App Groups) and `com.warhound.orbit.watchkitapp` (no capabilities, but it must be registered explicitly: the
  wildcard profile works for Xcode device runs, not for TestFlight); App Group `group.com.warhound.orbit`. A new
  entitlement in code needs the matching capability on the App ID first, or Xcode Cloud fails at
  "Export archive" with exit code 70.

## Status (1.0)

Ready for App Store submission: iPhone, iPad, CarPlay, Home/Lock Screen & Control Centre widgets,
Apple Watch companion app, custom `AVAudioEngine` (Voice Boost & Smart Speed), optional iCloud
Listening Sync, and full-resolution App Store screenshots in `docs/appstore/`.
See [docs/APPSTORE.md](docs/APPSTORE.md) for the store copy and final submission checklist.
