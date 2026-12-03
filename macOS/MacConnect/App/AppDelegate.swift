import AppKit
import Foundation

/// Handles macOS application lifecycle hooks and clean shutdown of network services.
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let logger = AppLogger.shared
    public weak var coordinator: AppCoordinator?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        logger.log(.info, category: "Lifecycle", "MacConnect macOS application launched")
    }

    public func applicationWillTerminate(_ notification: Notification) {
        logger.log(.info, category: "Lifecycle", "MacConnect macOS application terminating; shutting down services")
        coordinator?.shutdown()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep MenuBarExtra alive even if main window is closed.
        false
    }
}
