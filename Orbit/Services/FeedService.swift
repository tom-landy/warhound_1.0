import Foundation
import SwiftData

@MainActor
enum FeedService {
    private struct PreparedItem: Sendable {
        let item: ParsedEpisode
        let plainSummary: String?
        let formattedNotes: String?
    }

    private struct PreparedFeed: Sendable {
        let feed: ParsedFeed
        let plainSummary: String
        let items: [PreparedItem]
        let etag: String?
        let lastModified: String?
    }

    private enum FetchResult: Sendable {
        case notModified(etag: String?, lastModified: String?)
        case updated(PreparedFeed)
    }

    /// Returns the stored podcast for a feed, fetching and storing it first if it's new.
    static func podcast(for feedURL: URL, context: ModelContext) async throws -> Podcast {
        if let existing = try find(feedURL, context: context) {
            if existing.lastRefreshed == nil || existing.lastRefreshed! < .now.addingTimeInterval(-15 * 60) {
                try? await refresh(existing, context: context)
            }
            return existing
        }
        let result = try await fetch(feedURL, etag: nil, lastModified: nil,
                                     existingGUIDs: [], guidsMissingNotes: [], refill: false)
        guard case .updated(let prepared) = result else { throw URLError(.badServerResponse) }
        if let existing = try find(feedURL, context: context) { return existing }
        let podcast = Podcast(feedURL: feedURL, title: prepared.feed.title, author: prepared.feed.author,
                              summary: prepared.plainSummary, artworkURL: prepared.feed.artworkURL)
        podcast.feedETag = prepared.etag
        podcast.feedLastModified = prepared.lastModified
        context.insert(podcast)
        merge(prepared, into: podcast, context: context)
        try context.save()
        await fillMissingArtwork(podcast, save: true)
        return podcast
    }

    private static func fillMissingArtwork(_ podcast: Podcast, save: Bool) async {
        guard podcast.artworkURL == nil, let art = await PodcastSearch.artworkFallback(for: podcast.title) else { return }
        podcast.artworkURL = art
        if save { try? podcast.modelContext?.save() }
    }

    /// Marks every episode of followed shows as played, optionally leaving each show's newest one.
    /// Handy after importing, so years of back catalogue don't show as new.
    static func markAllPlayed(keepLatest: Bool, context: ModelContext) {
        let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.isSubscribed })
        var changed: [Episode] = []
        for podcast in (try? context.fetch(descriptor)) ?? [] {
            for (index, episode) in podcast.sortedEpisodes.enumerated() {
                if keepLatest && index == 0 { continue }
                if AudioPlayer.shared.isCurrent(episode) { continue }
                if !episode.isPlayed || episode.playbackPosition != 0 {
                    episode.isPlayed = true
                    episode.playbackPosition = 0
                    changed.append(episode)
                }
                if episode.queueOrder != nil { episode.queueOrder = nil }
                DownloadManager.shared.episodePlayed(episode)
            }
        }
        try? context.save()
        if !changed.isEmpty { ListeningSync.shared.recordPlayback(changed) }
    }

    /// Downloads each followed show's newest unplayed episodes, up to the per-show setting.
    /// Runs after every refresh, so it also catches shows that were just imported.
    static func keepLatestDownloaded(context: ModelContext) {
        let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.isSubscribed && $0.autoDownload })
        for podcast in (try? context.fetch(descriptor)) ?? [] {
            let latest = trimAutomaticDownloads(for: podcast)
            for episode in latest where !episode.isDownloaded {
                DownloadManager.shared.download(episode, automatic: true)
            }
        }
    }

    @discardableResult
    static func trimAutomaticDownloads(for podcast: Podcast) -> [Episode] {
        let perShow = max(1, UserDefaults.standard.integer(forKey: DownloadManager.keepPerShowKey))
        let episodes = podcast.sortedEpisodes
        // A newly followed show starts with just its newest episode. Episodes published after
        // following then build up to the per-show setting, so following or importing a show
        // never pulls down its back catalogue.
        let newest = episodes.first?.key
        let since = podcast.subscribedAt ?? .distantPast
        let latest = Array(episodes.lazy
            .filter { !$0.isPlayed && ($0.key == newest || $0.pubDate >= since) }
            .prefix(perShow))
        let keep = Set(latest.map(\.key))
        // Queued and partly played episodes keep their downloads too: they're the ones
        // most likely to be played next, often without signal.
        for episode in episodes where !keep.contains(episode.key) && !AudioPlayer.shared.isCurrent(episode)
            && !episode.isQueued && !episode.isInProgress {
            DownloadManager.shared.removeAutomaticDownload(episode)
        }
        return latest
    }

    static func refresh(_ podcast: Podcast, context: ModelContext) async throws {
        try await refresh(podcast, context: context, save: true)
    }

    private static func refresh(_ podcast: Podcast, context: ModelContext, save: Bool) async throws {
        let refill = refillNotes
        let existingGUIDs = Set(podcast.episodes.map(\.guid))
        let guidsMissingNotes = Set(podcast.episodes.lazy.filter { $0.notes.isEmpty }.map(\.guid))
        let result = try await fetch(podcast.feedURL, etag: podcast.feedETag,
                                     lastModified: podcast.feedLastModified,
                                     existingGUIDs: existingGUIDs,
                                     guidsMissingNotes: guidsMissingNotes,
                                     refill: refill)
        switch result {
        case .notModified(let etag, let lastModified):
            podcast.feedETag = etag
            podcast.feedLastModified = lastModified
            podcast.lastRefreshed = .now
            if save { try context.save() }
        case .updated(let prepared):
            if !prepared.feed.title.isEmpty { podcast.title = prepared.feed.title }
            if !prepared.feed.author.isEmpty { podcast.author = prepared.feed.author }
            if !prepared.plainSummary.isEmpty { podcast.summary = prepared.plainSummary }
            if let art = prepared.feed.artworkURL { podcast.artworkURL = art }
            podcast.feedETag = prepared.etag
            podcast.feedLastModified = prepared.lastModified
            merge(prepared, into: podcast, context: context)
            if save { try context.save() }
            await fillMissingArtwork(podcast, save: save)
        }
    }

    static func refreshAll(context: ModelContext) async {
        let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.isSubscribed })
        guard let podcasts = try? context.fetch(descriptor) else { return }
        let maxConcurrent = 5
        let allRefreshed = await withTaskGroup(of: Bool.self) { group in
            var iterator = podcasts.makeIterator()
            for _ in 0..<maxConcurrent {
                guard let podcast = iterator.next() else { break }
                group.addTask { @MainActor in (try? await refresh(podcast, context: context, save: false)) != nil }
            }
            var allOK = true
            while let ok = await group.next() {
                if !ok { allOK = false }
                if let podcast = iterator.next() {
                    group.addTask { @MainActor in (try? await refresh(podcast, context: context, save: false)) != nil }
                }
            }
            return allOK
        }
        try? context.save()
        if allRefreshed { UserDefaults.standard.set(true, forKey: refillNotesKey) }
        DownloadManager.shared.cleanUp(keeping: AudioPlayer.shared.episode)
        keepLatestDownloaded(context: context)
        SpotlightIndex.schedule(context: context)
    }

    private static func find(_ feedURL: URL, context: ModelContext) throws -> Podcast? {
        // Filtered in memory: URL comparisons in SwiftData predicates are unreliable.
        try context.fetch(FetchDescriptor<Podcast>()).first { $0.feedURL == feedURL }
    }

    private static func fetch(_ url: URL, etag: String?, lastModified: String?,
                              existingGUIDs: Set<String>, guidsMissingNotes: Set<String>,
                              refill: Bool) async throws -> FetchResult {
        var request = URLRequest(url: url)
        request.setValue("Orbit/1.0", forHTTPHeaderField: "User-Agent")
        if !refill {
            if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        let newETag = http?.value(forHTTPHeaderField: "ETag")
        let newLastModified = http?.value(forHTTPHeaderField: "Last-Modified")
        if status == 304 {
            return .notModified(etag: newETag ?? etag, lastModified: newLastModified ?? lastModified)
        }
        guard (200..<300).contains(status) else {
            throw URLError(.badServerResponse)
        }
        let prepared = try await Task.detached(priority: .userInitiated) {
            let parsed = try FeedParser.parse(data)
            let showSummary = parsed.summary.isEmpty ? "" : parsed.summary.plainText
            let items = parsed.items.map { item -> PreparedItem in
                let isNew = !existingGUIDs.contains(item.guid)
                let plainSummary = isNew ? item.summary.plainText : nil
                let needsNotes = !item.notes.isEmpty && (isNew || refill || guidsMissingNotes.contains(item.guid))
                let formattedNotes = needsNotes ? item.notes.notesMarkdown : nil
                return PreparedItem(item: item, plainSummary: plainSummary, formattedNotes: formattedNotes)
            }
            return PreparedFeed(feed: parsed, plainSummary: showSummary, items: items,
                                etag: newETag, lastModified: newLastModified)
        }.value
        return .updated(prepared)
    }

    /// Set after the first full refresh with the current notes formatting (0.41). Until then, existing
    /// episodes get their notes replaced from the feed.
    private static let refillNotesKey = "notesFormatted2"
    private static var refillNotes: Bool { !UserDefaults.standard.bool(forKey: refillNotesKey) }

    @discardableResult
    private static func merge(_ prepared: PreparedFeed, into podcast: Podcast, context: ModelContext) -> [Episode] {
        var added: [Episode] = []
        let existing = Dictionary(podcast.episodes.map { ($0.guid, $0) }, uniquingKeysWith: { a, _ in a })
        for entry in prepared.items {
            let item = entry.item
            guard let episode = existing[item.guid] else { continue }
            if let audio = item.audioURL, episode.audioURL != audio {
                episode.audioURL = audio
            }
            if episode.chaptersURL == nil, let url = item.chaptersURL {
                episode.chaptersURL = url
                episode.chaptersChecked = false
            }
            if episode.webURL == nil { episode.webURL = item.link }
            // Fill notes that are missing, and once, replace notes saved by builds that kept the
            // short summary instead of the full notes.
            if !item.notes.isEmpty, episode.notes.isEmpty || refillNotes {
                let notes = entry.formattedNotes ?? item.notes.notesMarkdown
                if notes != episode.notes { episode.notes = notes }
            }
        }
        let known = Set(existing.keys)
        let prefix = podcast.feedURL.absoluteString + "#"
        for entry in prepared.items where !known.contains(entry.item.guid) {
            let item = entry.item
            guard let audio = item.audioURL else { continue }
            let episode = Episode(key: prefix + item.guid, guid: item.guid, title: item.title,
                                  summary: entry.plainSummary ?? item.summary.plainText,
                                  pubDate: item.pubDate ?? .distantPast,
                                  duration: item.duration, audioURL: audio, artworkURL: item.artworkURL)
            episode.notes = entry.formattedNotes ?? item.notes.notesMarkdown
            episode.chaptersURL = item.chaptersURL
            episode.webURL = item.link
            context.insert(episode)
            episode.podcast = podcast
            added.append(episode)
        }
        if let site = prepared.feed.link { podcast.websiteURL = site }
        podcast.lastRefreshed = .now
        return added
    }
}
