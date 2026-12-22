import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: MainWindowController?
    private var pendingTarget: String?
    private var pendingStartSeconds: Double?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let args = Array(ProcessInfo.processInfo.arguments.dropFirst())
        for arg in args {
            if arg.hasPrefix("--start="), let val = Double(String(arg.dropFirst("--start=".count))), val >= 0 {
                pendingStartSeconds = val
            } else if !arg.hasPrefix("-"), pendingTarget == nil {
                pendingTarget = arg
            }
        }
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(event:replyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [
            MovistPanelViewController.autoCleanKey: true
        ])
        buildMenuBar()

        let wc = MainWindowController()
        mainWindowController = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if let pendingTarget {
            let startSec = self.pendingStartSeconds
            self.pendingTarget = nil
            self.pendingStartSeconds = nil
            wc.openTarget(pendingTarget, startSeconds: startSec)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        let target = first.isFileURL ? first.path : first.absoluteString
        if let wc = mainWindowController {
            wc.openTarget(target)
        } else {
            pendingTarget = target
        }
    }

    @objc private func handleGetURL(event: NSAppleEventDescriptor, replyEvent: NSAppleEventDescriptor) {
        guard let str = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        let target: String
        if str.hasPrefix("movistx://open?url="),
           let comp = URLComponents(string: str),
           let inner = comp.queryItems?.first(where: { $0.name == "url" })?.value {
            target = inner
        } else {
            target = str
        }
        if let wc = mainWindowController {
            wc.openTarget(target)
        } else {
            pendingTarget = target
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            mainWindowController?.showWindow(nil)
        }
        mainWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        mainWindowController?.engine.shutdown()
        if UserDefaults.standard.bool(forKey: MovistPanelViewController.autoCleanKey) {
            _ = Self.clearStremioCache(notify: true)
        }
        mainWindowController?.engine.stopOwnedStremioServer()
    }

    @discardableResult
    static func clearStremioCache(notify: Bool) -> Double {
        let fm = FileManager.default
        let cacheURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/stremio-server/stremio-cache")
        guard fm.fileExists(atPath: cacheURL.path) else { return 0 }

        // Tell live Stremio server to close torrent engines & file descriptors before removing cache files
        if let rmURL = URL(string: "http://127.0.0.1:11470/removeAll") {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 1.0
            cfg.timeoutIntervalForResource = 1.0
            let session = URLSession(configuration: cfg)
            let sem = DispatchSemaphore(value: 0)
            session.dataTask(with: rmURL) { _, _, _ in
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 1.2)
            session.finishTasksAndInvalidate()
        }

        var totalBytes: Int64 = 0
        if let enumerator = fm.enumerator(at: cacheURL, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true,
                   let sz = vals.fileSize {
                    totalBytes += Int64(sz)
                }
            }
        }
        if let items = try? fm.contentsOfDirectory(at: cacheURL, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }

        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        if notify && totalBytes > 0 {
            let msg = String(format: "Đã xem xong — tự dọn %.1f MB cache Stremio!", mb)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", "display notification \"\(msg)\" with title \"MovistX\""]
            try? task.run()
        }
        return mb
    }

    // MARK: - Menu Bar (enables Cmd+V paste, Cmd+O, Cmd+U, Cmd+Q, Cmd+W)

    private func buildMenuBar() {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit MovistX", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open File…", action: #selector(menuOpenFile), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Open URL…", action: #selector(menuOpenURL), keyEquivalent: "u")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Dọn cache Stremio ngay", action: #selector(menuCleanCache), keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu (essential for Cmd+V paste in URL input!)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Window Menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func menuOpenFile() { mainWindowController?.presentOpenFilePanel() }
    @objc private func menuOpenURL() { mainWindowController?.presentOpenURLDialog() }
    @objc private func menuCleanCache() { _ = Self.clearStremioCache(notify: true) }
}

@main
enum MovistXMain {
    static var strongDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        strongDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
