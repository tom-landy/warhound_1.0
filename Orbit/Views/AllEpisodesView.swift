import SwiftData
import SwiftUI

/// Every episode from the shows you follow, newest first.
struct AllEpisodesView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", unplayed = "Unplayed", downloaded = "Downloaded"
        var id: String { rawValue }
    }

    private static let pageSize = 200
    @AppStorage("allEpisodesFilter") private var filter: Filter = .all
    @State private var limit = pageSize

    var body: some View {
        AllEpisodesList(filter: filter, limit: limit) {
            limit += Self.pageSize
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .onChange(of: filter) { _, _ in
            limit = Self.pageSize
        }
        .navigationTitle("All Episodes")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AllEpisodesList: View {
    let filter: AllEpisodesView.Filter
    let limit: Int
    let loadMore: () -> Void
    @Environment(\.modelContext) private var context
    @Query private var episodes: [Episode]

    init(filter: AllEpisodesView.Filter, limit: Int, loadMore: @escaping () -> Void) {
        self.filter = filter
        self.limit = limit
        self.loadMore = loadMore
        let predicate: Predicate<Episode>?
        switch filter {
        case .all:
            predicate = nil
        case .unplayed:
            predicate = #Predicate<Episode> { !$0.isPlayed }
        case .downloaded:
            predicate = #Predicate<Episode> { $0.localFileName != nil }
        }
        var descriptor = FetchDescriptor<Episode>(
            predicate: predicate,
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        _episodes = Query(descriptor)
    }

    private var shown: [Episode] {
        episodes.filter { $0.podcast?.isSubscribed == true }
    }

    var body: some View {
        let list = shown
        let hasMore = episodes.count >= limit
        List {
            ForEach(list) { EpisodeRow(episode: $0, showsPodcast: true) }
            if hasMore {
                Button("Load More", action: loadMore)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .overlay {
            if list.isEmpty && !hasMore {
                ContentUnavailableView(filter == .downloaded ? "No Downloads" : "No Episodes",
                                       systemImage: "list.bullet",
                                       description: Text("Episodes from the shows you follow appear here, newest first."))
            }
        }
        .refreshable { await FeedService.refreshAll(context: context) }
    }
}
