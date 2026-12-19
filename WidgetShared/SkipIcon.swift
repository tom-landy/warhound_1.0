import SwiftUI

// Compiled into the iPhone app and the widget extension.

/// Skip intervals people can choose, in seconds, and where the choices are saved.
enum SkipInterval {
    static let options = [7, 15, 20, 30, 45]
    static let backKey = "skipBackSeconds"
    static let forwardKey = "skipForwardSeconds"
    static let defaultBack = 15
    static let defaultForward = 30
}

/// The circular skip arrow with its number. Uses Apple's own symbol where one exists
/// (15, 30, 45 …) and draws the number on the plain arrow otherwise (7, 20).
/// Size it with `.font` like any symbol.
struct SkipIcon: View {
    let seconds: Int
    let forward: Bool

    private static let builtIn: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]

    var body: some View {
        let base = forward ? "goforward" : "gobackward"
        if Self.builtIn.contains(seconds) {
            Image(systemName: "\(base).\(seconds)")
        } else {
            Image(systemName: base)
                .overlay {
                    GeometryReader { geo in
                        Text("\(seconds)")
                            .font(.system(size: geo.size.height * 0.36, weight: .semibold, design: .rounded))
                            .minimumScaleFactor(0.5)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .offset(y: geo.size.height * 0.04)
                    }
                }
        }
    }
}
