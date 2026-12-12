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

/// Shortens pauses in downloaded episodes without touching speech.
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

    /// How much of each pause is left after Smart Speed shortens it. Pauses are found by
    /// analysing the whole download in advance (SilenceMap), then skipped during playback.
    var keepSeconds: Double? {
        switch self {
        case .off: nil
        case .light: 0.5
        case .medium: 0.3
        case .strong: 0.15
        }
    }
}
