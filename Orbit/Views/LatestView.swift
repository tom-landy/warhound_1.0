import SwiftData
import SwiftUI

/// Latest: unplayed episodes from followed shows, or (switch at the top) what's downloaded.
struct LatestView: View {
    enum Filter: String, CaseIterable {
        case new = "Unplayed"
        case downloaded = "Downloaded"
    }

    @Binding var tab: AppTab
    @Environment(AudioPlayer.self) private var player
    @Environment(DownloadManager.self) private var downloads
    @SceneStorage("latestFilter") private var filter: Filter = .new
    @Environment(\.modelContext) private var context
    @Query(filter: #Predicate<Podcast> { $0.isSubscribed }) private var subscribedShows: [Podcast]
    @Query(filter: #Predicate<Episode> { !$0.isPlayed }, sort: \Episode.pubDate, order: .reverse) private var unplayedEpisodes: [Episode]

    private var subscribed: [Episode] {
        unplayedEpisodes.filter { $0.podcast?.isSubscribed == true }
    }

    private var followsAnything: Bool {
        !subscribedShows.isEmpty
    }

    private var inProgress: [Episode] {
        subscribed.filter(\.isInProgress)
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
            .prefix(5)
            .map { $0 }
    }

    /// Unplayed only: played episodes stay in each show's page and All Episodes.
    private var latest: [Episode] {
        let resuming = Set(inProgress.map(\.key))
        return subscribed.filter { !resuming.contains($0.key) }.prefix(80).map { $0 }
    }

    var body: some View {
        Group {
            if !followsAnything {
                EmptyLibraryView { tab = .search }
            } else if filter == .downloaded {
                DownloadsView()
            } else {
                List {
                    if !inProgress.isEmpty {
                        Section("Continue") {
                            ForEach(inProgress) { EpisodeRow(episode: $0, showsPodcast: true) }
                        }
                    }
                    Section(inProgress.isEmpty ? "" : "New") {
                        ForEach(latest) { EpisodeRow(episode: $0, showsPodcast: true) }
                    }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 0)
                .refreshable { await FeedService.refreshAll(context: context) }
                .overlay {
                    if inProgress.isEmpty && latest.isEmpty {
                        ContentUnavailableView("All Caught Up", systemImage: "checkmark.circle",
                                               description: Text("New episodes from your shows appear here."))
                    }
                }
            }
        }
        .navigationTitle("Latest")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if followsAnything {
                ToolbarItem(placement: .principal) {
                    Picker("Show", selection: $filter.animation(.snappy(duration: 0.25))) {
                        ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    // A set width gives both segments the same size; sized to fit, the
                    // longer label got a wider segment and the pill looked lopsided.
                    .frame(width: 250)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { player.playInOrder(playAllEpisodes) } label: {
                        Image(systemName: "play.fill")
                    }
                    .disabled(playAllEpisodes.isEmpty)
                    .accessibilityLabel(filter == .downloaded ? "Play Downloaded" : "Play Unplayed")
                    .accessibilityHint("Plays from the top of the list and adds the rest to Up Next")
                }
            }
        }
    }

    /// What Play starts: this list from the top, unplayed only, the rest going into Up Next.
    /// Capped so one tap doesn't flood Up Next.
    private var playAllEpisodes: [Episode] {
        let list: [Episode]
        switch filter {
        case .new:
            list = inProgress + latest
        case .downloaded:
            list = downloads.downloadedEpisodes()
                .filter { !$0.isPlayed }
                .sorted { ($0.downloadedAt ?? .distantPast) > ($1.downloadedAt ?? .distantPast) }
        }
        return Array(list.prefix(30))
    }
}

struct EmptyLibraryView: View {
    let findPodcasts: () -> Void
    @Environment(\.theme) private var theme
    @State private var showsImport = false

    var body: some View {
        ContentUnavailableView {
            LogoView(theme: theme)
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.bottom, 8)
            Text("No Shows")
        } description: {
            Text("All your shows appear here.")
        } actions: {
            Button("Find Podcasts", action: findPodcasts)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(AccentTheme.onColor)
            Button("Import from Another App") { showsImport = true }
        }
        .sheet(isPresented: $showsImport) { ImportView() }
    }
}
