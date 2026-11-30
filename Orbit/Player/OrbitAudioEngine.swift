import Accelerate
import AudioToolbox
import AVFoundation
import Foundation

/// Local-file audio engine powered by AVAudioEngine, providing pitch-preserved playback speed,
/// Voice Boost (speech EQ + dynamics leveling/limiting), and Smart Speed (adaptive silence
/// shortening with lookahead).
final class OrbitAudioEngine: @unchecked Sendable {
    /// Delivered on the main actor while playing: (currentTime, wallElapsed, audioDelta, smartSpeedSaved).
    var onTimeUpdate: (@MainActor @Sendable (TimeInterval, Double, Double, Double) -> Void)?
    var onDidPlayToEnd: (@MainActor @Sendable () -> Void)?
    var onPlayingChanged: (@MainActor @Sendable (Bool) -> Void)?
    var onFailure: (@MainActor @Sendable (Error) -> Void)?

    private struct ScheduledChunk {
        let startFrame: AVAudioFramePosition
        let endFrame: AVAudioFramePosition
        let isSilent: Bool
    }

    /// Adaptive noise-floor detector that classifies ~40 ms PCM chunks as silence vs speech.
    private struct SilenceAnalyzer {
        private var noiseFloorDB: Float = -48.0
        private var consecutiveSilent = 0

        mutating func resetAll() {
            noiseFloorDB = -48.0
            consecutiveSilent = 0
        }

        mutating func resetForSeek() {
            consecutiveSilent = 0
        }

        mutating func classify(_ buffer: AVAudioPCMBuffer, mode: SmartSpeed) -> Bool {
            guard mode != .off else {
                consecutiveSilent = 0
                return false
            }
            let db = Self.rmsDecibels(of: buffer)
            if db < noiseFloorDB {
                noiseFloorDB += (db - noiseFloorDB) * 0.20
            } else if db < noiseFloorDB + 12.0 {
                noiseFloorDB += (db - noiseFloorDB) * 0.008
            }
            noiseFloorDB = min(-28.0, max(-62.0, noiseFloorDB))

            let params = mode.parameters
            let threshold = max(params.minThresholdDB, noiseFloorDB + params.marginDB)
            if db < threshold {
                consecutiveSilent += 1
                return consecutiveSilent >= params.enterSilenceChunks
            } else {
                consecutiveSilent = 0
                return false
            }
        }

        private static func rmsDecibels(of buffer: AVAudioPCMBuffer) -> Float {
            let frames = Int(buffer.frameLength)
            guard frames > 0, let channels = buffer.floatChannelData else { return -96.0 }
            let channelCount = Int(buffer.format.channelCount)
            guard channelCount > 0 else { return -96.0 }
            var totalMeanSquare: Float = 0
            for ch in 0..<channelCount {
                var ms: Float = 0
                vDSP_measqv(channels[ch], 1, &ms, vDSP_Length(frames))
                totalMeanSquare += ms
            }
            let avgMS = totalMeanSquare / Float(channelCount)
            guard avgMS > 1e-10 else { return -96.0 }
            return 10.0 * log10f(avgMS)
        }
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
    private var smartMultiplier: Float = 1.0
    private var outputVolume: Float = 1.0

    private var analyzer = SilenceAnalyzer()
    private var scheduledChunks: [ScheduledChunk] = []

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

    var currentSmartSpeedMultiplier: Float {
        queue.sync { smartMultiplier }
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
            if mode == .off {
                smartMultiplier = 1.0
                applyEffectiveRateLocked()
            }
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

            analyzer.resetAll()
            smartMultiplier = 1.0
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
            // If iOS stopped the audio engine while paused (e.g. backgrounding or interruption),
            // re-anchor the buffer queue at the exact last known frame before resuming.
            if !engine.isRunning && hasStartedSinceSeek {
                try seekAndStartLocked(to: lastKnownFrame)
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

    func pause() {
        queue.sync {
            guard isPlayingState || playerNode.isPlaying else { return }
            flushPendingTimeLocked()
            stopTimerLocked()
            playerNode.pause()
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

    private func applyEffectiveRateLocked() {
        let effective = min(3.0, max(0.5, baseSpeed * smartMultiplier))
        if abs(timePitch.rate - effective) > 0.005 {
            timePitch.rate = effective
        }
    }

    // MARK: - Buffer Streaming & Seeking (queue-isolated)

    private func stopLocked(clearFile: Bool) {
        stopTimerLocked()
        generation &+= 1
        playerNode.stop()
        hasStartedSinceSeek = false
        scheduledBufferCount = 0
        reachedEOF = false
        scheduledChunks.removeAll()
        isPlayingState = false
        smartMultiplier = 1.0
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
        scheduledChunks.removeAll()
        analyzer.resetForSeek()
        smartMultiplier = 1.0
        applyEffectiveRateLocked()

        baseFrame = targetFrame
        lastKnownFrame = targetFrame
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
            let startFrame = file.framePosition
            let remaining = fileLength - startFrame
            guard remaining > 0 else {
                reachedEOF = true
                if scheduledBufferCount == 0 {
                    handleReachedEndLocked(generation: currentGen)
                }
                return
            }

            let framesToRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), remaining))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToRead) else {
                reachedEOF = true
                return
            }

            do {
                try file.read(into: buffer, frameCount: framesToRead)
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

            let endFrame = startFrame + AVAudioFramePosition(buffer.frameLength)
            let isLastChunk = endFrame >= fileLength
            if isLastChunk { reachedEOF = true }

            let isSilent = analyzer.classify(buffer, mode: smartSpeed)
            scheduledChunks.append(ScheduledChunk(startFrame: startFrame, endFrame: endFrame, isSilent: isSilent))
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

    private func handleReachedEndLocked(generation expected: UInt64) {
        guard generation == expected else { return }
        flushPendingTimeLocked()
        stopTimerLocked()
        isPlayingState = false
        smartMultiplier = 1.0
        applyEffectiveRateLocked()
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
            let audioDelta = max(0, audioTime - lastReportedAudioTime)
            let boundedAudio = min(audioDelta, wallDelta * 3.5)
            pendingWall += wallDelta
            pendingAudio += boundedAudio
            if smartSpeed != .off && smartMultiplier > 1.01 && baseSpeed > 0 {
                let smartSaved = max(0, boundedAudio / Double(baseSpeed) - wallDelta)
                pendingSmartSaved += smartSaved
            }
        }
        lastTickUptime = now
        lastReportedAudioTime = audioTime

        updateSmartSpeedRateLocked(at: frame)

        ticksSincePublish += 1
        if ticksSincePublish >= 6 { // ~240 ms UI/player cadence
            flushPendingTimeLocked()
        }
    }

    private func updateSmartSpeedRateLocked(at currentFrame: AVAudioFramePosition) {
        // Drop chunks well behind the playhead.
        let keepFrom = currentFrame - AVAudioFramePosition(chunkFrames * 2)
        if let firstKept = scheduledChunks.firstIndex(where: { $0.endFrame >= keepFrom }), firstKept > 0 {
            scheduledChunks.removeFirst(firstKept)
        }

        guard smartSpeed != .off else {
            if smartMultiplier != 1.0 {
                smartMultiplier = 1.0
                applyEffectiveRateLocked()
            }
            return
        }

        let lookaheadFrame = currentFrame + AVAudioFramePosition(chunkFrames)
        let currentSilent = isFrameSilentLocked(currentFrame)
        let upcomingSilent = isFrameSilentLocked(lookaheadFrame)

        let target: Float = (currentSilent && upcomingSilent) ? smartSpeed.parameters.maxBoost : 1.0
        if target > smartMultiplier {
            // Smooth ramp into silence over ~160 ms.
            smartMultiplier += (target - smartMultiplier) * 0.25
        } else if target < smartMultiplier {
            // Return immediately to 1.0× just before the next syllable starts.
            smartMultiplier = target
        }
        applyEffectiveRateLocked()
    }

    private func isFrameSilentLocked(_ frame: AVAudioFramePosition) -> Bool {
        for chunk in scheduledChunks where frame >= chunk.startFrame && frame < chunk.endFrame {
            return chunk.isSilent
        }
        return false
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
        if hasStartedSinceSeek,
           let renderTime = playerNode.lastRenderTime,
           renderTime.isSampleTimeValid,
           let playerTime = playerNode.playerTime(forNodeTime: renderTime) {
            let frame = max(0, min(baseFrame + max(0, playerTime.sampleTime), fileLength))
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
