import SwiftUI

// Player controls shared by the iPhone player and the iPad layout.

struct ScrubberView: View {
    @Environment(AudioPlayer.self) private var player
    @State private var scrubTime: TimeInterval = 0

    private var displayedTime: TimeInterval {
        player.isScrubbing ? scrubTime : player.currentTime
    }

    var body: some View {
        VStack(spacing: 6) {
            Slider(
                value: Binding(get: { displayedTime }, set: { scrubTime = $0 }),
                in: 0...max(player.duration, 1),
                onEditingChanged: { editing in
                if editing {
                    scrubTime = player.currentTime
                    player.isScrubbing = true
                } else {
                    player.seek(to: scrubTime)
                    player.isScrubbing = false
                }
            })
            .accessibilityLabel("Position")
            .accessibilityValue(positionDescription)
            HStack(alignment: .firstTextBaseline) {
                Text(displayedTime.clock)
                Spacer()
                // Listening time left after speed and Smart Speed, in brackets before the plain time.
                if let left = player.listeningTimeLeft, !player.isScrubbing {
                    Text("(-" + left.clock + ")")
                        .foregroundStyle(.tint)
                }
                Text("-" + max(0, player.duration - displayedTime).clock)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
    }

}

extension ScrubberView {
    fileprivate var positionDescription: String {
        var text = "\(displayedTime.spoken.isEmpty ? "0 min" : displayedTime.spoken) of \(player.duration.spoken)"
        if let left = player.listeningTimeLeft { text += ", about \(left.spoken) of listening left" }
        return text
    }
}

/// Smart Speed on its own button: off, or how short pauses get.
struct SmartSpeedButton: View {
    @Environment(AudioPlayer.self) private var player

    var body: some View {
        @Bindable var player = player
        let on = player.smartSpeed != .off
        Menu {
            Picker("Smart Speed", selection: $player.smartSpeed) {
                ForEach(SmartSpeed.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            Section {
                Text(footnote)
            }
        } label: {
            Image(systemName: on ? "hare.fill" : "hare")
                .font(.title3)
                .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .symbolEffect(.pulse, isActive: on && player.isAnalysingSilence)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Smart Speed")
        .accessibilityValue(player.smartSpeed.label)
    }

    private var footnote: String {
        if !player.isUsingAudioEngine { return "Shortens pauses in downloaded episodes. Download this episode to use it." }
        if player.isAnalysingSilence { return "Finding the pauses in this episode…" }
        if let map = player.silenceMap, let keep = player.smartSpeed.keepSeconds {
            let saved = map.removed(after: 0, keeping: keep)
            return "Saves \(saved.spoken.isEmpty ? "under a minute" : saved.spoken) over this episode."
        }
        return "Shortens pauses without speeding up speech."
    }
}

struct SpeedMenuButton: View {
    @Environment(AudioPlayer.self) private var player

    private var hasAudioEffects: Bool {
        player.voiceBoost != .off
    }

    var body: some View {
        @Bindable var player = player
        let podcast = player.episode?.podcast
        let hasShowOverride = podcast?.playbackSpeed != nil || podcast?.voiceBoost != nil || podcast?.smartSpeed != nil
        return Menu {
            Section("Speed") {
                ForEach(AudioPlayer.speeds, id: \.self) { s in
                    Button {
                        player.speed = s
                    } label: {
                        if player.speed == s {
                            Label(NowPlayingView.speedLabel(s), systemImage: "checkmark")
                        } else {
                            Text(NowPlayingView.speedLabel(s))
                        }
                    }
                }
            }
            Section(player.isUsingAudioEngine ? "Audio Engine" : "Audio Engine (Downloaded Only)") {
                Menu {
                    Picker("Voice Boost", selection: $player.voiceBoost) {
                        ForEach(VoiceBoost.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                } label: {
                    Label("Voice Boost", systemImage: "waveform")
                    Text(player.voiceBoost.label)
                }
            }
            if let podcast {
                Section {
                    if hasShowOverride {
                        Button("Use Default Audio Settings for This Show") {
                            podcast.playbackSpeed = nil
                            podcast.voiceBoost = nil
                            podcast.smartSpeed = nil
                            try? podcast.modelContext?.save()
                            player.speed = player.defaultSpeed
                            player.voiceBoost = player.defaultVoiceBoost
                            player.smartSpeed = player.defaultSmartSpeed
                        }
                    } else {
                        Button("Keep Audio Settings for This Show") {
                            podcast.playbackSpeed = player.speed
                            podcast.voiceBoost = player.voiceBoost
                            podcast.smartSpeed = player.smartSpeed
                            try? podcast.modelContext?.save()
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(NowPlayingView.speedLabel(player.speed))
                if hasAudioEffects {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(player.isUsingAudioEngine ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                if hasShowOverride {
                    Circle().fill(.tint).frame(width: 5, height: 5)
                }
            }
            .font(.subheadline.weight(.bold).monospacedDigit())
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.1), in: Capsule())
        }
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = ["Speed \(NowPlayingView.speedLabel(player.speed))"]
        if player.voiceBoost != .off { parts.append("Voice Boost \(player.voiceBoost.label)") }
        if player.smartSpeed != .off { parts.append("Smart Speed \(player.smartSpeed.label)") }
        return parts.joined(separator: ", ")
    }

}

struct SleepMenuButton: View {
    @Environment(AudioPlayer.self) private var player

    var body: some View {
        Menu {
            Button("Off") { player.setSleepTimer(.off) }
            Button("15 Minutes") { player.setSleepTimer(minutes: 15) }
            Button("30 Minutes") { player.setSleepTimer(minutes: 30) }
            Button("60 Minutes") { player.setSleepTimer(minutes: 60) }
            Button("End of Episode") { player.setSleepTimer(.endOfEpisode) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: player.sleepTimer == .off ? "moon.zzz" : "moon.zzz.fill")
                    .font(.title3)
                switch player.sleepTimer {
                case .off:
                    EmptyView()
                case .endOfEpisode:
                    Text("End").font(.caption.weight(.semibold))
                case .at(let date):
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(max(0, date.timeIntervalSinceNow).clock)
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                }
            }
            .foregroundStyle(player.sleepTimer == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Sleep Timer")
        .accessibilityValue(sleepDescription)
    }

    private var sleepDescription: String {
        switch player.sleepTimer {
        case .off: "Off"
        case .endOfEpisode: "End of episode"
        case .at(let date): "\(max(0, date.timeIntervalSinceNow).spoken) left"
        }
    }

}

struct PlaybackErrorBanner: View {
    @Environment(AudioPlayer.self) private var player

    var body: some View {
        if let message = player.playbackError {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Retry") {
                    player.retryPlayback()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .foregroundStyle(AccentTheme.onColor)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
