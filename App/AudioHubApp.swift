import SwiftUI

@main
struct AudioHubApp: App {
    @StateObject private var router = AudioRouter.shared

    init() {
        // Start capturing as soon as the app launches, not when the menu is first opened.
        Task { @MainActor in
            AudioRouter.shared.start()
            #if DEBUG
            if let path = UserDefaults.standard.string(forKey: "snapshot") { DebugSnapshot.write(to: path) }
            #endif
        }
    }

    var body: some Scene {
        MenuBarExtra("AudioHub", systemImage: router.state.engineEnabled ? "slider.vertical.3" : "slider.horizontal.3") {
            RootView().environmentObject(router)
        }
        .menuBarExtraStyle(.window)
    }
}

#if DEBUG
/// `AudioHub -snapshot /path/out.png` renders the menu window offscreen to a PNG, for checking the
/// UI without opening the menu bar item (no Accessibility or Screen Recording access needed).
/// Add `-snapshotTall YES` to render just the Routing tab, 1600 points tall.
@MainActor
enum DebugSnapshot {
    private static var window: NSWindow?

    static func write(to path: String) {
        let tall = UserDefaults.standard.bool(forKey: "snapshotTall")
        let root = tall ? AnyView(RoutingView()) : AnyView(RootView())
        let host = NSHostingView(rootView: root.environmentObject(AudioRouter.shared))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 660, height: tall ? 1600 : 720),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.backgroundColor = .windowBackgroundColor
        window.orderFrontRegardless()
        Self.window = window
        // Let devices load and port positions settle (cables are drawn from measured frames).
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            // A process may capture its own windows without Screen Recording access.
            guard let image = CGWindowListCreateImage(
                .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution])
            else { return }
            let rep = NSBitmapImageRep(cgImage: image)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            window.orderOut(nil)
        }
    }
}
#endif
