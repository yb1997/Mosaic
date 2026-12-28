import AppKit
import SwiftUI

/// Debug or Release, so a Debug build is easy to tell apart from the installed
/// app (panel badge, Settings title), and the two never run at once.
enum BuildFlavor {
    #if DEBUG
    static let isDebug = true
    #else
    static let isDebug = false
    #endif

    /// The Info.plist key holding the build configuration (`$(CONFIGURATION)`),
    /// so one copy of Mosaic can tell how another running copy was built.
    static let infoKey = "MosaicBuildConfiguration"

    static var settingsTitle: String { isDebug ? "Mosaic Settings (Debug)" : "Mosaic Settings" }

    /// "1.6.0 (7)".
    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// Keeps a Debug and a Release copy from running side by side, since both
    /// write the same wallpaper settings. A Debug build quits any other copy;
    /// a Release build quits itself when a Debug copy is already running.
    @MainActor static func enforceSingleInstance() {
        let me = NSRunningApplication.current
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != me.processIdentifier }
        guard !others.isEmpty else { return }
        if isDebug {
            for other in others { other.terminate() }
            // Wait briefly so the other copy restores nothing over this one.
            let deadline = Date().addingTimeInterval(3)
            while others.contains(where: { !$0.isTerminated }), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            for other in others where !other.isTerminated { other.forceTerminate() }
        } else if others.contains(where: isDebugCopy) {
            exit(0)
        }
    }

    private static func isDebugCopy(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL, let bundle = Bundle(url: url) else { return false }
        return bundle.object(forInfoDictionaryKey: infoKey) as? String == "Debug"
    }
}

/// An orange "DEBUG" capsule shown only in Debug builds.
struct DebugBuildBadge: View {
    var showsVersion = true

    var body: some View {
        if BuildFlavor.isDebug {
            HStack(spacing: 6) {
                Image(systemName: "ladybug.fill")
                Text("DEBUG BUILD")
                    .fontWeight(.bold)
                if showsVersion {
                    Text(BuildFlavor.versionText)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .font(.caption)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(.orange, in: Capsule())
            .accessibilityElement(children: .combine)
            .help("This is a Debug build, not the installed release")
        }
    }
}
