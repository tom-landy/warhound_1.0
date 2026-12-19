import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayer.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.theme) private var theme

    var body: some View {
        if let episode = player.episode {
            card(for: episode)
        }
    }

    // Built in small steps: one long modifier chain made the compiler time out.
    private func card(for episode: Episode) -> some View {
        let tapped = row(for: episode)
            .buttonStyle(.plain)
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.vertical, 6)
            // Solid, not see-through: list text scrolling under a translucent card made it
            // hard to read. A raised colour, hairline edge and shadow lift it off the list.
            .background { cardBackground }
            .overlay(alignment: .bottom) { progressLine }
            .contentShape(Rectangle())
            .onTapGesture { player.showsFullPlayer = true }
        return accessible(closable(tapped), episode: episode)
    }

    /// Swipe down to close the player; also in the long-press menu.
    private func closable<Content: View>(_ content: Content) -> some View {
        let swipe = DragGesture(minimumDistance: 20).onEnded { drag in
            let t = drag.translation
            if t.height > 40, abs(t.height) > abs(t.width) { player.closePlayer() }
        }
        return content
            .gesture(swipe)
            .contextMenu {
                Button(role: .destructive) { player.closePlayer() } label: {
                    Label("Close Player", systemImage: "xmark")
                }
            }
    }

    private func row(for episode: Episode) -> some View {
        HStack(spacing: 12) {
            ArtworkView(url: episode.displayArtwork, seed: episode.podcast?.title ?? "", cornerRadius: 8)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(episode.podcast?.title ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 40, height: 40)
                    .contentTransition(.symbolEffect(.replace))
            }
            Button {
                player.skip(by: AudioPlayer.skipForward)
            } label: {
                SkipIcon(seconds: AudioPlayer.skipForwardSeconds, forward: true)
                    .font(.title3)
                    .frame(width: 40, height: 40)
            }
        }
    }

    private var progressLine: some View {
        GeometryReader { geo in
            Capsule()
                .fill(.tint)
                .frame(width: geo.size.width * progress, height: 3)
        }
        .frame(height: 3)
        .padding(.horizontal, 14)
        .padding(.bottom, 1)
    }

    private func accessible<Content: View>(_ content: Content, episode: Episode) -> some View {
        let state = player.isPlaying ? "Playing" : "Paused"
        let label = "\(state): \(episode.title), \(episode.podcast?.title ?? "")"
        let toggleName = player.isPlaying ? "Pause" : "Play"
        return content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens the player")
            .accessibilityAction { player.showsFullPlayer = true }
            .accessibilityAction(named: toggleName) { player.togglePlayPause() }
            .accessibilityAction(named: "Forward \(AudioPlayer.skipForwardSeconds) Seconds") { player.skip(by: AudioPlayer.skipForward) }
            .accessibilityAction(named: "Back \(AudioPlayer.skipBackSeconds) Seconds") { player.skip(by: -AudioPlayer.skipBack) }
            .accessibilityAction(named: "Close Player") { player.closePlayer() }
    }

    /// Solid card washed with the theme colour and outlined in it, so it never reads as
    /// another row of the list behind it.
    private var cardBackground: some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let base: Color = dark ? Color(uiColor: .secondarySystemBackground) : Color(uiColor: .systemBackground)
        let wash: Color = theme.color.opacity(dark ? 0.28 : 0.16)
        let edge: Color = theme.color.opacity(dark ? 0.75 : 0.55)
        let shadow: Color = Color.black.opacity(dark ? 0.6 : 0.22)
        return shape
            .fill(base)
            .overlay(shape.fill(wash))
            .overlay(shape.strokeBorder(edge, lineWidth: 1.5))
            .shadow(color: shadow, radius: 16, y: 6)
    }

    private var progress: Double {
        guard player.duration > 0 else { return 0 }
        return min(1, player.currentTime / player.duration)
    }
}
