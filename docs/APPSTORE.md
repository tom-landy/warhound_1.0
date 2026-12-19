# Orbit: App Store pack

Everything to paste into App Store Connect, plus how to upload from Xcode.
Bracketed items are yours to fill in.

---

## 1. Upload a build from Xcode (no GitHub needed)

Do this once the paid account is approved.

1. **Xcode → Settings → Accounts**: your Apple ID should now show a team that is *not* "(Personal Team)". Select it to confirm the role is Admin/Account Holder.
2. Blue **Orbit** project icon → target **Orbit** → **Signing & Capabilities** → **Team** → the paid team (your name, *without* "Personal Team"). Bundle ID stays `com.warhound.orbit`.
3. Top of the window, device menu → **Any iOS Device (arm64)**.
4. **Product → Archive**. Takes a few minutes. The **Organizer** window opens when done.
5. Select the new archive → **Distribute App** → **App Store Connect** → **Upload** → keep the defaults (automatic signing, upload symbols) → **Upload**.
6. In 10–30 minutes it appears in App Store Connect → your app → **TestFlight** (status *Processing*, then ready).

If Archive is greyed out: the device menu must be *Any iOS Device*, not a simulator.

**Version numbers:** Settings → About shows e.g. 0.26; that's the version App Store Connect sees, and the build number is 26. Each upload needs a higher build number, so pull my latest before archiving again.

---

## 2. Create the app record (App Store Connect → Apps → +)

| Field | Value |
|---|---|
| Platform | iOS |
| Name | **Orbit - Podcast Player** (the Home Screen still says Orbit) |
| Primary language | English (U.K.) |
| Bundle ID | `com.warhound.orbit` (Xcode registers it on first archive; if not listed, developer.apple.com → Identifiers → +) |
| SKU | `orbit-ios` |
| User access | Full access |

---

## 3. TestFlight first

1. App Store Connect → app → **TestFlight** → **Internal Testing** → **+** → group "Me" → add yourself.
2. On the iPhone/iPad: install **TestFlight** from the App Store → accept the invite → **Install**.
3. Use it for a day. Export compliance is pre-answered in the app ("no non-exempt encryption"), so no question should appear.

---

## 4. Listing text

**Subtitle** (30 characters max)
> Fast, offline podcast player

**Promotional text** (170 max, can change any time)
> Crisp audio, effortless offline downloads, and zero clutter. Switch in seconds — no account, no in-app ads (I can’t remove ads from inside your shows!).

**Description**
> Your podcasts, ready whenever you are — on the train, on a flight, or miles from the nearest mast.
>
> Orbit is a fast, distraction-free podcast player built for people who just want to press play. No accounts, no algorithmic clutter, and no in-app ads getting between you and your shows.
>
> ALWAYS READY OFFLINE
> • New episodes download automatically on Wi-Fi so they’re waiting when signal drops
> • Interrupted downloads pick right back up in the background
> • Played episodes tidy themselves away to keep your storage clean
>
> BETTER SOUND, LESS WAITING
> • Voice Boost brings quiet hosts forward and softens harsh room noise so every show sounds clear — even on a busy commute
> • Smart Speed trims dead air naturally, saving hours over time without making anyone sound rushed
> • Fine-tune speed, Voice Boost, Smart Speed, and intro skip globally or per show
> • Sleep timer, Up Next queue, chapters, and rich show notes with tappable timestamps
>
> BUILT FOR EVERY APPLE DEVICE
> • Apple Watch: browse your latest and downloaded episodes right from your wrist
> • CarPlay: jump straight into Latest, Downloaded, Up Next, and Chapters on the road
> • iPad: a spacious layout with your shows, chapters, and episode notes side by side
> • Widgets & Siri: control playback from your Home Screen, Lock Screen, Control Centre, or Shortcuts
> • Listening Stats: see how much you’ve listened — and how much time you’ve saved
>
> MAKE IT YOURS
> • Switch from Overcast, Pocket Casts, Castro, or Apple Podcasts in seconds
> • Add private and subscriber-only feeds by link
> • Build Smart Playlists that update automatically
> • Light and dark mode, ten colour themes, and matching app icons
> • Optional iCloud sync keeps your shows and progress in step across all your devices
>
> Private by design. No sign-up, no tracking, no subscriptions required.

**Keywords** (100 characters max, comma separated, no spaces needed)
> podcasts,audio,download,carplay,watch,chapters,sleep timer,voice boost,smart speed,rss,opml,private

**Support URL**: `https://github.com/tom-landy/warhound_1.0/issues`
**Marketing URL** (optional): [leave blank]
**Copyright**: `2026 Thomas Landy Cryar`

**Category**: there's no Podcasts category. Podcast players mostly list under **News** or **Entertainment**; either is fine. Suggest primary **Entertainment**, secondary **News**.

---

## 5. Privacy

**Privacy policy URL** (required): host this text somewhere public (a GitHub Gist, a GitHub Pages page, Notion public page, or your site) and paste the link.

> **Orbit privacy policy**
>
> Orbit stores your library and settings on your device. Orbit has no separate account, analytics, advertising or tracking.
>
> If you enable Listening Sync, Orbit uses your private iCloud database to sync followed feed URLs, playback positions, played status and smart playlist rules between your Apple devices. Feed URLs can include access tokens. Downloaded audio remains on the device where you downloaded it. You can turn Listening Sync off in Settings.
>
> To work, Orbit connects directly to the podcast feeds and audio files you choose, and to Apple's podcast directory when you search. Those services may see your device's IP address, as with any web request. Orbit sends them nothing else about you.
>
> If you have questions, contact [your email].
>
> Last updated: [date].

**App Privacy questionnaire** (App Store Connect → App Privacy → Get Started):
- "Do you or your third-party partners collect data from this app?" → **No, we do not collect data from this app.**
- Result shown on the store: **Data Not Collected**.

The privacy manifest inside the app (`Orbit/PrivacyInfo.xcprivacy`) says the same.

---

## 6. Age rating

Answer the questionnaire honestly. Key point: Orbit can open **any** podcast feed, so it gives access to content Apple can't review. Answer **"Unrestricted Web Access" / user-chosen content: Yes** if asked. Podcast players are commonly rated at the top age band for that reason. I'm not certain of the exact band Apple's current questionnaire will produce; accept what it calculates.

---

## 7. Screenshots

Full-resolution App Store PNGs are generated automatically by Actions → **iOS build** (`screenshots: true`) and committed to `docs/appstore/`:

| Device class | Size (portrait) | Files in `docs/appstore/` |
|---|---|---|
| iPhone with Dynamic Island (medium display, 6.3" Pro) | 1206 × 2622 | `iphone-1-latest.png` … `iphone-8-latest-light.png` |
| iPad 13" (iPad Pro 13-inch) | 2064 × 2752 | `ipad-1-dark.png`, `ipad-2-light.png`, `ipad-3-violet.png` |
| Apple Watch (Ultra) | 410 × 502 (or 422 × 514) | `watch-1-latest.png`, `watch-2-downloaded.png` |

To take extra shots manually in Xcode:
1. Xcode → scheme **Orbit**, device → the simulator above.
2. Product → Scheme → Edit Scheme → Run → **Arguments** → add `-demo` (sample shows, so your private feeds aren't in the screenshots). For a specific screen add e.g. `-demoTab library`, `-demoPlayer YES`, `-demoTab settings`.
3. ⌘R. In the simulator: **File → Save Screen** (⌘S). Saves full-resolution PNGs to the Desktop.
4. **Untick `-demo` afterwards** so device builds use your real library.

---

## 8. Notes for the reviewer (App Review Information → Notes)

> Orbit is a podcast player. No account or login is needed.
>
> To try it: open Search, search for any podcast (e.g. "Cortex"), tap a result, tap Follow, then tap an episode's play button. Settings → Import from Another App accepts OPML subscription files.
>
> Background audio is used to keep episodes playing when the app is in the background or the screen is locked. Background fetch refreshes feeds so new episodes download on Wi-Fi.
>
> NSAllowsArbitraryLoads is enabled because podcast feeds, artwork and audio files are published by thousands of independent hosts, and many still serve them over plain HTTP. Orbit only loads the feeds and files the user chooses.
>
> Orbit is a CarPlay audio app (entitlement granted). In CarPlay it shows Latest, Downloaded and Library tabs, Up Next and Chapters, and plays through the standard Now Playing screen.
>
> Orbit includes Home Screen, Lock Screen and Control Centre widgets (shared via App Group), an Apple Watch companion app using WatchConnectivity, and optional private CloudKit Listening Sync (off by default in Settings).

Contact details: your name, phone, email. Sign-in required: **No**.

---

## 9. Before pressing Submit for Review

- [ ] TestFlight build installed and used on a real device (iPhone, iPad, Watch, Widgets)
- [ ] CloudKit `ListeningState` schema deployed to Production
- [ ] Screenshots uploaded from `docs/appstore/` (iPhone Dynamic Island medium 6.3", iPad 13" and Apple Watch)
- [ ] Description, keywords, support URL, privacy policy URL filled in
- [ ] App Privacy → Data Not Collected, published
- [ ] Age rating done
- [ ] Price: Free (Pricing and Availability)
- [ ] Build selected under the version
- [ ] Review notes pasted

---

## 10. Tips (In-App Purchases, from 1.2)

Four consumable tips in Settings → Support Orbit. They unlock nothing.

| Reference name | Product ID | Price | Display name | Description |
|---|---|---|---|---|
| Tip – Coffee | `com.warhound.orbit.tip.coffee` | £2.99 | Coffee | Buy the developer a coffee |
| Tip – Lunch | `com.warhound.orbit.tip.lunch` | £9.99 | Lunch | Buy the developer lunch |
| Tip – Dinner | `com.warhound.orbit.tip.dinner` | £19.99 | Dinner | Treat the developer to dinner |
| Tip – Patron | `com.warhound.orbit.tip.patron` | £99.99 | Patron | Backs Orbit for the long haul |

The product IDs must match exactly: the app asks the App Store for these four.
App Privacy stays "Data Not Collected": Apple handles payment; Orbit receives no personal data.
Review note for each: "Optional tip. Consumable, unlocks no content or features."
