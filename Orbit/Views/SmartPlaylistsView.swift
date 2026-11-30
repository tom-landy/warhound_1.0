import SwiftData
import SwiftUI

struct SmartPlaylistsView: View {
    @State private var store = SmartPlaylists.shared
    @State private var editing: SmartPlaylist?

    var body: some View {
        List {
            ForEach(store.items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { playlist in
                NavigationLink {
                    SmartPlaylistDetail(id: playlist.id)
                } label: {
                    Label(playlist.name, systemImage: "list.bullet.rectangle")
                }
            }
        }
        .overlay {
            if store.items.isEmpty {
                ContentUnavailableView {
                    Label("No Smart Playlists", systemImage: "list.bullet.rectangle")
                } description: {
                    Text("Save filters to keep a playlist up to date as episodes arrive.")
                } actions: {
                    Button("New Playlist") { editing = SmartPlaylist() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Smart Playlists")
        .toolbar {
            Button("New Playlist", systemImage: "plus") { editing = SmartPlaylist() }
        }
        .sheet(item: $editing) { SmartPlaylistEditor(playlist: $0) }
    }
}

private struct SmartPlaylistDetail: View {
    let id: UUID
    @State private var store = SmartPlaylists.shared
    @State private var editing: SmartPlaylist?
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let playlist = store.items.first(where: { $0.id == id }) {
            SmartPlaylistContent(playlist: playlist)
                .id(queryIdentity(for: playlist))
                .navigationTitle(playlist.name)
                .toolbar {
                    Menu("Playlist Options", systemImage: "ellipsis.circle") {
                        Button("Edit Playlist", systemImage: "pencil") { editing = playlist }
                        Button("Delete Playlist", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    }
                }
                .sheet(item: $editing) { SmartPlaylistEditor(playlist: $0) }
                .confirmationDialog("Delete this playlist?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete Playlist", role: .destructive) {
                        store.delete(id)
                        dismiss()
                    }
                }
        } else {
            ContentUnavailableView("Playlist Unavailable", systemImage: "list.bullet.rectangle")
        }
    }

    private func queryIdentity(for playlist: SmartPlaylist) -> String {
        "\(playlist.id.uuidString)-\(playlist.unplayedOnly)-\(playlist.downloadedOnly)-\(playlist.maxMinutes)-\(playlist.order.rawValue)"
    }
}

private struct SmartPlaylistContent: View {
    let playlist: SmartPlaylist
    @Environment(AudioPlayer.self) private var player
    @Query private var episodes: [Episode]

    init(playlist: SmartPlaylist) {
        self.playlist = playlist
        let sortOrder: SortOrder = playlist.order == .newest ? .reverse : .forward
        let descriptor = FetchDescriptor<Episode>(
            predicate: Self.predicate(for: playlist),
            sortBy: [
                SortDescriptor(\Episode.pubDate, order: sortOrder),
                SortDescriptor(\Episode.key, order: .forward),
            ]
        )
        _episodes = Query(descriptor)
    }

    var body: some View {
        let matches = matchingEpisodes
        List {
            Button {
                player.playInOrder(matches)
            } label: {
                Label("Play in Order", systemImage: "play.fill")
            }
            .disabled(matches.isEmpty)
            ForEach(matches) { episode in
                EpisodeRow(episode: episode, showsPodcast: true)
            }
            if matches.isEmpty {
                ContentUnavailableView("No Matching Episodes", systemImage: "line.3.horizontal.decrease",
                                       description: Text("Edit the playlist to change its filters."))
            }
        }
    }

    private var matchingEpisodes: [Episode] {
        episodes.filter { episode in
            guard let podcast = episode.podcast, podcast.isSubscribed else { return false }
            return playlist.includes(feed: podcast.feedURL, played: episode.isPlayed,
                                     downloaded: episode.isDownloaded, duration: episode.duration)
        }
    }

    private static func predicate(for playlist: SmartPlaylist) -> Predicate<Episode>? {
        let maxSeconds = Double(playlist.maxMinutes) * 60
        switch (playlist.unplayedOnly, playlist.downloadedOnly, playlist.maxMinutes > 0) {
        case (false, false, false):
            return nil
        case (true, false, false):
            return #Predicate<Episode> { !$0.isPlayed }
        case (false, true, false):
            return #Predicate<Episode> { $0.localFileName != nil }
        case (false, false, true):
            return #Predicate<Episode> { $0.duration > 0 && $0.duration <= maxSeconds }
        case (true, true, false):
            return #Predicate<Episode> { !$0.isPlayed && $0.localFileName != nil }
        case (true, false, true):
            return #Predicate<Episode> { !$0.isPlayed && $0.duration > 0 && $0.duration <= maxSeconds }
        case (false, true, true):
            return #Predicate<Episode> { $0.localFileName != nil && $0.duration > 0 && $0.duration <= maxSeconds }
        case (true, true, true):
            return #Predicate<Episode> { !$0.isPlayed && $0.localFileName != nil && $0.duration > 0 && $0.duration <= maxSeconds }
        }
    }
}

private struct SmartPlaylistEditor: View {
    @State var playlist: SmartPlaylist
    @Environment(\.dismiss) private var dismiss
    @Query(filter: #Predicate<Podcast> { $0.isSubscribed }, sort: \Podcast.title) private var podcasts: [Podcast]

    var body: some View {
        NavigationStack {
            Form {
                TextField("Playlist Name", text: $playlist.name)
                Section("Episodes") {
                    Toggle("Unplayed Only", isOn: $playlist.unplayedOnly)
                    Toggle("Downloaded on This Device", isOn: $playlist.downloadedOnly)
                    Picker("Maximum Length", selection: $playlist.maxMinutes) {
                        Text("Any Length").tag(0)
                        ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                            Text("\(minutes) min").tag(minutes)
                        }
                    }
                    Picker("Order", selection: $playlist.order) {
                        ForEach(SmartPlaylist.EpisodeOrder.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                }
                Section {
                    ForEach(podcasts) { podcast in
                        Toggle(podcast.title, isOn: Binding {
                            playlist.feeds.contains(podcast.feedURL)
                        } set: { selected in
                            if selected { playlist.feeds.insert(podcast.feedURL) }
                            else { playlist.feeds.remove(podcast.feedURL) }
                        })
                    }
                    if !playlist.feeds.isEmpty {
                        Button("Use All Followed Shows") { playlist.feeds.removeAll() }
                    }
                } header: {
                    Text("Shows")
                } footer: {
                    Text("Leave all shows unselected to include every show you follow.")
                }
            }
            .navigationTitle("Smart Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        playlist.name = playlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        SmartPlaylists.shared.save(playlist)
                        dismiss()
                    }
                    .disabled(playlist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
