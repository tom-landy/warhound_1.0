import AVFoundation
import Foundation
import OSLog
import SwiftUI

/// A short record of what playback did (play, pause, remote commands, interruptions, output
/// changes, engine state), shown in Settings → About → Playback Log so a problem on a real
/// phone can be traced. Kept in memory only: the last 200 lines, gone when the app quits.
@MainActor
@Observable
final class PlaybackLog {
    static let shared = PlaybackLog()
    private(set) var lines: [String] = []
    private let logger = Logger(subsystem: "com.warhound.orbit", category: "Playback")
    private let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func add(_ text: String) {
        let line = clock.string(from: .now) + "  " + text
        lines.append(line)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        logger.info("\(text, privacy: .public)")
    }

    /// Where audio is going right now, e.g. "BluetoothA2DPOutput:AirPods Pro".
    static var route: String {
        AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
    }
}

struct PlaybackLogView: View {
    @State private var log = PlaybackLog.shared

    var body: some View {
        List {
            if log.lines.isEmpty {
                Text("Nothing yet. Play, pause and resume an episode, then come back.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(log.lines.enumerated().reversed()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .listStyle(.plain)
        .navigationTitle("Playback Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: log.lines.joined(separator: "\n")) { Image(systemName: "square.and.arrow.up") }
                    .disabled(log.lines.isEmpty)
            }
        }
    }
}
