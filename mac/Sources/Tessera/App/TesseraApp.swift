import AppKit
import SwiftUI

/// Started from `TesseraMain`, which handles headless command-line modes first.
struct TesseraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // The App value is created once per launch. A plain stored reference avoids
    // the `@State` macro, whose SwiftUIMacros plugin ships only with Xcode.app.
    private let model = AppModel()

    var body: some Scene {
        WindowGroup(L10n.string("app.title")) {
            ContentView(model: model)
                .frame(minWidth: 760, minHeight: 480)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)
    }
}

/// Lets `swift run` behave like a regular foreground app outside a bundle.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Use the transparent master PNG for the running Dock icon so macOS 26/27
        // keeps the borderless 3D silhouette instead of wrapping it in a gray plate.
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            let icon = NSImage(contentsOf: iconURL)
        {
            NSApp.applicationIconImage = icon
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

struct ContentView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            InfoBar(model: model)
            Divider()
            TreemapView(model: model)
        }
        .background(Color(red: 0.102, green: 0.110, blue: 0.122))
    }
}

private struct InfoBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 16) {
            Text(L10n.string("app.title"))
                .font(.system(size: 13, weight: .semibold))
            Text(statusText)
                .foregroundStyle(.secondary)
            Spacer(minLength: 16)
            stat("stat.abi", "\(model.abiVersion)")
            stat("stat.nodes", "\(model.nodeCount)")
            stat("stat.rects", "\(model.rectCount)")
            stat("stat.device", model.deviceName ?? L10n.string("stat.device.none"))
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(.bar)
    }

    private var statusText: String {
        if !model.isCoreReady { return L10n.string("status.coreUnavailable") }
        if model.deviceName == nil { return L10n.string("status.noMetal") }
        return L10n.string("status.demo")
    }

    private func stat(_ key: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(L10n.string(key)).foregroundStyle(.tertiary)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
