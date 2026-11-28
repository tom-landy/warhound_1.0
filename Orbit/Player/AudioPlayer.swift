import AVFoundation
import MediaPlayer
import Observation
import SwiftData
import UIKit

@MainActor
@Observable
final class AudioPlayer {
    /// One player for the phone UI, CarPlay and the watch.
    static let shared = AudioPlayer()
    static let speeds: [Float] = [0.8, 1.0, 1.2, 1.5, 1.75, 2.0]
    static let skipBack: TimeInterval = 15
    static let skipForward: TimeInterval = 30

    private(set) var episode: Episode?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var playbackError: String?
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// Current speed. If the show has its own speed, changing this updates that show;
    /// otherwise it changes the default for all shows.
    var speed: Float = 1.0 {
        didSet {
            player.defaultRate = speed
            if isPlaying { player.rate = speed }
            if let podcast = episode?.podcast, podcast.playbackSpeed != nil {
                podcast.playbackSpeed = speed
            } else {
                UserDefaults.standard.set(speed, forKey: "playbackSpeed")
            }
            updateNowPlaying()
        }
    }
    var isScrubbing = false
    var showsFullPlayer = false

    enum SleepTimer: Equatable {
        case off
        case at(Date)
        case endOfEpisode
    }

    private(set) var sleepTimer: SleepTimer = .off
    private(set) var chapters: [Chapter] = []
    private(set) var currentChapterIndex: Int?

    var defaultSpeed: Float {
        let saved = UserDefaults.standard.float(forKey: "playbackSpeed")
        return saved > 0 ? saved : 1.0
    }

    var currentChapter: Chapter? { currentChapterIndex.map { chapters[$0] } }

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    private var itemStatusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var sessionObservers: [NSObjectProtocol] = []
    private var wasPlayingBeforeInterruption = false
    private var syncedSeekID: UUID?
    private var lastSynced: (key: String, position: Double)?
    private var lastSaved: Date = .distantPast
    private var artwork: MPMediaItemArtwork?
    private var sleepTask: Task<Void, Never>?
    // Listening stats, flushed every 30 seconds and on pause or episode change.
    private var pendingListened: Double = 0
    private var pendingContent: Double = 0
    private var lastTickAt: Date?
    private static let lastEpisodeKey = "lastEpisodeKey"

    init() {
        let saved = UserDefaults.standard.float(forKey: "playbackSpeed")
        speed = saved > 0 ? saved : 1.0
        player.defaultRate = speed
        configureSession()
        observeSession()
        configureRemoteCommands()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                self?.isPlaying = status != .paused
                self?.isBuffering = status == .waitingToPlayAtSpecifiedRate
                if status == .playing { self?.playbackError = nil }
                self?.updateNowPlaying()
                self?.announce()
            }
        })
    }

    // MARK: - Transport

    func play(_ episode: Episode) {
        if isCurrent(episode), !episode.isPlayed {
            togglePlayPause()
            return
        }
        load(episode, autoplay: true)
    }

    func isCurrent(_ episode: Episode) -> Bool { self.episode?.key == episode.key }

    /// Plays an episode from a point, e.g. a timestamp tapped in its notes.
    func play(_ episode: Episode, from seconds: TimeInterval) {
        if isCurrent(episode), !episode.isPlayed {
            seek(to: seconds)
            if !isPlaying { resume() }
        } else {
            episode.isPlayed = false
            episode.playbackPosition = seconds
            load(episode, autoplay: true)
        }
    }

    /// Plays an episode by its key (from a widget or the watch).
    func play(key: String) {
        guard let context = AppEnvironment.container?.mainContext else { return }
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        guard let found = try? context.fetch(descriptor).first else { return }
        if isCurrent(found), !found.isPlayed { resume() } else { load(found, autoplay: true) }
    }

    func load(_ episode: Episode, autoplay: Bool) {
        saveProgress()
        flushStats()
        self.episode = episode
        playbackError = nil
        syncedSeekID = nil
        UserDefaults.standard.set(episode.key, forKey: Self.lastEpisodeKey)
        if episode.isPlayed {
            episode.isPlayed = false
            episode.playbackPosition = 0
            ListeningSync.shared.recordPlayback([episode])
        }
        episode.lastPlayedAt = .now
        episode.queueOrder = nil // it's playing now, so it leaves Up Next
        speed = episode.podcast?.playbackSpeed ?? defaultSpeed
        // Skip the intro on a fresh start.
        let intro = Double(episode.podcast?.skipIntro ?? 0)
        if episode.playbackPosition < intro { episode.playbackPosition = intro }
        duration = episode.duration
        currentTime = episode.playbackPosition
        artwork = nil
        loadArtwork(for: episode)
        chapters = episode.chapters
        updateCurrentChapterIndex()
        if !episode.chaptersChecked { loadChapters(for: episode) }

        let local = episode.localFileURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let item = AVPlayerItem(url: local ?? episode.audioURL)
        observeItem(item)
        player.replaceCurrentItem(with: item)
        if episode.playbackPosition > 0 {
            player.seek(to: CMTime(seconds: episode.playbackPosition, preferredTimescale: 600))
        }
        Task {
            if let d = try? await item.asset.load(.duration), d.seconds.isFinite, d.seconds > 0,
               self.player.currentItem === item {
                self.duration = d.seconds
                if episode.duration == 0 { episode.duration = d.seconds }
                self.updateNowPlaying()
            }
        }
        if autoplay {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.playImmediately(atRate: speed)
        }
        updateNowPlaying()
        announce()
    }

    /// Tells CarPlay and the watch that what's playing changed.
    private func announce() {
        NotificationCenter.default.post(name: .orbitPlaybackChanged, object: nil)
        WatchSync.shared.schedulePush()
        WidgetSync.schedule()
    }

    func togglePlayPause() {
        guard episode != nil else { return }
        if isPlaying { pause() } else { resume() }
    }

    func resume() {
        if playbackError != nil {
            retryPlayback()
            return
        }
        if let episode, episode.isPlayed {
            load(episode, autoplay: true)
            return
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.playImmediately(atRate: speed)
    }

    /// Reloads the current episode from the current position after a playback error.
    func retryPlayback() {
        guard let episode else { return }
        playbackError = nil
        load(episode, autoplay: true)
    }

    /// Switches the loaded item from its downloaded file to the remote stream at the current
    /// position before the file is removed from disk.
    func switchToRemoteStreamIfLoaded(_ episode: Episode) {
        guard isCurrent(episode) else { return }
        guard let asset = player.currentItem?.asset as? AVURLAsset, asset.url.isFileURL else { return }
        let position = currentTime
        let wasPlaying = !episode.isPlayed && (isPlaying || player.timeControlStatus != .paused)
        playbackError = nil
        syncedSeekID = nil
        let item = AVPlayerItem(url: episode.audioURL)
        observeItem(item)
        player.replaceCurrentItem(with: item)
        if position > 0 {
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
        }
        if wasPlaying {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.playImmediately(atRate: speed)
        }
        updateNowPlaying()
    }

    func pause() {
        player.pause()
        saveProgress()
        flushStats()
    }

    /// Puts the last episode back in the player (paused) after the app was closed.
    func restoreLastEpisode() {
        guard episode == nil, let key = UserDefaults.standard.string(forKey: Self.lastEpisodeKey),
              let context = AppEnvironment.container?.mainContext else { return }
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        guard let saved = try? context.fetch(descriptor).first, !saved.isPlayed else { return }
        load(saved, autoplay: false)
    }

    private func flushStats(finished: Int = 0) {
        defer { pendingListened = 0; pendingContent = 0 }
        guard let episode, let context = AppEnvironment.container?.mainContext else { return }
        ListeningStats.record(episode, listened: pendingListened, content: pendingContent, finished: finished, context: context)
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func seek(to time: TimeInterval) {
        let target = max(0, duration > 0 ? min(time, duration - 1) : time)
        syncedSeekID = nil
        currentTime = target
        if updateCurrentChapterIndex() {
            updateNowPlaying()
            if !chapters.isEmpty { NotificationCenter.default.post(name: .orbitChaptersChanged, object: nil) }
        }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                self?.saveProgress()
                self?.updateNowPlaying()
            }
        }
    }

    // MARK: - Up Next

    /// Episodes queued after the current one, in play order.
    func queue() -> [Episode] {
        guard let context = AppEnvironment.container?.mainContext else { return [] }
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.queueOrder != nil },
                                                  sortBy: [SortDescriptor(\.queueOrder)])
        return (try? context.fetch(descriptor)) ?? []
    }

    func playNext(_ episode: Episode) {
        guard !isCurrent(episode) else { return }
        episode.queueOrder = (queue().first?.queueOrder ?? 0) - 1
        saveQueue()
    }

    func addToQueue(_ episode: Episode) {
        guard !isCurrent(episode) else { return }
        episode.queueOrder = (queue().last?.queueOrder ?? 0) + 1
        saveQueue()
    }

    func removeFromQueue(_ episode: Episode) {
        episode.queueOrder = nil
        saveQueue()
    }

    func moveQueue(from source: IndexSet, to destination: Int) {
        var items = queue()
        items.move(fromOffsets: source, toOffset: destination)
        for (index, episode) in items.enumerated() { episode.queueOrder = Double(index) }
        saveQueue()
    }

    /// Play the selection first, then continue with the rest of the existing queue.
    func playInOrder(_ episodes: [Episode]) {
        guard let first = episodes.first else { return }
        let selected = Set(episodes.map(\.key))
        let remaining = queue().filter { !selected.contains($0.key) }
        if !isCurrent(first) || first.isPlayed {
            load(first, autoplay: true)
        } else {
            first.queueOrder = nil
            resume()
        }
        for (index, episode) in (Array(episodes.dropFirst()) + remaining).enumerated() {
            episode.queueOrder = Double(index)
        }
        saveQueue()
    }

    func clearQueue() {
        for episode in queue() { episode.queueOrder = nil }
        saveQueue()
    }

    /// Starts the first episode in Up Next. Returns false if Up Next is empty.
    @discardableResult
    func playNextInQueue() -> Bool {
        guard let next = queue().first(where: { !isCurrent($0) }) else { return false }
        load(next, autoplay: true)
        return true
    }

    private func saveQueue() {
        try? AppEnvironment.container?.mainContext.save()
        announce()
    }

    // MARK: - Sleep timer

    func setSleepTimer(_ timer: SleepTimer) {
        sleepTask?.cancel()
        sleepTask = nil
        player.volume = 1
        sleepTimer = timer
        guard case .at(let date) = timer else { return }
        sleepTask = Task { [weak self] in
            let fade: TimeInterval = 8
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow - fade)))
            guard !Task.isCancelled, let self else { return }
            // Fade out rather than cut off mid-sentence.
            let steps = 16
            for step in 1...steps {
                guard !Task.isCancelled else { return }
                self.player.volume = Float(steps - step) / Float(steps)
                try? await Task.sleep(for: .seconds(fade / Double(steps)))
            }
            guard !Task.isCancelled else { return }
            self.pause()
            self.setSleepTimer(.off)
        }
    }

    func setSleepTimer(minutes: Int) {
        setSleepTimer(.at(.now.addingTimeInterval(TimeInterval(minutes * 60))))
    }

    // MARK: - Chapters

    func seek(to chapter: Chapter) {
        seek(to: chapter.start)
        if !isPlaying { resume() }
    }

    /// Reads chapters again for the playing episode if it has none yet (e.g. once its download lands).
    func reloadChaptersIfNeeded(for episode: Episode) {
        guard isCurrent(episode), chapters.isEmpty, !episode.chaptersChecked else { return }
        loadChapters(for: episode)
    }

    private func loadChapters(for episode: Episode) {
        let key = episode.key
        let audio = episode.audioURL
        let local = episode.localFileURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let chaptersURL = episode.chaptersURL
        Task {
            var found = await Chapters.read(audio: audio, localFile: local, chaptersURL: chaptersURL)
            // AAC (.m4a) episodes keep chapters in the file's own track, which AVFoundation reads.
            if found?.isEmpty == true, let system = await Self.systemChapters(local ?? audio) { found = system }
            // Couldn't reach the file: leave it unchecked so the next play tries again.
            guard let found else { return }
            episode.chaptersData = found.isEmpty ? nil : try? JSONEncoder().encode(found)
            episode.chaptersChecked = true
            try? episode.modelContext?.save()
            if self.episode?.key == key {
                self.chapters = found
                self.updateCurrentChapterIndex()
                self.updateNowPlaying()
                NotificationCenter.default.post(name: .orbitChaptersChanged, object: nil)
            }
        }
    }

    @discardableResult
    private func updateCurrentChapterIndex() -> Bool {
        let next = chapters.lastIndex { $0.start <= currentTime + 0.5 }
        guard next != currentChapterIndex else { return false }
        currentChapterIndex = next
        return true
    }

    private nonisolated static func systemChapters(_ url: URL) async -> [Chapter]? {
        let asset = AVURLAsset(url: url)
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages),
              !groups.isEmpty else { return nil }
        var chapters: [Chapter] = []
        for group in groups {
            let titleItem = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
            let title = (try? await titleItem?.load(.stringValue)) ?? nil
            chapters.append(Chapter(start: group.timeRange.start.seconds, title: title ?? ""))
        }
        return chapters.filter { $0.start.isFinite }.sorted { $0.start < $1.start }
    }

    /// Episodes checked before chapters were retried on failure may have been marked as having
    /// none after a dropped connection. Check those once more.
    static func recheckMissingChapters(_ context: ModelContext) {
        let flag = "chaptersRecheck1"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        let missing = (try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.chaptersChecked && $0.chaptersData == nil }))) ?? []
        for episode in missing { episode.chaptersChecked = false }
        try? context.save()
        UserDefaults.standard.set(true, forKey: flag)
    }

    // MARK: - Internals

    private func tick(_ seconds: TimeInterval) {
        if isPlaying && !isBuffering {
            let now = Date.now
            if let last = lastTickAt {
                let elapsed = min(2, now.timeIntervalSince(last))
                pendingListened += elapsed
                pendingContent += elapsed * Double(speed)
            }
            lastTickAt = now
            if pendingListened >= 30 { flushStats() }
        } else {
            lastTickAt = nil
        }
        guard seconds.isFinite, !isScrubbing, syncedSeekID == nil else { return }
        currentTime = seconds
        // Lock Screen and CarPlay show the chapter number, so refresh it when the chapter changes.
        if updateCurrentChapterIndex() {
            updateNowPlaying()
            if !chapters.isEmpty { NotificationCenter.default.post(name: .orbitChaptersChanged, object: nil) }
        }
        // Each save refreshes every list on screen, so not too often. Pause and episode
        // changes save straight away.
        if Date.now.timeIntervalSince(lastSaved) > 20 { saveProgress(sync: false) }
    }

    /// Saves the position locally. `sync` sends it to iCloud too: on pause, episode change and
    /// backgrounding, but not on the periodic save during playback (too chatty on poor signal).
    func saveProgress(sync: Bool = true) {
        lastSaved = .now
        guard let episode, !episode.isPlayed else { return }
        if episode.playbackPosition != currentTime {
            episode.playbackPosition = currentTime
            try? episode.modelContext?.save()
        }
        guard sync, lastSynced?.key != episode.key || lastSynced?.position != currentTime else { return }
        lastSynced = (episode.key, currentTime)
        ListeningSync.shared.recordPlayback([episode])
    }

    /// Defer a remote update while this item is actively playing on this device.
    func applySyncedPlayback(to episode: Episode, position: Double, played: Bool) -> Bool {
        let current = isCurrent(episode)
        guard !current || player.timeControlStatus == .paused else { return false }
        let position = played || !position.isFinite ? 0 : max(0, position)
        guard episode.playbackPosition != position || episode.isPlayed != played else { return true }
        episode.playbackPosition = position
        episode.isPlayed = played
        if current {
            currentTime = position
            updateCurrentChapterIndex()
            lastSaved = .now
            let seekID = UUID()
            syncedSeekID = seekID
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) { [weak self] _ in
                Task { @MainActor in
                    if self?.syncedSeekID == seekID { self?.syncedSeekID = nil }
                }
            }
            updateNowPlaying()
            announce()
        }
        return true
    }

    private func observeItem(_ item: AVPlayerItem) {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil

        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let episode = self.episode else { return }
                episode.isPlayed = true
                episode.playbackPosition = 0
                try? episode.modelContext?.save()
                ListeningSync.shared.recordPlayback([episode])
                self.currentTime = 0
                self.updateCurrentChapterIndex()
                DownloadManager.shared.episodePlayed(episode)
                self.flushStats(finished: 1)
                if self.sleepTimer == .endOfEpisode {
                    self.setSleepTimer(.off)
                } else {
                    self.playNextInQueue()
                }
            }
        }

        failureObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak item] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.handlePlaybackFailure(error)
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let error = observedItem.error
            Task { @MainActor in
                guard let self, self.player.currentItem === observedItem else { return }
                self.handlePlaybackFailure(error)
            }
        }
    }

    private func handlePlaybackFailure(_ error: Error?) {
        isPlaying = false
        isBuffering = false
        saveProgress()
        flushStats()
        playbackError = Self.errorMessage(for: error)
        updateNowPlaying()
        announce()
    }

    private static func errorMessage(for error: Error?) -> String {
        if let urlError = error as? URLError, urlError.code == .notConnectedToInternet {
            return "You’re offline. Check your connection and try again."
        }
        if let message = error?.localizedDescription, !message.isEmpty {
            return message
        }
        return "Couldn’t play this episode."
    }

    private func configureSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
    }

    private func observeSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        sessionObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.handleInterruption(note) }
        })
        sessionObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.handleRouteChange(note) }
        })
    }

    private func handleInterruption(_ note: Notification) {
        guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying || player.timeControlStatus != .paused
            saveProgress()
            flushStats()
        case .ended:
            let shouldResume = wasPlayingBeforeInterruption
            wasPlayingBeforeInterruption = false
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if shouldResume && options.contains(.shouldResume) {
                resume()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
        if reason == .oldDeviceUnavailable, isPlaying || player.timeControlStatus != .paused {
            pause()
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForward)]
        center.skipForwardCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.skip(by: Self.skipForward) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBack)]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.skip(by: -Self.skipBack) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { self?.seek(to: event.positionTime) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let episode else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: episode.podcast?.title ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(speed),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        if let index = currentChapterIndex {
            info[MPNowPlayingInfoPropertyChapterNumber] = index
            info[MPNowPlayingInfoPropertyChapterCount] = chapters.count
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Built outside the main actor: MediaPlayer calls the handler on a background queue.
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func loadArtwork(for episode: Episode) {
        guard let url = episode.displayArtwork else { return }
        let key = episode.key
        Task {
            guard let image = await ArtworkCache.shared.image(url, size: 768),
                  self.episode?.key == key else { return }
            self.artwork = Self.makeArtwork(image)
            self.updateNowPlaying()
        }
    }
}

extension Notification.Name {
    static let orbitPlaybackChanged = Notification.Name("orbitPlaybackChanged")
    /// The playing episode's chapters loaded, or the current chapter changed.
    static let orbitChaptersChanged = Notification.Name("orbitChaptersChanged")
}
