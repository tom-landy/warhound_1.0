import Accelerate
import AVFoundation
import CryptoKit
import Foundation

/// Every pause in a downloaded episode, found once by reading the whole file.
/// Smart Speed uses it to cut each pause down to a short gap, and the player uses it to show
/// how much listening time is really left.
struct SilenceMap: Codable, Sendable {
    /// Bump when the analysis changes, so old maps are rebuilt.
    static let currentVersion = 1

    var version: Int
    var duration: Double
    /// Pauses as flattened [start, end, start, end, …] in seconds, sorted, already trimmed
    /// slightly at each edge so word endings and breaths into speech are never cut.
    var pauses: [Double]

    var pauseCount: Int { pauses.count / 2 }

    /// The stretches to drop for a Smart Speed setting: each pause longer than `keep` loses
    /// its middle, leaving `keep` seconds of quiet split across both ends.
    func cuts(keeping keep: Double) -> [(start: Double, end: Double)] {
        var result: [(Double, Double)] = []
        result.reserveCapacity(pauseCount)
        var i = 0
        while i + 1 < pauses.count {
            let start = pauses[i], end = pauses[i + 1]
            if end - start > keep + 0.05 {
                result.append((start + keep / 2, end - keep / 2))
            }
            i += 2
        }
        return result
    }

    /// Seconds Smart Speed will skip from `time` to the end.
    func removed(after time: Double, keeping keep: Double) -> Double {
        cuts(keeping: keep).reduce(0) { total, cut in
            guard cut.end > time else { return total }
            return total + (cut.end - max(cut.start, time))
        }
    }
}

/// Saved maps live in Application Support so they survive cache clean-ups.
enum SilenceMapStore {
    private static var folder: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let url = base.appendingPathComponent("SilenceMaps", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(for key: String) -> URL? {
        let name = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder?.appendingPathComponent(name).appendingPathExtension("json")
    }

    static func load(_ key: String) -> SilenceMap? {
        guard let url = file(for: key), let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode(SilenceMap.self, from: data),
              map.version == SilenceMap.currentVersion else { return nil }
        return map
    }

    static func save(_ map: SilenceMap, for key: String) {
        guard let url = file(for: key), let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func remove(_ key: String) {
        guard let url = file(for: key) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Builds silence maps off the main thread, one file at a time, and never twice for the same episode.
actor SilenceAnalysis {
    static let shared = SilenceAnalysis()

    private var running: [String: Task<SilenceMap?, Never>] = [:]

    /// The map for a downloaded episode: from disk if it's been analysed, otherwise analysed now.
    func map(for key: String, file url: URL) async -> SilenceMap? {
        if let saved = SilenceMapStore.load(key) { return saved }
        if let task = running[key] { return await task.value }
        let task = Task.detached(priority: .utility) { () -> SilenceMap? in
            guard let map = try? SilenceAnalysis.analyse(url) else { return nil }
            SilenceMapStore.save(map, for: key)
            return map
        }
        running[key] = task
        let map = await task.value
        running[key] = nil
        return map
    }

    /// Analyses downloads that don't have a map yet, one after another.
    func prepare(_ episodes: [(key: String, url: URL)]) async {
        for episode in episodes where SilenceMapStore.load(episode.key) == nil {
            _ = await map(for: episode.key, file: episode.url)
        }
    }

    /// Reads the whole file in 20 ms windows, works out the level that counts as quiet for this
    /// recording, and records every quiet stretch of at least 0.35 s.
    nonisolated static func analyse(_ url: URL) throws -> SilenceMap {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        let channels = Int(format.channelCount)
        guard rate > 0, channels > 0, file.length > 0 else { throw URLError(.cannotDecodeContentData) }

        let window = max(1, Int(rate * 0.02))
        let windowSeconds = Double(window) / rate
        let blockFrames = AVAudioFrameCount(window * 500)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else {
            throw URLError(.cannotDecodeContentData)
        }

        var levels: [Float] = []
        levels.reserveCapacity(Int(file.length) / window + 1)
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: blockFrames)
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { break }
            var offset = 0
            while offset < count {
                let length = min(window, count - offset)
                var total: Float = 0
                for channel in 0..<channels {
                    var meanSquare: Float = 0
                    vDSP_measqv(data[channel] + offset, 1, &meanSquare, vDSP_Length(length))
                    total += meanSquare
                }
                levels.append(10 * log10f(max(total / Float(channels), 1e-10)))
                offset += window
            }
        }
        let duration = Double(file.length) / rate
        guard !levels.isEmpty else { return SilenceMap(version: SilenceMap.currentVersion, duration: duration, pauses: []) }

        // Quiet means well below this recording's speech level, judged from its own quietest
        // and typical levels, so noisy recordings and very clean ones both work.
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 10]
        let typical = sorted[sorted.count / 2]
        let threshold = min(-30, max(-58, floor + max(8, (typical - floor) * 0.35)))

        let minimumPause = 0.35
        let edge = 0.06              // left untouched at each end of a pause
        let blipWindows = 2          // a click or breath under 40 ms doesn't end a pause
        var pauses: [Double] = []
        var start: Int?
        var loudRun = 0
        func close(at end: Int) {
            guard let s = start else { return }
            let from = Double(s) * windowSeconds + edge
            let to = Double(end) * windowSeconds - edge
            if to - from >= minimumPause - 2 * edge { pauses.append(from); pauses.append(to) }
            start = nil
        }
        for (index, level) in levels.enumerated() {
            if level < threshold {
                if start == nil { start = index }
                loudRun = 0
            } else if start != nil {
                loudRun += 1
                if loudRun > blipWindows { close(at: index - loudRun + 1); loudRun = 0 }
            }
        }
        close(at: levels.count - loudRun)
        return SilenceMap(version: SilenceMap.currentVersion, duration: duration, pauses: pauses)
    }
}
