import Foundation

/// Speech-focused EQ + dynamics leveling for downloaded episodes.
enum VoiceBoost: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "off"
    case light = "light"
    case strong = "strong"

    static let storageKey = "voiceBoost"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .light: "Light"
        case .strong: "Strong"
        }
    }
}

/// Dynamic silence shortening that speeds through pauses without rushing speech.
enum SmartSpeed: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "off"
    case light = "light"
    case medium = "medium"
    case strong = "strong"

    static let storageKey = "smartSpeed"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .light: "Light"
        case .medium: "Medium"
        case .strong: "Strong"
        }
    }

    struct Parameters: Sendable {
        /// Maximum multiplier applied on top of the chosen playback speed during pauses.
        let maxBoost: Float
        /// Consecutive ~40 ms quiet chunks required before accelerating (avoids clipping consonants).
        let enterSilenceChunks: Int
        /// dB above the adaptive noise floor treated as quiet.
        let marginDB: Float
        /// Minimum absolute silence threshold in dBFS.
        let minThresholdDB: Float
    }

    var parameters: Parameters {
        switch self {
        case .off:
            Parameters(maxBoost: 1.0, enterSilenceChunks: 0, marginDB: 0, minThresholdDB: -100)
        case .light:
            Parameters(maxBoost: 1.35, enterSilenceChunks: 4, marginDB: 9.0, minThresholdDB: -46.0)
        case .medium:
            Parameters(maxBoost: 1.65, enterSilenceChunks: 3, marginDB: 11.0, minThresholdDB: -42.0)
        case .strong:
            Parameters(maxBoost: 2.0, enterSilenceChunks: 2, marginDB: 13.0, minThresholdDB: -38.0)
        }
    }
}
