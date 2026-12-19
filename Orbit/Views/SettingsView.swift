import SwiftData
import SwiftUI

struct SettingsView: View {
    @AppStorage(ListeningSync.enabledKey) private var syncEnabled = false
    @State private var listeningSync = ListeningSync.shared
    @AppStorage(AccentTheme.storageKey) private var theme: AccentTheme = .orange
    @AppStorage(AccentTheme.matchIconKey) private var matchIcon = false
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .system
    @AppStorage(DownloadManager.wifiOnlyKey) private var wifiOnly = true
    @AppStorage(DownloadManager.removePlayedKey) private var removePlayed = true
    @AppStorage(DownloadManager.keepPerShowKey) private var keepPerShow = 3
    @AppStorage(SkipInterval.backKey) private var skipBack = SkipInterval.defaultBack
    @AppStorage(SkipInterval.forwardKey) private var skipForward = SkipInterval.defaultForward
    @AppStorage(VoiceBoost.storageKey) private var voiceBoost: VoiceBoost = .off
    @AppStorage(SmartSpeed.storageKey) private var smartSpeed: SmartSpeed = .off
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(DownloadManager.self) private var downloads
    @Query(filter: #Predicate<Podcast> { $0.isSubscribed }, sort: \Podcast.title) private var subscriptions: [Podcast]
    @State private var showsImport = false
    @State private var confirmMarkAll = false
    @State private var confirmDeleteDownloads = false
    @State private var exportURL: URL?

    private let columns = [GridItem(.adaptive(minimum: 58), spacing: 14)]
    /// True when shown as a sheet (iPad); the Settings tab doesn't need a Done button.
    var showsDone = false

    var body: some View {
            Form {
                Section {
                    LogoView(theme: theme)
                        .frame(width: 120, height: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 27, style: .continuous))
                        .shadow(color: theme.color.opacity(0.35), radius: 20, y: 6)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .listRowBackground(Color.clear)
                        .animation(.easeInOut(duration: 0.25), value: theme)
                }

                Section("Appearance") {
                    HStack(spacing: 10) {
                        ForEach(AppAppearance.allCases) { option in
                            AppearanceCard(option: option, selected: option == appearance) {
                                withAnimation(.easeInOut(duration: 0.2)) { appearance = option }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(AccentTheme.allCases) { option in
                            Swatch(theme: option, selected: option == theme) {
                                withAnimation(.snappy(duration: 0.25)) { theme = option }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    Toggle("Match App Icon", isOn: $matchIcon)
                } header: {
                    Text("Colour")
                } footer: {
                    Text("Also changes the app icon on the Home Screen.")
                }

                Section {
                    Picker("Skip Back", selection: $skipBack) {
                        ForEach(SkipInterval.options, id: \.self) { Text("\($0) seconds").tag($0) }
                    }
                    Picker("Skip Forward", selection: $skipForward) {
                        ForEach(SkipInterval.options, id: \.self) { Text("\($0) seconds").tag($0) }
                    }
                } header: {
                    Text("Skip Buttons")
                } footer: {
                    Text("Used by the player, Lock Screen, CarPlay, widgets, your Apple Watch, and next and previous on AirPods and in the car.")
                }

                Section {
                    Picker("Keep Downloaded per Show", selection: $keepPerShow) {
                        ForEach([1, 2, 3, 5], id: \.self) { Text("\($0) latest").tag($0) }
                    }
                    Toggle("Automatic Downloads on Wi-Fi Only", isOn: $wifiOnly)
                    Toggle("Remove After Playing", isOn: $removePlayed)
                    NavigationLink {
                        DownloadsView()
                    } label: {
                        LabeledContent("Manage Downloads", value: storageUsed)
                    }
                    Button("Delete All Downloads", role: .destructive) { confirmDeleteDownloads = true }
                        .disabled(downloads.downloadedEpisodes().isEmpty)
                        .confirmationDialog("Delete all downloads?", isPresented: $confirmDeleteDownloads, titleVisibility: .visible) {
                            Button("Delete \(storageUsed)", role: .destructive) { downloads.removeAll() }
                        } message: {
                            Text("Episodes stay in your library and are marked as played, so they don\u{2019}t download again.")
                        }
                } header: {
                    Text("Downloads")
                } footer: {
                    Text("New shows start with just their latest episode; later episodes build up to this number. Wi-Fi Only applies to automatic downloads. Episodes you download yourself use any connection. Turn off automatic downloads for a show in its ⋯ menu.")
                }

                Section {
                    Picker("Voice Boost", selection: $voiceBoost) {
                        ForEach(VoiceBoost.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    Picker("Smart Speed", selection: $smartSpeed) {
                        ForEach(SmartSpeed.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                } header: {
                    Text("Audio Engine")
                } footer: {
                    Text("Voice Boost evens out quiet voices and trims rumble. Smart Speed finds the pauses in each download and shortens them, leaving speech untouched. Applies to downloaded episodes; override per show in its ⋯ menu.")
                }

                Section {
                    Toggle("Sync with iCloud", isOn: $syncEnabled)
                    if syncEnabled {
                        LabeledContent("Status", value: syncStatus)
                        if listeningSync.status == .retrying, let error = listeningSync.lastError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Button("Sync Now") { Task { await listeningSync.sync() } }
                            .disabled(listeningSync.status == .syncing)
                    }
                } header: {
                    Text("Listening Sync")
                } footer: {
                    Text("Sync follows, listening progress and smart playlists in your private iCloud database. Followed feed URLs can include access tokens. Audio downloads stay on this device.")
                }

                Section("Your Shows") {
                    NavigationLink {
                        StatsView()
                    } label: {
                        Label("Listening Stats", systemImage: "chart.bar")
                    }
                    Button {
                        showsImport = true
                    } label: {
                        Label("Import from Another App", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        confirmMarkAll = true
                    } label: {
                        Label("Mark All as Played", systemImage: "checkmark.circle")
                    }
                    .confirmationDialog("Mark episodes as played?", isPresented: $confirmMarkAll, titleVisibility: .visible) {
                        Button("Keep Each Show's Latest") { FeedService.markAllPlayed(keepLatest: true, context: context) }
                        Button("Mark Everything", role: .destructive) { FeedService.markAllPlayed(keepLatest: false, context: context) }
                    } message: {
                        Text("Clears the back catalogue of every show you follow. Played downloads are removed if Remove After Playing is on.")
                    }
                    if let exportURL, !subscriptions.isEmpty {
                        ShareLink(item: exportURL) {
                            Label("Export \(subscriptions.count) Shows (OPML)", systemImage: "square.and.arrow.up")
                        }
                    }
                }

                TipJarSection()

                Section("About") {
                    LabeledContent("Version", value: Self.version)
                    NavigationLink("Playback Log") { PlaybackLogView() }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showsDone {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $showsImport) { ImportView() }
            .onChange(of: keepPerShow) { FeedService.keepLatestDownloaded(context: context) }
            .onChange(of: skipBack) { AudioPlayer.shared.applySkipIntervals() }
            .onChange(of: skipForward) { AudioPlayer.shared.applySkipIntervals() }
            .onChange(of: voiceBoost) { _, new in AudioPlayer.shared.applyDefaultVoiceBoost(new) }
            .onChange(of: smartSpeed) { _, new in AudioPlayer.shared.applyDefaultSmartSpeed(new) }
            .task(id: subscriptions.count) { exportURL = OPML.exportFile(subscriptions) }
            .onChange(of: theme) { _, new in
                new.applyIcon(matchIcon)
                WidgetSync.schedule()
            }
            .onChange(of: matchIcon) { _, new in theme.applyIcon(new) }
    }

    private var syncStatus: String {
        switch listeningSync.status {
        case .idle: return "Waiting to Sync"
        case .syncing: return "Syncing"
        case .synced: return "Synced"
        case .unavailable: return "iCloud Unavailable"
        case .differentAccount: return "Sign In to the Original iCloud Account"
        case .retrying: return "Couldn’t Sync. Will Retry"
        }
    }

    private var storageUsed: String {
        let bytes = downloads.downloadedEpisodes().reduce(0) { $0 + $1.fileSize }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }
}

private struct Swatch: View {
    let theme: AccentTheme
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(theme.gradient)
                        .frame(width: 44, height: 44)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.heavy))
                            .foregroundStyle(.black)
                    }
                }
                .padding(4)
                .overlay {
                    Circle().strokeBorder(selected ? theme.color : .clear, lineWidth: 2.5)
                }
                Text(theme.name)
                    .font(.caption2.weight(selected ? .bold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

