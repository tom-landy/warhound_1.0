import Foundation
import SwiftData

@Model
final class Podcast {
    @Attribute(.unique) var feedURL: URL
    var title: String
    var author: String
    var summary: String
    var artworkURL: URL?
    var isSubscribed: Bool
    var subscribedAt: Date?
    var lastRefreshed: Date?
    /// Download new episodes as they appear.
    var autoDownload: Bool = true
    /// Speed for this show only; nil uses the default speed.
    var playbackSpeed: Float?
    /// Per-show Voice Boost override; nil uses the global default.
    var voiceBoostRaw: String?
    /// Per-show Smart Speed override; nil uses the global default.
    var smartSpeedRaw: String?
    /// Seconds to skip at the start of each episode.
    var skipIntro: Int = 0
    var websiteURL: URL?
    var feedETag: String?
    var feedLastModified: String?

    @Relationship(deleteRule: .cascade, inverse: \Episode.podcast)
    var episodes: [Episode] = []

    init(feedURL: URL, title: String, author: String = "", summary: String = "", artworkURL: URL? = nil) {
        self.feedURL = feedURL
        self.title = title
        self.author = author
        self.summary = summary
        self.artworkURL = artworkURL
        self.isSubscribed = false
    }

    var voiceBoost: VoiceBoost? {
        get { voiceBoostRaw.flatMap(VoiceBoost.init(rawValue:)) }
        set { voiceBoostRaw = newValue?.rawValue }
    }

    var smartSpeed: SmartSpeed? {
        get { smartSpeedRaw.flatMap(SmartSpeed.init(rawValue:)) }
        set { smartSpeedRaw = newValue?.rawValue }
    }

    @MainActor
    func setFollowing(_ followed: Bool) {
        guard isSubscribed != followed else { return }
        isSubscribed = followed
        subscribedAt = followed ? .now : nil
        try? modelContext?.save()
        ListeningSync.shared.recordSubscription(self)
    }

    var sortedEpisodes: [Episode] {
        episodes.sorted { $0.pubDate > $1.pubDate }
    }
}
