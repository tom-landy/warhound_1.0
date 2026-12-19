import Accelerate
import AudioToolbox
import AVFoundation
import Foundation

/// Local-file audio engine powered by AVAudioEngine, providing pitch-preserved playback speed,
/// Voice Boost (speech EQ + dynamics leveling/limiting), and Smart Speed (pauses found in advance
/// by SilenceMap are cut short as the audio is scheduled, so speech is never sped up or clipped).
final class OrbitAudioEngine: @unchecked Sendable {
    /// Delivered on the main actor while playing: (currentTime, wallElapsed, audioDelta, smartSpeedSaved).
    var onTimeUpdate: (@MainActor @Sendable (TimeInterval, Double, Double, Double) -> Void)?
    var onDidPlayToEnd: (@MainActor @Sendable () -> Void)?
    var onPlayingChanged: (@MainActor @Sendable (Bool) -> Void)?
    var onFailure: (@MainActor @Sendable (Error) -> Void)?

    /// A stretch of the file handed to the player node. Smart Speed skips pauses, so the node's
    /// sample count and the file position drift apart; segments map one back to the other.
    private struct Segment {
        let sampleStart: AVAudioFramePosition
        let fileStart: AVAudioFramePosition
        let length: AVAudioFramePosition
    }

    private struct Cut {
        let start: AVAudioFramePosition
        let end: AVAudioFramePosition
    }

    private let queue = DispatchQueue(label: "com.warhound.orbit.audio-engine", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    private let dynamics: AVAudioUnitEffect

    private var nodesAttached = false
    private var connectedFormat: AVAudioFormat?
    private var configObserver: NSObjectProtocol?

    private var file: AVAudioFile?
    private var fileURL: URL?
    private var fileSampleRate: Double = 44_100
    private var fileLength: AVAudioFramePosition = 0
    private var chunkFrames: AVAudioFrameCount = 1764

    private var generation: UInt64 = 0
    private var baseFrame: AVAudioFramePosition = 0
    private var lastKnownFrame: AVAudioFramePosition = 0
    private var hasStartedSinceSeek = false
    private var scheduledBufferCount = 0
    private var reachedEOF = false
    private var isPlayingState = false
    private var loadedDuration: TimeInterval = 0

    private var baseSpeed: Float = 1.0
    private var smartSpeed: SmartSpeed = .off
    private var voiceBoost: VoiceBoost = .off
    private var outputVolume: Float = 1.0

    private var silenceMap: SilenceMap?
    private var cuts: [Cut] = []
    private var segments: [Segment] = []
    private var scheduledSamples: AVAudioFramePosition = 0
    private var fadeInNext = false
    private var lastTickFrame: AVAudioFramePosition = 0
    private static let fadeSeconds = 0.006

    private var tickTimer: DispatchSourceTimer?
    private var lastTickUptime: TimeInterval?
    private var lastReportedAudioTime: TimeInterval = 0
    private var pendingWall: Double = 0
    private var pendingAudio: Double = 0
    private var pendingSmartSaved: Double = 0
    private var ticksSincePublish = 0

    private static let targetQueueDepth = 12 // ~480 ms lookahead
    private static let chunkDurationSeconds = 0.04

    init() {
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        dynamics = AVAudioUnitEffect(audioComponentDescription: desc)
        timePitch.pitch = 0
        timePitch.overlap = 8.0

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        tickTimer?.cancel()
        engine.stop()
    }

    // MARK: - Public API

    var isLoaded: Bool {
        queue.sync { file != nil }
    }

    var isPlaying: Bool {
        queue.sync { isPlayingState }
    }

    var duration: TimeInterval {
        queue.sync { loadedDuration }
    }

    var currentTime: TimeInterval {
        queue.sync { currentTimeLocked() }
    }

    var volume: Float {
        get { queue.sync { outputVolume } }
        set {
            queue.sync {
                outputVolume = max(0, min(1, newValue))
                engine.mainMixerNode.outputVolume = outputVolume
            }
        }
    }

    func setSpeed(_ speed: Float) {
        queue.sync {
            baseSpeed = max(0.5, min(3.0, speed))
            applyEffectiveRateLocked()
        }
    }

    func setVoiceBoost(_ boost: VoiceBoost) {
        queue.sync {
            voiceBoost = boost
            applyVoiceBoostLocked()
        }
    }

    func setSmartSpeed(_ mode: SmartSpeed) {
        queue.sync {
            smartSpeed = mode
            rebuildCutsLocked()
        }
    }

    /// The pauses in the loaded file. Can arrive after playback starts; audio already queued
    /// (under half a second) plays as it was.
    func setSilenceMap(_ map: SilenceMap?) {
        queue.sync {
            silenceMap = map
            rebuildCutsLocked()
        }
    }

    /// Loads a local audio file at `position` seconds. Throws if AVAudioFile cannot open it,
    /// allowing the caller to fall back to AVPlayer.
    @discardableResult
    func load(url: URL, at position: TimeInterval) throws -> TimeInterval {
        try queue.sync {
            stopLocked(clearFile: true)
            let opened = try AVAudioFile(forReading: url)
            let format = opened.processingFormat
            guard format.sampleRate > 0, opened.length > 0 else {
                throw URLError(.cannotDecodeContentData)
            }

            configureGraphLocked(for: format)

            file = opened
            fileURL = url
            fileSampleRate = format.sampleRate
            fileLength = opened.length
            loadedDuration = Double(opened.length) / format.sampleRate
            chunkFrames = max(512, AVAudioFrameCount((format.sampleRate * Self.chunkDurationSeconds).rounded()))

            silenceMap = nil
            rebuildCutsLocked()
            applyVoiceBoostLocked()
            applyEffectiveRateLocked()
            engine.mainMixerNode.outputVolume = outputVolume

            let targetFrame = clampedFrameLocked(for: position)
            seekInternalLocked(to: targetFrame, resume: false)
            return loadedDuration
        }
    }

    func play() throws {
        try queue.sync {
            guard file != nil else { return }
            // Resuming after a pause: always rebuild the queue at the exact paused frame and
            // restart the node (and the engine if needed). While paused, iOS can stop the engine,
            // switch the output (AirPods, car) or drop queued audio, and resuming the old node
            // then reports "playing" while nothing is heard.
            if hasStartedSinceSeek, let file {
                // Rewire to whatever output is current before restarting. Bluetooth headphones
                // (AirPods) can switch output while paused without the engine noticing, and then
                // it "plays" into the old output: the position moves but nothing is heard.
                let frame = lastKnownFrame
                rebuildGraphLocked(for: file.processingFormat)
                try seekAndStartLocked(to: frame)
                guard engine.isRunning else { throw URLError(.cannotLoadFromNetwork) }
                notifyPlayingChangedLocked(true)
                return
            }
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            if scheduledBufferCount == 0 && !reachedEOF {
                fillQueueLocked()
            }
            if !playerNode.isPlaying {
                playerNode.play()
            }
            hasStartedSinceSeek = true
            isPlayingState = true
            lastTickUptime = ProcessInfo.processInfo.systemUptime
            lastReportedAudioTime = currentTimeLocked()
            startTimerLocked()
            notifyPlayingChangedLocked(true)
        }
    }

    /// Restarts output at the current position, for when playback is meant to be running
    /// but the position isn't moving (a stalled engine after a route change).
    func restart() throws {
        try queue.sync {
            guard let file else { return }
            let frame = currentFrameLocked()
            rebuildGraphLocked(for: file.processingFormat)
            try seekAndStartLocked(to: frame)
            notifyPlayingChangedLocked(true)
        }
    }

    /// Engine state for the playback log.
    var diagnostics: String {
        queue.sync {
            let frame = currentFrameLocked()
            return "engine running=\(engine.isRunning) node playing=\(playerNode.isPlaying) state playing=\(isPlayingState) "
                + "t=\(String(format: "%.1f", Double(frame) / max(fileSampleRate, 1))) queued=\(scheduledBufferCount) "
                + "eof=\(reachedEOF) cuts=\(cuts.count) vol=\(engine.mainMixerNode.outputVolume)"
        }
    }

    func pause() {
        queue.sync {
            guard isPlayingState || playerNode.isPlaying else { return }
            flushPendingTimeLocked()
            stopTimerLocked()
            playerNode.pause()
            // Stop sending (silent) audio too. While the engine keeps running, iOS treats Orbit
            // as still playing, so AirPods and the car send "pause" when you press to resume.
            engine.pause()
            isPlayingState = false
            notifyPlayingChangedLocked(false)
        }
    }

    func seek(to time: TimeInterval) {
        queue.sync {
            guard file != nil else { return }
            let wasPlaying = isPlayingState
            flushPendingTimeLocked()
            let targetFrame = clampedFrameLocked(for: time)
            seekInternalLocked(to: targetFrame, resume: wasPlaying)
        }
    }

    func stop() {
        queue.sync {
            let wasPlaying = isPlayingState
            stopLocked(clearFile: true)
            if wasPlaying { notifyPlayingChangedLocked(false) }
        }
    }

    // MARK: - Graph & Effects (queue-isolated)

    private func configureGraphLocked(for format: AVAudioFormat) {
        if !nodesAttached {
            engine.attach(playerNode)
            engine.attach(timePitch)
            engine.attach(eq)
            engine.attach(dynamics)
            nodesAttached = true
        }

        if let connected = connectedFormat,
           connected.sampleRate == format.sampleRate,
           connected.channelCount == format.channelCount {
            return
        }

        playerNode.stop()
        if engine.isRunning { engine.stop() }
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(timePitch)
        engine.disconnectNodeOutput(eq)
        engine.disconnectNodeOutput(dynamics)

        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: eq, format: format)
        engine.connect(eq, to: dynamics, format: format)
        engine.connect(dynamics, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)

        connectedFormat = format
        engine.prepare()
    }

    /// Stops the engine and reconnects every node to the current output from scratch.
    private func rebuildGraphLocked(for format: AVAudioFormat) {
        playerNode.stop()
        if engine.isRunning { engine.stop() }
        engine.reset()
        connectedFormat = nil
        configureGraphLocked(for: format)
        applyVoiceBoostLocked()
        applyEffectiveRateLocked(force: true)
        engine.mainMixerNode.outputVolume = outputVolume
    }

    private func applyVoiceBoostLocked() {
        let nyquist = Float(fileSampleRate * 0.45)

        switch voiceBoost {
        case .off:
            eq.bypass = true
            dynamics.bypass = true

        case .light:
            eq.bypass = false
            configureEQBand(0, type: .highPass, frequency: min(80, nyquist), bandwidth: 0.7, gain: 0, bypass: false)
            configureEQBand(1, type: .parametric, frequency: min(3000, nyquist), bandwidth: 1.2, gain: 2.5, bypass: false)
            configureEQBand(2, type: .highShelf, frequency: min(10000, nyquist), bandwidth: 0.7, gain: -1.0, bypass: fileSampleRate < 24_000)

            dynamics.bypass = false
            setDynamics(threshold: -22, headRoom: 7, attack: 0.008, release: 0.14, overallGain: 5.0)

        case .strong:
            eq.bypass = false
            configureEQBand(0, type: .highPass, frequency: min(90, nyquist), bandwidth: 0.7, gain: 0, bypass: false)
            configureEQBand(1, type: .parametric, frequency: min(3000, nyquist), bandwidth: 1.1, gain: 4.0, bypass: false)
            configureEQBand(2, type: .highShelf, frequency: min(10000, nyquist), bandwidth: 0.7, gain: -1.5, bypass: fileSampleRate < 24_000)

            dynamics.bypass = false
            setDynamics(threshold: -28, headRoom: 5, attack: 0.005, release: 0.12, overallGain: 8.5)
        }
    }

    private func configureEQBand(_ index: Int, type: AVAudioUnitEQFilterType, frequency: Float,
                                 bandwidth: Float, gain: Float, bypass: Bool) {
        guard index < eq.bands.count else { return }
        let band = eq.bands[index]
        band.filterType = type
        band.frequency = max(20, frequency)
        band.bandwidth = bandwidth
        band.gain = gain
        band.bypass = bypass
    }

    private func setDynamics(threshold: Float, headRoom: Float, attack: Float, release: Float, overallGain: Float) {
        let unit = dynamics.audioUnit
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, threshold, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, headRoom, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, 1.0, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionThreshold, kAudioUnitScope_Global, 0, -120.0, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, attack, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, release, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, overallGain, 0)
    }

    private func applyEffectiveRateLocked(force: Bool = false) {
        let effective = min(3.0, max(0.5, baseSpeed))
        if force || abs(timePitch.rate - effective) > 0.005 {
            timePitch.rate = effective
        }
    }

    private func rebuildCutsLocked() {
        guard let keep = smartSpeed.keepSeconds, let silenceMap, fileSampleRate > 0 else {
            cuts = []
            return
        }
        cuts = silenceMap.cuts(keeping: keep).compactMap { cut in
            let start = AVAudioFramePosition(cut.start * fileSampleRate)
            let end = min(fileLength, AVAudioFramePosition(cut.end * fileSampleRate))
            return end > start ? Cut(start: start, end: end) : nil
        }
    }

    /// The cut containing `frame`, if any.
    private func cutLocked(containing frame: AVAudioFramePosition) -> Cut? {
        guard let index = firstCutIndexLocked(endingAfter: frame) else { return nil }
        let cut = cuts[index]
        return cut.start <= frame ? cut : nil
    }

    /// Index of the first cut that ends after `frame` (binary search; cuts are sorted).
    private func firstCutIndexLocked(endingAfter frame: AVAudioFramePosition) -> Int? {
        var low = 0, high = cuts.count
        while low < high {
            let mid = (low + high) / 2
            if cuts[mid].end <= frame { low = mid + 1 } else { high = mid }
        }
        return low < cuts.count ? low : nil
    }

    /// Frames skipped by cuts that start after `from` and at or before `to`.
    private func skippedFramesLocked(from: AVAudioFramePosition, to: AVAudioFramePosition) -> AVAudioFramePosition {
        guard to > from, var index = firstCutIndexLocked(endingAfter: from) else { return 0 }
        var total: AVAudioFramePosition = 0
        while index < cuts.count, cuts[index].start <= to {
            if cuts[index].start > from { total += cuts[index].end - cuts[index].start }
            index += 1
        }
        return total
    }

    // MARK: - Buffer Streaming & Seeking (queue-isolated)

    private func stopLocked(clearFile: Bool) {
        stopTimerLocked()
        generation &+= 1
        playerNode.stop()
        hasStartedSinceSeek = false
        scheduledBufferCount = 0
        reachedEOF = false
        segments.removeAll()
        scheduledSamples = 0
        fadeInNext = false
        isPlayingState = false
        lastTickUptime = nil
        pendingWall = 0
        pendingAudio = 0
        pendingSmartSaved = 0
        ticksSincePublish = 0
        if clearFile {
            file = nil
            fileURL = nil
            fileLength = 0
            loadedDuration = 0
            baseFrame = 0
            lastKnownFrame = 0
            lastReportedAudioTime = 0
            if engine.isRunning { engine.stop() }
        }
    }

    private func prepareSeekLocked(to targetFrame: AVAudioFramePosition) {
        guard let file else { return }
        generation &+= 1
        playerNode.stop()
        hasStartedSinceSeek = false
        scheduledBufferCount = 0
        reachedEOF = false
        segments.removeAll()
        scheduledSamples = 0
        fadeInNext = false

        baseFrame = targetFrame
        lastKnownFrame = targetFrame
        lastTickFrame = targetFrame
        file.framePosition = targetFrame
        lastReportedAudioTime = Double(targetFrame) / fileSampleRate
        pendingWall = 0
        pendingAudio = 0
        pendingSmartSaved = 0
        ticksSincePublish = 0

        fillQueueLocked()
    }

    private func seekAndStartLocked(to targetFrame: AVAudioFramePosition) throws {
        prepareSeekLocked(to: targetFrame)
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        playerNode.play()
        hasStartedSinceSeek = true
        isPlayingState = true
        lastTickUptime = ProcessInfo.processInfo.systemUptime
        startTimerLocked()
    }

    private func seekInternalLocked(to targetFrame: AVAudioFramePosition, resume: Bool) {
        guard file != nil else { return }
        if resume {
            do {
                try seekAndStartLocked(to: targetFrame)
            } catch {
                isPlayingState = false
                stopTimerLocked()
                notifyPlayingChangedLocked(false)
                notifyFailureLocked(error)
            }
        } else {
            prepareSeekLocked(to: targetFrame)
        }
    }

    private func fillQueueLocked() {
        guard let file else { return }
        let currentGen = generation
        let format = file.processingFormat

        while scheduledBufferCount < Self.targetQueueDepth && !reachedEOF {
            // Smart Speed: jump over the middle of a pause, fading the next sound in.
            if let cut = cutLocked(containing: file.framePosition) {
                file.framePosition = min(cut.end, fileLength)
                fadeInNext = true
            }
            let startFrame = file.framePosition
            let remaining = fileLength - startFrame
            guard remaining > 0 else {
                reachedEOF = true
                if scheduledBufferCount == 0 {
                    handleReachedEndLocked(generation: currentGen)
                }
                return
            }

            var framesToRead = AVAudioFramePosition(min(AVAudioFramePosition(chunkFrames), remaining))
            var fadeOut = false
            if let index = firstCutIndexLocked(endingAfter: startFrame), cuts[index].start > startFrame,
               cuts[index].start < startFrame + framesToRead {
                framesToRead = cuts[index].start - startFrame   // stop at the cut and fade out
                fadeOut = true
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(framesToRead)) else {
                reachedEOF = true
                return
            }

            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(framesToRead))
            } catch {
                reachedEOF = true
                if scheduledBufferCount == 0 {
                    notifyFailureLocked(error)
                }
                return
            }

            guard buffer.frameLength > 0 else {
                reachedEOF = true
                if scheduledBufferCount == 0 {
                    handleReachedEndLocked(generation: currentGen)
                }
                return
            }

            if fadeInNext || fadeOut {
                applyFades(to: buffer, fadeIn: fadeInNext, fadeOut: fadeOut)
                fadeInNext = false
            }

            let length = AVAudioFramePosition(buffer.frameLength)
            let endFrame = startFrame + length
            let isLastChunk = endFrame >= fileLength
            if isLastChunk { reachedEOF = true }

            segments.append(Segment(sampleStart: scheduledSamples, fileStart: startFrame, length: length))
            scheduledSamples += length
            scheduledBufferCount += 1

            // Use .dataConsumed for normal chunks so the lookahead queue stays full without gaps,
            // and .dataPlayedBack on the final chunk so EOF fires at the audible end of the episode.
            let callbackType: AVAudioPlayerNodeCompletionCallbackType = isLastChunk ? .dataPlayedBack : .dataConsumed
            playerNode.scheduleBuffer(buffer, completionCallbackType: callbackType) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.generation == currentGen else { return }
                    self.scheduledBufferCount = max(0, self.scheduledBufferCount - 1)
                    if self.reachedEOF && self.scheduledBufferCount == 0 {
                        self.handleReachedEndLocked(generation: currentGen)
                    } else if !self.reachedEOF {
                        self.fillQueueLocked()
                    }
                }
            }
        }
    }

    /// Short linear fades either side of a cut, so skipping a pause never clicks.
    private func applyFades(to buffer: AVAudioPCMBuffer, fadeIn: Bool, fadeOut: Bool) {
        guard let data = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength)
        let fade = min(count / 2, max(1, Int(fileSampleRate * Self.fadeSeconds)))
        for channel in 0..<Int(buffer.format.channelCount) {
            let samples = data[channel]
            for i in 0..<fade {
                let gain = Float(i) / Float(fade)
                if fadeIn { samples[i] *= gain }
                if fadeOut { samples[count - 1 - i] *= gain }
            }
        }
    }

    private func handleReachedEndLocked(generation expected: UInt64) {
        guard generation == expected else { return }
        flushPendingTimeLocked()
        stopTimerLocked()
        isPlayingState = false
        notifyPlayingChangedLocked(false)
        let callback = onDidPlayToEnd
        Task { @MainActor in callback?() }
    }

    // MARK: - Smart Speed Lookahead & Time Tracking (queue-isolated)

    private func startTimerLocked() {
        stopTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            self?.tickLocked()
        }
        tickTimer = timer
        timer.resume()
    }

    private func stopTimerLocked() {
        tickTimer?.cancel()
        tickTimer = nil
        lastTickUptime = nil
    }

    private func tickLocked() {
        guard isPlayingState, file != nil else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let frame = currentFrameLocked()
        let audioTime = Double(frame) / fileSampleRate

        if let last = lastTickUptime {
            let wallDelta = min(0.25, max(0, now - last))
            // Pauses Smart Speed skipped since the last tick count as content heard and time saved.
            let skipped = Double(skippedFramesLocked(from: lastTickFrame, to: frame)) / fileSampleRate
            let audioDelta = max(0, audioTime - lastReportedAudioTime - skipped)
            let boundedAudio = min(audioDelta, wallDelta * 3.5)
            pendingWall += wallDelta
            pendingAudio += boundedAudio + skipped
            if skipped > 0 && baseSpeed > 0 {
                pendingSmartSaved += skipped / Double(baseSpeed)
            }
        }
        lastTickUptime = now
        lastReportedAudioTime = audioTime
        lastTickFrame = frame

        trimSegmentsLocked()

        ticksSincePublish += 1
        if ticksSincePublish >= 6 { // ~240 ms UI/player cadence
            flushPendingTimeLocked()
        }
    }

    /// Forgets segments the player has finished with (keeps the one playing and those queued).
    private func trimSegmentsLocked() {
        guard segments.count > 1, let renderTime = playerNode.lastRenderTime, renderTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: renderTime) else { return }
        let sample = playerTime.sampleTime
        if let firstLive = segments.firstIndex(where: { $0.sampleStart + $0.length > sample }), firstLive > 0 {
            segments.removeFirst(firstLive)
        }
    }

    private func flushPendingTimeLocked() {
        let time = currentTimeLocked()
        let wall = pendingWall
        let audio = pendingAudio
        let saved = pendingSmartSaved
        pendingWall = 0
        pendingAudio = 0
        pendingSmartSaved = 0
        ticksSincePublish = 0

        let callback = onTimeUpdate
        Task { @MainActor in
            callback?(time, wall, audio, saved)
        }
    }

    private func currentFrameLocked() -> AVAudioFramePosition {
        guard file != nil else { return 0 }
        // Only trust the player's clock while the engine is actually running: once iOS has
        // stopped it (headphones dropped out) the clock reads garbage, which once made a
        // resume jump 22 minutes ahead. Otherwise use the last position known to be good.
        if hasStartedSinceSeek, engine.isRunning,
           let renderTime = playerNode.lastRenderTime,
           renderTime.isSampleTimeValid,
           let playerTime = playerNode.playerTime(forNodeTime: renderTime) {
            let sample = max(0, playerTime.sampleTime)
            // Map the node's sample count back to the file through what was scheduled,
            // since Smart Speed skips pauses between segments. Nothing past the end of what
            // was scheduled can have played.
            guard let segment = segments.last(where: { $0.sampleStart <= sample }) else {
                return max(0, min(lastKnownFrame, fileLength))
            }
            let frame = max(0, min(segment.fileStart + min(sample - segment.sampleStart, segment.length), fileLength))
            lastKnownFrame = frame
            return frame
        }
        return max(0, min(lastKnownFrame, fileLength))
    }

    private func currentTimeLocked() -> TimeInterval {
        guard fileSampleRate > 0 else { return 0 }
        return Double(currentFrameLocked()) / fileSampleRate
    }

    private func clampedFrameLocked(for seconds: TimeInterval) -> AVAudioFramePosition {
        guard seconds.isFinite, fileLength > 0, fileSampleRate > 0 else { return 0 }
        let raw = AVAudioFramePosition((seconds * fileSampleRate).rounded())
        return max(0, min(raw, max(0, fileLength - 1)))
    }

    // MARK: - Hardware Route / Config Recovery

    private func handleConfigurationChange() {
        Task { @MainActor in PlaybackLog.shared.add("engine configuration changed (output now \(PlaybackLog.route))") }
        queue.async { [weak self] in
            guard let self, let file = self.file else { return }
            let resumeFrame = self.currentFrameLocked()
            let shouldResume = self.isPlayingState
            self.connectedFormat = nil
            self.configureGraphLocked(for: file.processingFormat)
            self.applyVoiceBoostLocked()
            self.engine.mainMixerNode.outputVolume = self.outputVolume
            self.seekInternalLocked(to: resumeFrame, resume: shouldResume)
        }
    }

    private func notifyPlayingChangedLocked(_ playing: Bool) {
        let callback = onPlayingChanged
        Task { @MainActor in callback?(playing) }
    }

    private func notifyFailureLocked(_ error: Error) {
        let callback = onFailure
        Task { @MainActor in callback?(error) }
    }
}
