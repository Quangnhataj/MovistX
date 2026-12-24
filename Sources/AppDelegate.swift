import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: MainWindowController?
    private var pendingTarget: String?
    private var pendingStartSeconds: Double?
    private var pendingTestSeeks: [Double] = []
    private var testSeekTimer: Timer?
    private var isBackgroundQA = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        let environment = ProcessInfo.processInfo.environment
        isBackgroundQA = arguments.contains("--bg") || environment["MOVISTX_QA_BG"] == "1"

        let args = Array(arguments.dropFirst())
        for arg in args {
            if arg.hasPrefix("--start="), let val = Double(String(arg.dropFirst("--start=".count))), val >= 0 {
                pendingStartSeconds = val
            } else if arg.hasPrefix("--test-seeks=") {
                let rawList = String(arg.dropFirst("--test-seeks=".count))
                pendingTestSeeks = rawList
                    .split(separator: ",")
                    .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                    .filter { $0 >= 0 }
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
        if isBackgroundQA {
            if let win = wc.window {
                win.alphaValue = 0.0
                win.ignoresMouseEvents = true
                win.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                win.orderBack(nil)
            }
        } else {
            wc.showWindow(nil)
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        // Pre-warm rqbit & persistent DHT table so first click starts fast
        DispatchQueue.global(qos: .utility).async {
            RqbitManager.shared.ensureStarted { _ in }
        }

        if let pendingTarget {
            let startSec = self.pendingStartSeconds
            self.pendingTarget = nil
            self.pendingStartSeconds = nil
            wc.openTarget(pendingTarget, startSeconds: startSec)
        }

        if !pendingTestSeeks.isEmpty {
            let seeks = pendingTestSeeks
            pendingTestSeeks = []
            startTestSeekRunner(wc: wc, targets: seeks)
        }
    }

    private func startTestSeekRunner(wc: MainWindowController, targets: [Double]) {
        enum Phase {
            case waitingPlayback
            case waitingArrival(Int, UInt64, CFAbsoluteTime)
            case verifyingAdvance(Int, Double, Int, CFAbsoluteTime)
        }
        var phase: Phase = .waitingPlayback
        testSeekTimer?.invalidate()
        testSeekTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, weak wc] timer in
            guard let self, let wc else { timer.invalidate(); return }
            let st = wc.engine.snapshotState()
            switch phase {
            case .waitingPlayback:
                if !st.isIdle && !st.isBuffering && st.duration > 60 && st.timePos >= 0.5 {
                    let target = targets[0]
                    let prevCount = st.seekRestartCount
                    fputs("[MovistX] test-seek issuing target=\(Int(target)) from=\(String(format: "%.2f", st.timePos))\n", stderr)
                    fflush(stderr)
                    wc.engine.seek(absolute: target)
                    phase = .waitingArrival(0, prevCount, CFAbsoluteTimeGetCurrent())
                }
            case .waitingArrival(let idx, let prevCount, let issuedCFA):
                let target = targets[idx]
                let dt = CFAbsoluteTimeGetCurrent() - issuedCFA
                // Validate seekRestartCount incremented AND position is within 40s of target
                if !st.isIdle && !st.isBuffering && st.seekRestartCount > prevCount && abs(st.timePos - target) <= 40.0 && st.timePos > 1.0 {
                    let elapsedMs = Int((dt * 1000).rounded())
                    let realArrived = st.lastSeekRestartPos > 1.0 ? st.lastSeekRestartPos : st.timePos
                    phase = .verifyingAdvance(idx, realArrived, elapsedMs, CFAbsoluteTimeGetCurrent())
                } else if dt >= 35.0 {
                    let reason: String
                    if st.seekRestartCount == prevCount {
                        reason = "seekRestartCount_never_incremented"
                    } else if st.isIdle || st.isBuffering {
                        reason = "stuck_idle_or_buffering"
                    } else if abs(st.timePos - target) > 40.0 {
                        reason = "position_too_far_from_target"
                    } else {
                        reason = "position_too_close_to_zero"
                    }
                    fputs(String(format: "[MovistX] test-seek FAIL target=%d reason=%@ pos=%.2f restart=%llu/%llu idle=%d buffering=%d\n",
                                 Int(target), reason, st.timePos, st.seekRestartCount, prevCount, st.isIdle ? 1 : 0, st.isBuffering ? 1 : 0), stderr)
                    fflush(stderr)
                    self.testSeekTimer = nil
                    timer.invalidate()
                }
            case .verifyingAdvance(let idx, let arrivedPos, let elapsedMs, let verifyStart):
                let dt = CFAbsoluteTimeGetCurrent() - verifyStart
                if dt >= 2.5 {
                    let target = targets[idx]
                    let advanced = st.timePos - arrivedPos
                    let verdict = advanced >= 1.5 ? "PASS" : "FAIL"
                    fputs(String(format: "[MovistX] test-seek %@ target=%d arrived=%.2f post=%.2f advanced=%.2f elapsed-ms=%d\n",
                                 verdict, Int(target), arrivedPos, st.timePos, advanced, elapsedMs), stderr)
                    fflush(stderr)
                    let nextIdx = idx + 1
                    if verdict == "PASS" && nextIdx < targets.count {
                        let nextTarget = targets[nextIdx]
                        let prevCount = st.seekRestartCount
                        fputs("[MovistX] test-seek issuing target=\(Int(nextTarget)) from=\(String(format: "%.2f", st.timePos))\n", stderr)
                        fflush(stderr)
                        wc.engine.seek(absolute: nextTarget)
                        phase = .waitingArrival(nextIdx, prevCount, CFAbsoluteTimeGetCurrent())
                    } else {
                        fputs("[MovistX] test-seeks-complete count=\(nextIdx)\n", stderr)
                        fflush(stderr)
                        self.testSeekTimer = nil
                        timer.invalidate()
                    }
                }
            }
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
        if isBackgroundQA { return false }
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

    func applicationShouldTerminate(_ application: NSApplication) -> NSApplication.TerminateReply {
        mainWindowController?.saveResumePosition()
        // Unblock active local HTTP reads first, then cleanly destroy mpv handle
        RqbitManager.shared.dropAllTorrents()
        RqbitManager.shared.stopServer()
        mainWindowController?.engine.shutdown()
        TorrentBridge.shared.cleanupAndQuit()
        if UserDefaults.standard.bool(forKey: MovistPanelViewController.autoCleanKey) {
            _ = Self.clearStremioCache(notify: true)
        }
        mainWindowController?.engine.stopOwnedStremioServer()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        testSeekTimer?.invalidate()
        testSeekTimer = nil
        // Cleanup already performed in applicationShouldTerminate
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
        fileMenu.addItem(withTitle: "Kho phim…", action: #selector(menuToggleCatalog), keyEquivalent: "b")
        fileMenu.addItem(withTitle: "Open File…", action: #selector(menuOpenFile), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Open URL / Magnet…", action: #selector(menuOpenURL), keyEquivalent: "u")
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

    @objc private func menuToggleCatalog() { mainWindowController?.toggleCatalog() }
    @objc private func menuOpenFile() { mainWindowController?.presentOpenFilePanel() }
    @objc private func menuOpenURL() { mainWindowController?.presentOpenURLDialog() }
    @objc private func menuCleanCache() { _ = Self.clearStremioCache(notify: true) }
}

@main
enum MovistXMain {
    static var strongDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let arguments = ProcessInfo.processInfo.arguments
        let environment = ProcessInfo.processInfo.environment
        let isBackgroundQA = arguments.contains("--bg") || environment["MOVISTX_QA_BG"] == "1"

        let delegate = AppDelegate()
        strongDelegate = delegate
        app.delegate = delegate
        if isBackgroundQA {
            app.setActivationPolicy(.accessory)
        } else {
            app.setActivationPolicy(.regular)
        }
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
