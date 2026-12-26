import AppKit
import LlamaSwitcherCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = SwitcherStore()
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusBarController = StatusBarController(store: store)
        store.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.stop()
        statusBarController?.tearDown()
    }
}

@main
struct LlamaSwitcherMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { AppDelegate() }
        app.delegate = delegate
        app.run()
    }
}
