import AppKit
import os

enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "io.github.dnf.airpods-mic-pin"
    static let app = Logger(subsystem: subsystem, category: "app")
    static let audio = Logger(subsystem: subsystem, category: "audio")
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory) // menu-bar only, even when run unbundled
    app.run()
}
