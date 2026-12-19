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
    /// Skip lengths, chosen in Settings (7, 15, 20, 30 or 45 seconds).
    static var skipBack: TimeInterval { TimeInterval(skipBackSeconds) }
    static var skipForward: TimeInterval { TimeInterval(skipForwardSeconds) }
    static var skipBackSeconds: Int {
        let saved = UserDefaults.standard.integer(forKey: SkipInterval.backKey)
        return SkipInterval.options.contains(saved) ? saved : SkipInterval.defaultBack
    }
    static var skipForwardSeconds: Int {
        let saved = UserDefaults.standard.integer(forKey: SkipInterval.forwardKey)
        return SkipInterval.options.contains(saved) ? saved : SkipInterval.defaultForward
    }

    /// Tells the Lock Screen, Control Centre, CarPlay and the watch the new skip lengths.
    func applySkipIntervals() {
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForward)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBack)]
        WidgetSync.schedule()
    }

    private(set) var episode: Episode?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var isUsingAudioEngine = false
    private(set) var playbackError: String?
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// Pauses in the playing download, once analysed. Nil while streaming or still analysing.
    private(set) var silenceMap: SilenceMap?
    /// True while the playing download is being scanned for pauses.
    private(set) var isAnalysingSilence = false
    /// Current speed. If the show has its own speed, changing this updates that show;
    /// otherwise it changes the default for all shows.
    var speed: Float = 1.0 {
        didSet {
            player.defaultRate = speed
            if !isUsingAudioEngine && isPlaying { player.rate = speed }
            orbitEngine.setSpeed(speed)
            if oldValue != speed {
                if let podcast = episode?.podcast, podcast.playbackSpeed != nil {
                    podcast.playbackSpeed = speed
                } else {
                    UserDefaults.standard.set(speed, forKey: "playbackSpeed")
                }
            }
            updateNowPlaying()
        }
    }
    /// Current Voice Boost level. Updates the show override if set, otherwise the global default.
    var voiceBoost: VoiceBoost = .off {
        didSet {
            orbitEngine.setVoiceBoost(voiceBoost)
            guard oldValue != voiceBoost else { return }
            if let podcast = episode?.podcast, podcast.voiceBoost != nil {
                podcast.voiceBoost = voiceBoost
            } else {
                UserDefaults.standard.set(voiceBoost.rawValue, forKey: VoiceBoost.storageKey)
            }
        }
    }
    /// Current Smart Speed level. Updates the show override if set, otherwise the global default.
    var smartSpeed: SmartSpeed = .off {
        didSet {
            orbitEngine.setSmartSpeed(smartSpeed)
            if smartSpeed != .off, silenceMap == nil, isUsingAudioEngine, let episode { loadSilenceMap(for: episode) }
            guard oldValue != smartSpeed else { return }
            if let podcast = episode?.podcast, podcast.smartSpeed != nil {
                podcast.smartSpeed = smartSpeed
            } else {
                UserDefaults.standard.set(smartSpeed.rawValue, forKey: SmartSpeed.storageKey)
            }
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

    var defaultVoiceBoost: VoiceBoost {
        VoiceBoost(rawValue: UserDefaults.standard.string(forKey: VoiceBoost.storageKey) ?? "") ?? .off
    }

    var defaultSmartSpeed: SmartSpeed {
        SmartSpeed(rawValue: UserDefaults.standard.string(forKey: SmartSpeed.storageKey) ?? "") ?? .off
    }

    var currentChapter: Chapter? { currentChapterIndex.map { chapters[$0] } }

    private let player = AVPlayer()
    private let orbitEngine = OrbitAudioEngine()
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
    private var pendingSmartSpeedSaved: Double = 0
    private var lastTickAt: Date?
    private static let lastEpisodeKey = "lastEpisodeKey"

    private var isActivelyPlaying: Bool {
        isUsingAudioEngine ? orbitEngine.isPlaying : (player.timeControlStatus != .paused)
    }

    init() {
        let saved = UserDefaults.standard.float(forKey: "playbackSpeed")
        speed = saved > 0 ? saved : 1.0
        voiceBoost = VoiceBoost(rawValue: UserDefaults.standard.string(forKey: VoiceBoost.storageKey) ?? "") ?? .off
        smartSpeed = SmartSpeed(rawValue: UserDefaults.standard.string(forKey: SmartSpeed.storageKey) ?? "") ?? .off
        player.defaultRate = speed
        orbitEngine.setSpeed(speed)
        orbitEngine.setVoiceBoost(voiceBoost)
        orbitEngine.setSmartSpeed(smartSpeed)
        configureEngineCallbacks()
        configureSession()
        observeSession()
        configureRemoteCommands()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isUsingAudioEngine else { return }
                self.tick(time.seconds)
            }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                guard let self, !self.isUsingAudioEngine else { return }
                self.isPlaying = status != .paused
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate
                if status == .playing { self.playbackError = nil }
                self.updateNowPlaying()
                self.announce()
            }
        })
    }

    /// Updates global Voice Boost default and applies it immediately if the current show uses the default.
    func applyDefaultVoiceBoost(_ boost: VoiceBoost) {
        UserDefaults.standard.set(boost.rawValue, forKey: VoiceBoost.storageKey)
        if episode?.podcast?.voiceBoost == nil {
            voiceBoost = boost
        }
    }

    /// Updates global Smart Speed default and applies it immediately if the current show uses the default.
    func applyDefaultSmartSpeed(_ mode: SmartSpeed) {
        UserDefaults.standard.set(mode.rawValue, forKey: SmartSpeed.storageKey)
        if episode?.podcast?.smartSpeed == nil {
            smartSpeed = mode
        }
    }

    private func configureEngineCallbacks() {
        orbitEngine.onTimeUpdate = { [weak self] time, wall, audio, smartSaved in
            guard let self, self.isUsingAudioEngine else { return }
            self.engineTick(time: time, wall: wall, audio: audio, smartSaved: smartSaved)
        }
        orbitEngine.onDidPlayToEnd = { [weak self] in
            guard let self, self.isUsingAudioEngine else { return }
            self.handleEpisodeDidFinish()
        }
        orbitEngine.onPlayingChanged = { [weak self] playing in
            guard let self, self.isUsingAudioEngine else { return }
            self.isPlaying = playing
            self.isBuffering = false
            if playing { self.playbackError = nil }
            self.updateNowPlaying()
            self.announce()
        }
        orbitEngine.onFailure = { [weak self] error in
            guard let self, self.isUsingAudioEngine else { return }
            self.handlePlaybackFailure(error)
        }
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
        voiceBoost = episode.podcast?.voiceBoost ?? defaultVoiceBoost
        smartSpeed = episode.podcast?.smartSpeed ?? defaultSmartSpeed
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
        silenceMap = nil
        isAnalysingSilence = false
        if let local, let engineDuration = try? orbitEngine.load(url: local, at: episode.playbackPosition) {
            loadSilenceMap(for: episode)
            player.pause()
            clearItemObservers()
            player.replaceCurrentItem(with: nil)
            isUsingAudioEngine = true
            isBuffering = false
            if engineDuration.isFinite, engineDuration > 0 {
                duration = engineDuration
                if episode.duration == 0 { episode.duration = engineDuration }
            }
            if autoplay {
                try? AVAudioSession.sharedInstance().setActive(true)
                do {
                    try orbitEngine.play()
                    isPlaying = true
                } catch {
                    handlePlaybackFailure(error)
                }
            } else {
                isPlaying = false
            }
            updateNowPlaying()
            announce()
            return
        }

        orbitEngine.stop()
        isUsingAudioEngine = false
        if DemoData.isActive && local == nil {
            player.pause()
            clearItemObservers()
            player.replaceCurrentItem(with: nil)
            isPlaying = false
            isBuffering = false
            updateNowPlaying()
            announce()
            return
        }
        let item = AVPlayerItem(url: local ?? episode.audioURL)
        observeItem(item)
        player.replaceCurrentItem(with: item)
        if episode.playbackPosition > 0 {
            player.seek(to: CMTime(seconds: episode.playbackPosition, preferredTimescale: 600))
        }
        Task {
            if let d = try? await item.asset.load(.duration), d.seconds.isFinite, d.seconds > 0,
               !self.isUsingAudioEngine, self.player.currentItem === item {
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

    /// Finds the pauses in the playing download (instantly if it was analysed before) and hands
    /// them to the engine so Smart Speed can cut them.
    private func loadSilenceMap(for episode: Episode) {
        guard let url = episode.localFileURL else { return }
        let key = episode.key
        if let saved = SilenceMapStore.load(key) {
            silenceMap = saved
            orbitEngine.setSilenceMap(saved)
            return
        }
        // Only scan on demand when Smart Speed is on; downloads are also scanned in the background.
        guard smartSpeed != .off, !isAnalysingSilence else { return }
        isAnalysingSilence = true
        Task {
            let map = await SilenceAnalysis.shared.map(for: key, file: url)
            guard self.episode?.key == key, self.isUsingAudioEngine else { return }
            self.isAnalysingSilence = false
            self.silenceMap = map
            self.orbitEngine.setSilenceMap(map)
        }
    }

    /// Real listening time left at the current speed, after Smart Speed's cuts. Nil when it
    /// would be the same as the plain time remaining.
    var listeningTimeLeft: TimeInterval? {
        let remaining = max(0, duration - currentTime)
        var left = remaining
        if isUsingAudioEngine, let keep = smartSpeed.keepSeconds, let silenceMap {
            left -= silenceMap.removed(after: currentTime, keeping: keep)
        }
        left /= Double(max(speed, 0.1))
        return abs(left - remaining) >= 1 ? max(0, left) : nil
    }

    /// Tells CarPlay and the watch that what's playing changed.
    private func announce() {
        NotificationCenter.default.post(name: .orbitPlaybackChanged, object: nil)
        WatchSync.shared.schedulePush()
        WidgetSync.schedule()
    }

    func togglePlayPause() {
        guard episode != nil else { return }
        // Go by what the audio is actually doing, not the button's last state, so a tap
        // (AirPods, car, Lock Screen) resumes if playback has stalled silently.
        if isPlaying && isActivelyPlaying { pause() } else { resume() }
    }

    func resume() {
        PlaybackLog.shared.add("resume: engine=\(isUsingAudioEngine) playedFlag=\(episode?.isPlayed ?? false) error=\(playbackError ?? "none") route=\(PlaybackLog.route)")
        if playbackError != nil {
            retryPlayback()
            return
        }
        if let episode, episode.isPlayed {
            load(episode, autoplay: true)
            return
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        if isUsingAudioEngine {
            do {
                try orbitEngine.play()
                PlaybackLog.shared.add("  after play: " + orbitEngine.diagnostics)
                watchForStall()
            } catch {
                PlaybackLog.shared.add("  engine play failed: \(error.localizedDescription)")
                handlePlaybackFailure(error)
            }
        } else {
            player.playImmediately(atRate: speed)
            PlaybackLog.shared.add("  standard player rate=\(player.rate) status=\(player.timeControlStatus.rawValue) item=\(player.currentItem?.status.rawValue ?? -1)")
        }
    }

    /// Checks that a downloaded episode really is moving after a resume or seek. If the position
    /// is stuck while the app shows "playing", restart output once; if that fails too, switch
    /// this episode to the standard player so it plays rather than sitting silent.
    private func watchForStall(attempt: Int = 0) {
        guard isUsingAudioEngine else { return }
        let start = orbitEngine.currentTime
        let key = episode?.key
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.isUsingAudioEngine, self.episode?.key == key, self.orbitEngine.isPlaying else { return }
            guard abs(self.orbitEngine.currentTime - start) < 0.2 else {  // moving: fine
                PlaybackLog.shared.add("  check after 1.5 s: moving (\(self.orbitEngine.diagnostics))")
                return
            }
            PlaybackLog.shared.add("  check after 1.5 s: STALLED, attempt \(attempt): \(self.orbitEngine.diagnostics)")
            if attempt == 0 {
                try? AVAudioSession.sharedInstance().setActive(true)
                do {
                    try self.orbitEngine.restart()
                    self.watchForStall(attempt: 1)
                } catch {
                    self.switchToStandardPlayer()
                }
            } else {
                self.switchToStandardPlayer()
            }
        }
    }

    /// Plays the current download through AVPlayer from the same position (no Smart Speed or
    /// Voice Boost) after the audio engine failed to produce sound.
    private func switchToStandardPlayer() {
        guard isUsingAudioEngine, let episode, let local = episode.localFileURL else { return }
        PlaybackLog.shared.add("  switching this episode to the standard player")
        let position = orbitEngine.currentTime
        orbitEngine.stop()
        isUsingAudioEngine = false
        let item = AVPlayerItem(url: local)
        observeItem(item)
        player.replaceCurrentItem(with: item)
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
        try? AVAudioSession.sharedInstance().setActive(true)
        player.playImmediately(atRate: speed)
        currentTime = position
        updateNowPlaying()
        announce()
    }

    /// Stops playback and clears the player, so the mini player goes away until the next episode
    /// is played. Progress is saved first.
    func closePlayer() {
        guard episode != nil else { return }
        PlaybackLog.shared.add("close player")
        pause()
        if isUsingAudioEngine {
            orbitEngine.stop()
            isUsingAudioEngine = false
        } else {
            clearItemObservers()
            player.replaceCurrentItem(with: nil)
        }
        episode = nil
        isPlaying = false
        isBuffering = false
        playbackError = nil
        currentTime = 0
        duration = 0
        chapters = []
        silenceMap = nil
        showsFullPlayer = false
        UserDefaults.standard.removeObject(forKey: Self.lastEpisodeKey)
        updateNowPlaying()
        announce()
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
        let localEngine = isUsingAudioEngine
        let localPlayer = (player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true
        guard localEngine || localPlayer else { return }
        let position = localEngine ? orbitEngine.currentTime : currentTime
        let wasPlaying = !episode.isPlayed && (isPlaying || isActivelyPlaying)
        if localEngine {
            orbitEngine.stop()
            isUsingAudioEngine = false
        }
        playbackError = nil
        syncedSeekID = nil
        currentTime = position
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
        PlaybackLog.shared.add("pause: engine=\(isUsingAudioEngine)")
        if isUsingAudioEngine {
            orbitEngine.pause()
            currentTime = orbitEngine.currentTime
            isPlaying = false
            updateNowPlaying()
        } else {
            player.pause()
        }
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
        defer { pendingListened = 0; pendingContent = 0; pendingSmartSpeedSaved = 0 }
        guard let episode, let context = AppEnvironment.container?.mainContext else { return }
        ListeningStats.record(episode, listened: pendingListened, content: pendingContent,
                              smartSpeedSaved: pendingSmartSpeedSaved, finished: finished, context: context)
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
        if isUsingAudioEngine {
            orbitEngine.seek(to: target)
            if orbitEngine.isPlaying { watchForStall() }
            saveProgress()
            updateNowPlaying()
        } else {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
                Task { @MainActor in
                    self?.saveProgress()
                    self?.updateNowPlaying()
                }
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
        setOutputVolume(1)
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
                self.setOutputVolume(Float(steps - step) / Float(steps))
                try? await Task.sleep(for: .seconds(fade / Double(steps)))
            }
            guard !Task.isCancelled else { return }
            self.pause()
            self.setSleepTimer(.off)
        }
    }

    private func setOutputVolume(_ value: Float) {
        player.volume = value
        orbitEngine.volume = value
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

    private func engineTick(time: TimeInterval, wall: Double, audio: Double, smartSaved: Double) {
        if wall > 0 {
            pendingListened += wall
            pendingContent += audio
            pendingSmartSpeedSaved += smartSaved
            if pendingListened >= 30 { flushStats() }
        }
        guard time.isFinite, !isScrubbing, syncedSeekID == nil else { return }
        currentTime = time
        if updateCurrentChapterIndex() {
            updateNowPlaying()
            if !chapters.isEmpty { NotificationCenter.default.post(name: .orbitChaptersChanged, object: nil) }
        } else if smartSaved > 0.1 {
            // Keep Lock Screen elapsed time in step as Smart Speed skips pauses.
            updateNowPlaying()
        }
        if Date.now.timeIntervalSince(lastSaved) > 20 { saveProgress(sync: false) }
    }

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
        guard !current || !isActivelyPlaying else { return false }
        let position = played || !position.isFinite ? 0 : max(0, position)
        guard episode.playbackPosition != position || episode.isPlayed != played else { return true }
        if current { PlaybackLog.shared.add("iCloud sync moved the current episode to \(Int(position)) s, played=\(played)") }
        episode.playbackPosition = position
        episode.isPlayed = played
        if current {
            currentTime = position
            updateCurrentChapterIndex()
            lastSaved = .now
            if isUsingAudioEngine {
                orbitEngine.seek(to: position)
            } else {
                let seekID = UUID()
                syncedSeekID = seekID
                player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) { [weak self] _ in
                    Task { @MainActor in
                        if self?.syncedSeekID == seekID { self?.syncedSeekID = nil }
                    }
                }
            }
            updateNowPlaying()
            announce()
        }
        return true
    }

    private func clearItemObservers() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil
        failureObserver = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
    }

    private func handleEpisodeDidFinish() {
        guard let episode else { return }
        episode.isPlayed = true
        episode.playbackPosition = 0
        try? episode.modelContext?.save()
        ListeningSync.shared.recordPlayback([episode])
        currentTime = 0
        updateCurrentChapterIndex()
        DownloadManager.shared.episodePlayed(episode)
        flushStats(finished: 1)
        if sleepTimer == .endOfEpisode {
            setSleepTimer(.off)
        } else {
            playNextInQueue()
        }
    }

    private func observeItem(_ item: AVPlayerItem) {
        clearItemObservers()

        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isUsingAudioEngine else { return }
                self.handleEpisodeDidFinish()
            }
        }

        failureObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak item] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, !self.isUsingAudioEngine, let item, self.player.currentItem === item else { return }
                self.handlePlaybackFailure(error)
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let error = observedItem.error
            Task { @MainActor in
                guard let self, !self.isUsingAudioEngine, self.player.currentItem === observedItem else { return }
                self.handlePlaybackFailure(error)
            }
        }
    }

    private func handlePlaybackFailure(_ error: Error?) {
        guard !DemoData.isActive else { return }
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
        PlaybackLog.shared.add("interruption \(type == .began ? "began" : "ended") options=\(note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)")
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying || isActivelyPlaying
            if isUsingAudioEngine {
                orbitEngine.pause()
                currentTime = orbitEngine.currentTime
            }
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
        PlaybackLog.shared.add("output changed: reason=\(rawReason) now \(PlaybackLog.route)")
        if reason == .oldDeviceUnavailable, isPlaying || isActivelyPlaying {
            pause()
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { PlaybackLog.shared.add("remote: play"); self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // If iOS still thinks Orbit is playing it sends "pause" for a press meant to
                // resume. Paused already? Then the press can only mean play.
                if self.isPlaying || self.isActivelyPlaying {
                    PlaybackLog.shared.add("remote: pause")
                    self.pause()
                } else {
                    PlaybackLog.shared.add("remote: pause while paused, resuming")
                    self.resume()
                }
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { PlaybackLog.shared.add("remote: toggle"); self?.togglePlayPause() }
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
        // Car steering-wheel and AirPods "next" / "previous" (double and triple tap) send track
        // commands, not skips. Podcasts have no next track here, so they skip instead.
        center.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.skip(by: Self.skipForward) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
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
