import Cocoa
import UniformTypeIdentifiers

final class MovistPlayerWindow: NSWindow {
    var onKeyEvent: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if firstResponder is NSText || firstResponder is NSTextView {
            super.keyDown(with: event)
            return
        }
        if onKeyEvent?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

final class MainWindowController: NSWindowController, NSWindowDelegate, MpvEngineDelegate, VideoLayerViewDelegate, MovistControlBarDelegate {
    let engine = MpvEngine()
    private let videoView: VideoLayerView
    private let controlBar = MovistControlBar()
    private let welcomeCard = MovistWelcomeCard()
    private let topInfoPill = MovistTopInfoPill()
    private let bilingualSubOverlay = BilingualSubOverlay()
    private let bilingualEngine = BilingualSubEngine()
    private let toastView = MovistToastView()

    private var hudHideTimer: Timer?
    private var bilingualSyncTimer: Timer?
    private var isHudVisible = true
    private var isAlwaysOnTop = false
    private var didAutoResizeForCurrentFile = false
    private weak var activePopover: NSPopover?
    private var isBilingualModeActive = false
    private var lastLookaheadFedKey = ""
    private var loggedBilingualSyncCount = 0

    init() {
        self.videoView = VideoLayerView(engine: engine)
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let winW: CGFloat = min(1060, screenFrame.width * 0.8)
        let winH: CGFloat = min(640, screenFrame.height * 0.8)
        let rect = NSRect(
            x: screenFrame.midX - winW / 2,
            y: screenFrame.midY - winH / 2,
            width: winW,
            height: winH
        )
        let win = MovistPlayerWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "MovistX"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.backgroundColor = .black
        win.appearance = NSAppearance(named: .darkAqua)
        win.isMovableByWindowBackground = false
        win.minSize = NSSize(width: 480, height: 300)
        win.collectionBehavior = [.fullScreenPrimary]

        super.init(window: win)
        win.delegate = self
        engine.delegate = self
        videoView.interactionDelegate = self
        controlBar.delegate = self

        win.onKeyEvent = { [weak self] ev in
            self?.handleKeyDown(ev) ?? false
        }

        setupViews(in: win)
        welcomeCard.prefillFromClipboardIfNeeded()
        scheduleHudHide()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews(in window: NSWindow) {
        guard let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor

        videoView.translatesAutoresizingMaskIntoConstraints = false
        controlBar.translatesAutoresizingMaskIntoConstraints = false
        welcomeCard.translatesAutoresizingMaskIntoConstraints = false
        topInfoPill.translatesAutoresizingMaskIntoConstraints = false
        bilingualSubOverlay.translatesAutoresizingMaskIntoConstraints = false
        toastView.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(videoView)
        content.addSubview(bilingualSubOverlay)
        content.addSubview(topInfoPill)
        content.addSubview(controlBar)
        content.addSubview(welcomeCard)
        content.addSubview(toastView)

        let subCenterX = bilingualSubOverlay.centerXAnchor.constraint(equalTo: content.centerXAnchor, constant: bilingualSubOverlay.offsetX)
        let subBottom = bilingualSubOverlay.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: bilingualSubOverlay.bottomOffset)
        bilingualSubOverlay.centerXConstraint = subCenterX
        bilingualSubOverlay.bottomConstraint = subBottom

        NSLayoutConstraint.activate([
            videoView.topAnchor.constraint(equalTo: content.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            videoView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            subCenterX,
            subBottom,
            bilingualSubOverlay.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.86),

            topInfoPill.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            topInfoPill.centerXAnchor.constraint(equalTo: content.centerXAnchor),

            controlBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            controlBar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            controlBar.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.92),
            controlBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 560),

            welcomeCard.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            welcomeCard.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            toastView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            toastView.topAnchor.constraint(equalTo: content.topAnchor, constant: 62)
        ])

        welcomeCard.onPlayURL = { [weak self] target in
            self?.openTarget(target)
        }
        welcomeCard.onOpenFile = { [weak self] in
            self?.presentOpenFilePanel()
        }
        welcomeCard.onCleanCache = { [weak self] in
            let mb = AppDelegate.clearStremioCache(notify: true)
            self?.toastView.show(mb > 0 ? String(format: "Đã dọn %.1f MB cache Stremio", mb) : "Cache Stremio đang trống")
        }

        topInfoPill.isHidden = true
    }

    func openTarget(_ target: String, startSeconds: Double? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        MovistWelcomeCard.recordRecent(trimmed)
        welcomeCard.reloadRecents()
        didAutoResizeForCurrentFile = false
        welcomeCard.isHidden = true
        topInfoPill.setText("Đang mở luồng…")
        topInfoPill.isHidden = false
        engine.load(trimmed, startSeconds: startSeconds)
        window?.makeFirstResponder(videoView)
        showHud()
    }

    func presentOpenFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.title = "Chọn file phim để phát"
        var mediaTypes: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .avi]
        for ext in ["mkv", "ts", "m2ts", "webm", "flv", "wmv", "iso"] {
            if let ut = UTType(filenameExtension: ext) {
                mediaTypes.append(ut)
            }
        }
        panel.allowedContentTypes = mediaTypes
        panel.allowsOtherFileTypes = true
        panel.begin { [weak self] resp in
            if resp == .OK, let url = panel.url {
                self?.openTarget(url.path)
            }
        }
    }

    func presentOpenSubtitlePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.title = "Chọn file phụ đề (.srt, .ass, .vtt)"
        let subExts = ["srt", "ass", "ssa", "vtt", "sub", "smi"]
        panel.allowedContentTypes = subExts.compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = true
        panel.begin { [weak self] resp in
            if resp == .OK, let url = panel.url {
                self?.bilingualEngine.loadExternalSubtitleFile(url.path)
                self?.engine.addExternalSub(url.path)
                self?.toastView.show("Đã nạp phụ đề: \(url.lastPathComponent)")
                if let st = self?.engine.snapshotState() {
                    self?.updateBilingualEngineState(state: st)
                }
            }
        }
    }

    func presentOpenURLDialog() {
        let st = engine.snapshotState()
        if st.isIdle {
            welcomeCard.isHidden = false
            welcomeCard.prefillFromClipboardIfNeeded()
            window?.makeFirstResponder(welcomeCard.urlField)
            return
        }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Mở link Stremio / URL mới"
        alert.informativeText = "Paste link (http://localhost:11470/...) để phát ngay bằng MovistX:"
        alert.addButton(withTitle: "Phát ngay")
        alert.addButton(withTitle: "Hủy")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           clip.hasPrefix("http://") || clip.hasPrefix("https://") || clip.hasPrefix("/") {
            input.stringValue = clip
        }
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        alert.beginSheetModal(for: window) { [weak self] resp in
            if resp == .alertFirstButtonReturn {
                let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { self?.openTarget(text) }
            }
        }
    }

    func toggleAlwaysOnTop(_ forceValue: Bool? = nil) {
        isAlwaysOnTop = forceValue ?? !isAlwaysOnTop
        window?.level = isAlwaysOnTop ? .floating : .normal
        toastView.show(isAlwaysOnTop ? "Ghim trên cùng: BẬT" : "Ghim trên cùng: TẮT")
    }

    func setWindowScale(_ scale: CGFloat) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let st = engine.snapshotState()
        let vw = st.videoWidth > 0 ? CGFloat(st.videoWidth) : 1280
        let vh = st.videoHeight > 0 ? CGFloat(st.videoHeight) : 720
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetW = min(screen.width * 0.95, max(480, vw * scale))
        let targetH = min(screen.height * 0.95, max(300, targetW * (vh / max(1, vw))))
        var frame = window.frame
        let cx = frame.midX
        let cy = frame.midY
        frame.size = NSSize(width: targetW, height: targetH)
        frame.origin = NSPoint(x: cx - targetW / 2, y: cy - targetH / 2)
        window.setFrame(frame, display: true, animate: false)
    }

    private func resizeToVideoAspectIfNeeded(state: MpvPlaybackState) {
        guard !didAutoResizeForCurrentFile,
              state.videoWidth > 0, state.videoHeight > 0,
              let window, !window.styleMask.contains(.fullScreen) else { return }
        didAutoResizeForCurrentFile = true
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let ratio = CGFloat(state.videoWidth) / CGFloat(state.videoHeight)
        var w = min(screen.width * 0.85, max(720, window.frame.width))
        var h = w / ratio
        if h > screen.height * 0.85 {
            h = screen.height * 0.85
            w = h * ratio
        }
        var frame = window.frame
        let cx = frame.midX
        let cy = frame.midY
        frame.size = NSSize(width: w, height: h)
        frame.origin = NSPoint(x: max(screen.minX, min(screen.maxX - w, cx - w / 2)),
                               y: max(screen.minY, min(screen.maxY - h, cy - h / 2)))
        window.setFrame(frame, display: true, animate: false)
    }

    // MARK: - HUD Auto-Hide

    private func showHud() {
        let st = engine.snapshotState()
        controlBar.isHidden = false
        controlBar.update(state: st, isFullScreen: window?.styleMask.contains(.fullScreen) == true)
        bilingualSubOverlay.setHudAvoidance(!st.isIdle)
        if !isHudVisible {
            isHudVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                controlBar.animator().alphaValue = 1.0
                updateTopPillVisibility(state: st)
            }
        } else {
            updateTopPillVisibility(state: st)
        }
        NSCursor.setHiddenUntilMouseMoves(false)
        scheduleHudHide()
    }

    private func scheduleHudHide() {
        hudHideTimer?.invalidate()
        hudHideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            self?.hideHudIfIdle()
        }
    }

    private func hideHudIfIdle() {
        let st = engine.snapshotState()
        if st.isIdle || st.isPaused || activePopover?.isShown == true { return }
        if let mouse = window?.mouseLocationOutsideOfEventStream {
            let expanded = controlBar.frame.insetBy(dx: -12, dy: -12)
            if expanded.contains(mouse) {
                scheduleHudHide()
                return
            }
        }
        isHudVisible = false
        bilingualSubOverlay.setHudAvoidance(false)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            controlBar.animator().alphaValue = 0.0
            if !st.isBuffering {
                topInfoPill.animator().alphaValue = 0.0
            }
        }, completionHandler: { [weak self] in
            guard let self, !self.isHudVisible else { return }
            self.controlBar.isHidden = true
            if !self.engine.snapshotState().isBuffering {
                self.topInfoPill.isHidden = true
            }
        })
        if window?.styleMask.contains(.fullScreen) == true {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    private func updateTopPillVisibility(state: MpvPlaybackState) {
        if state.isIdle {
            topInfoPill.isHidden = true
            return
        }
        let speedMB = Double(state.cacheSpeedBytes) / (1024.0 * 1024.0)
        if state.isBuffering {
            let pct = state.cacheBufferingPct
            let txt = speedMB > 0.01
                ? String(format: "Đang nạp %d%% · %.1f MB/s", pct, speedMB)
                : String(format: "Đang nạp %d%%…", pct)
            topInfoPill.setText(txt)
            topInfoPill.isHidden = false
            topInfoPill.alphaValue = 1.0
        } else {
            if !isHudVisible {
                topInfoPill.isHidden = true
                topInfoPill.alphaValue = 0.0
                return
            }
            var parts: [String] = []
            if state.videoHeight >= 2000 { parts.append("4K") }
            else if state.videoHeight > 0 { parts.append("\(state.videoHeight)p") }
            if !state.videoCodec.isEmpty { parts.append(state.videoCodec.uppercased()) }
            if !state.hwdecCurrent.isEmpty && state.hwdecCurrent != "no" {
                parts.append(state.hwdecCurrent.uppercased())
            }
            if speedMB >= 0.05 {
                parts.append(String(format: "%.1f MB/s", speedMB))
            }
            if parts.isEmpty {
                topInfoPill.isHidden = true
            } else {
                topInfoPill.setText(parts.joined(separator: " · "))
                topInfoPill.isHidden = false
                topInfoPill.alphaValue = 1.0
            }
        }
    }

    // MARK: - MpvEngineDelegate

    func mpvDidStartLoading(target: String) {
        welcomeCard.isHidden = true
        lastLookaheadFedKey = ""
        loggedBilingualSyncCount = 0
        isBilingualModeActive = false
        stopBilingualSyncTimer()
        bilingualEngine.clearAll()
        bilingualSubOverlay.setLines(orig: "", trans: "", mode: BilingualSubMode.current)
        window?.title = URL(string: target)?.lastPathComponent ?? "MovistX"
        updateTopPillVisibility(state: engine.snapshotState())
    }

    func mpvDidLoadFile() {
        let st = engine.snapshotState()
        resizeToVideoAspectIfNeeded(state: st)
        updateTopPillVisibility(state: st)
        controlBar.update(state: st, isFullScreen: window?.styleMask.contains(.fullScreen) == true)
        updateBilingualEngineState(state: st)
        scheduleHudHide()
    }

    func mpvDidSeek() {
        if bilingualEngine.hasExternalCues {
            bilingualEngine.prefetchUpcoming(at: engine.interpolatedTimePos())
        } else {
            bilingualEngine.clearEmbeddedQueue()
        }
        lastLookaheadFedKey = ""
        syncBilingualOverlay()
    }

    func mpvDidEndFile(reason: Int, errorCode: Int, errorText: String?) {
        let st = engine.snapshotState()
        lastLookaheadFedKey = ""
        isBilingualModeActive = false
        stopBilingualSyncTimer()
        bilingualEngine.clearAll()
        bilingualSubOverlay.setLines(orig: "", trans: "", mode: BilingualSubMode.current)
        if reason == 4 {
            welcomeCard.isHidden = false
            topInfoPill.isHidden = true
            toastView.show("Không phát được: \(errorText ?? "Lỗi \(errorCode)")", duration: 2.5)
        } else if st.isIdle {
            welcomeCard.isHidden = false
            topInfoPill.isHidden = true
        }
    }

    func mpvWillAutoRecoverStremio(resumeSeconds: Double) {
        welcomeCard.isHidden = true
        topInfoPill.setText("Đang khởi động lại luồng Stremio…")
        topInfoPill.isHidden = false
        topInfoPill.alphaValue = 1.0
        toastView.show("Stremio vừa tắt — đang tự bật server nhẹ và phát tiếp…", duration: 2.5)
    }

    func mpvPropertyChanged(name: String, state: MpvPlaybackState) {
        let isFS = window?.styleMask.contains(.fullScreen) == true
        if isHudVisible || name == "pause" || name == "duration" || name == "mute" || name == "volume" {
            controlBar.update(state: state, isFullScreen: isFS)
        }
        if name == "width" || name == "height" {
            resizeToVideoAspectIfNeeded(state: state)
        }
        if name == "paused-for-cache" || name == "cache-buffering-state" || name == "cache-speed" ||
            name == "hwdec-current" || name == "video-codec" || name == "height" {
            updateTopPillVisibility(state: state)
        }
        if name == "media-title" && !state.mediaTitle.isEmpty {
            window?.title = state.mediaTitle
        }
        if name == "sub-visibility" || name == "sid" || name == "secondary-sid" ||
            name == "sub-scale" || name == "track-list/count" {
            updateBilingualEngineState(state: state)
        }
        if name == "sub-text" {
            if !isBilingualModeActive {
                updateBilingualEngineState(state: state)
            }
            if isBilingualModeActive && !bilingualEngine.hasExternalCues {
                let raw = state.currentSubText
                let key = "\(raw)|\(String(format: "%.2f", state.currentSubStart))"
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && key != lastLookaheadFedKey {
                    lastLookaheadFedKey = key
                    bilingualEngine.ingestLookaheadCue(
                        rawText: raw,
                        rawStart: state.currentSubStart,
                        rawEnd: state.currentSubEnd,
                        currentTimePos: state.timePos,
                        lookaheadSec: 1.5
                    )
                }
            }
            syncBilingualOverlay()
        }
    }

    private func computeBilingualActive(state: MpvPlaybackState) -> Bool {
        let autoEnabled = UserDefaults.standard.object(forKey: MovistPanelViewController.autoTranslateKey) as? Bool ?? true
        guard autoEnabled, state.subVisible, !state.isIdle else { return false }
        let subTracks = engine.listTracks().filter { $0.type == "sub" }
        let primaryTrack = subTracks.first { String($0.id) == state.primarySubId }
        let primaryLang = primaryTrack?.lang.lowercased() ?? ""
        let isPrimaryVi = ["vi", "vie", "vietnamese"].contains(primaryLang)
        let hasSecondaryTrack = !state.secondarySubId.isEmpty && state.secondarySubId != "no"
        let hasViTrack = subTracks.contains { ["vi", "vie", "vietnamese"].contains($0.lang.lowercased()) }
        let primaryIsText = primaryTrack?.isTextSubtitle ?? true
        if bilingualEngine.hasExternalCues && !hasSecondaryTrack && !isPrimaryVi && primaryIsText {
            return true
        }
        return !hasSecondaryTrack && !isPrimaryVi && !hasViTrack && primaryIsText && state.primarySubId != "no"
    }

    private func updateBilingualEngineState(state: MpvPlaybackState) {
        bilingualEngine.onTranslationReady = { [weak self] in
            DispatchQueue.main.async {
                self?.syncBilingualOverlay()
            }
        }
        let active = computeBilingualActive(state: state)
        isBilingualModeActive = active
        if active {
            let lookahead = bilingualEngine.hasExternalCues ? 0.0 : 1.5
            engine.setBilingualOverlayMode(active: true, lookaheadSeconds: lookahead)
            startBilingualSyncTimer()
            syncBilingualOverlay()
        } else {
            engine.setBilingualOverlayMode(active: false, lookaheadSeconds: 0.0)
            stopBilingualSyncTimer()
            bilingualSubOverlay.setLines(orig: "", trans: "", mode: BilingualSubMode.current)
        }
    }

    private func startBilingualSyncTimer() {
        guard bilingualSyncTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.syncBilingualOverlay()
        }
        RunLoop.main.add(timer, forMode: .common)
        bilingualSyncTimer = timer
    }

    private func stopBilingualSyncTimer() {
        bilingualSyncTimer?.invalidate()
        bilingualSyncTimer = nil
    }

    private func syncBilingualOverlay() {
        let mode = BilingualSubMode.current
        let st = engine.snapshotState()
        bilingualSubOverlay.updateScale(st.subScale)
        guard isBilingualModeActive, st.subVisible, !st.isIdle else {
            bilingualSubOverlay.setLines(orig: "", trans: "", mode: mode)
            return
        }
        let nowPos = engine.interpolatedTimePos()
        if bilingualEngine.hasExternalCues {
            bilingualEngine.prefetchUpcoming(at: nowPos - st.userSubDelay)
        }
        guard let display = bilingualEngine.activeDisplay(at: nowPos, userDelay: st.userSubDelay, mode: mode) else {
            bilingualSubOverlay.setLines(orig: "", trans: "", mode: mode)
            return
        }
        bilingualSubOverlay.setLines(orig: display.orig, trans: display.trans, mode: mode)
        if display.lagMs >= 0 && display.trans != "…" && !display.trans.isEmpty && loggedBilingualSyncCount < 4 {
            loggedBilingualSyncCount += 1
            let tag = display.lagMs == 0 ? "prefetched" : "live"
            fputs("[MovistX] bilingual-sync: lag=\(display.lagMs)ms (\(tag)) \"\(display.orig)\" -> \"\(display.trans)\"\n", stderr)
            fflush(stderr)
        }
    }

    // MARK: - VideoLayerViewDelegate

    func videoViewDidSingleClick() {
        if !engine.snapshotState().isIdle {
            controlBarDidTogglePlay()
        }
        showHud()
    }

    func videoViewDidDoubleClick() {
        controlBarDidToggleFullscreen()
    }

    func videoViewDidReceiveMedia(_ target: String) {
        openTarget(target)
    }

    func videoViewDidReceiveSubtitle(_ path: String) {
        bilingualEngine.loadExternalSubtitleFile(path)
        engine.addExternalSub(path)
        updateBilingualEngineState(state: engine.snapshotState())
        toastView.show("Đã nạp phụ đề: \(URL(fileURLWithPath: path).lastPathComponent)")
    }

    func videoViewMouseMoved() {
        showHud()
    }

    func videoViewDidScrollVolume(delta: Double) {
        engine.adjustVolume(delta: delta)
        let vol = Int(engine.snapshotState().volume.rounded())
        toastView.show("Âm lượng \(vol)%")
    }

    // MARK: - MovistControlBarDelegate

    func controlBarDidTogglePlay() {
        engine.togglePause()
        let paused = engine.snapshotState().isPaused
        toastView.show(paused ? "Tạm dừng" : "Phát")
        showHud()
    }

    func controlBarDidSeekRelative(_ delta: Double) {
        engine.seek(relative: delta)
        let sign = delta >= 0 ? "+" : ""
        toastView.show("Tua \(sign)\(Int(delta))s")
        showHud()
    }

    func controlBarDidSeekAbsolute(_ seconds: Double) {
        engine.seek(absolute: seconds)
        showHud()
    }

    func controlBarDidToggleMute() {
        engine.toggleMute()
        toastView.show(engine.snapshotState().isMuted ? "Đã tắt tiếng" : "Đã bật tiếng")
    }

    func controlBarDidChangeVolume(_ volume: Double) {
        engine.setVolume(volume)
    }

    func controlBarDidOpenURL() {
        presentOpenURLDialog()
    }

    func controlBarDidOpenFile() {
        presentOpenFilePanel()
    }

    func controlBarDidClickSubtitles(from sender: NSView) {
        openControlPanel(tab: 2, from: sender)
    }

    func controlBarDidClickSettings(from sender: NSView) {
        openControlPanel(tab: 0, from: sender)
    }

    private func openControlPanel(tab: Int, from anchorView: NSView) {
        activePopover?.close()
        let vc = MovistPanelViewController(
            engine: engine,
            initialTab: tab,
            isOnTop: isAlwaysOnTop,
            onToggleOnTop: { [weak self] val in self?.toggleAlwaysOnTop(val) },
            onOpenSubFile: { [weak self] in
                self?.activePopover?.close()
                DispatchQueue.main.async {
                    self?.presentOpenSubtitlePanel()
                }
            },
            onCleanNow: { [weak self] in
                let mb = AppDelegate.clearStremioCache(notify: true)
                self?.toastView.show(mb > 0 ? String(format: "Đã dọn %.1f MB cache Stremio", mb) : "Cache Stremio đang trống")
            },
            onAutoTranslateChanged: { [weak self] in
                guard let self else { return }
                self.updateBilingualEngineState(state: self.engine.snapshotState())
            }
        )
        let pop = NSPopover()
        pop.behavior = .transient
        pop.appearance = NSAppearance(named: .darkAqua)
        pop.contentViewController = vc
        pop.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
        activePopover = pop
        showHud()
    }

    func controlBarDidToggleFullscreen() {
        window?.toggleFullScreen(nil)
        showHud()
    }

    // MARK: - Movist Keybindings

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()

        switch event.keyCode {
        case 49: // Space
            controlBarDidTogglePlay()
            return true
        case 36, 76: // Return / Enter
            controlBarDidToggleFullscreen()
            return true
        case 53: // Esc
            if window?.styleMask.contains(.fullScreen) == true {
                window?.toggleFullScreen(nil)
                return true
            }
            return false
        case 123: // Left arrow
            if mods == [.shift, .option] { controlBarDidSeekRelative(-300); return true }
            if mods == [.option] { controlBarDidSeekRelative(-60); return true }
            if mods == [.control, .option] { engine.cycleSub(forward: false); return true }
            if mods.isEmpty { controlBarDidSeekRelative(-10); return true }
        case 124: // Right arrow
            if mods == [.shift, .option] { controlBarDidSeekRelative(300); return true }
            if mods == [.option] { controlBarDidSeekRelative(60); return true }
            if mods == [.control, .option] { engine.cycleSub(forward: true); return true }
            if mods.isEmpty { controlBarDidSeekRelative(10); return true }
        case 126: // Up arrow
            if mods == [.command, .control] {
                engine.adjustSubScale(factor: 1.1)
                toastView.show("Cỡ chữ \(Int((engine.snapshotState().subScale * 100).rounded()))%")
                return true
            }
            let step: Double = mods.contains(.option) ? 2 : 10
            engine.adjustVolume(delta: step)
            toastView.show("Âm lượng \(Int(engine.snapshotState().volume.rounded()))%")
            return true
        case 125: // Down arrow
            if mods == [.command, .control] {
                engine.adjustSubScale(factor: 0.9)
                toastView.show("Cỡ chữ \(Int((engine.snapshotState().subScale * 100).rounded()))%")
                return true
            }
            let step: Double = mods.contains(.option) ? -2 : -10
            engine.adjustVolume(delta: step)
            toastView.show("Âm lượng \(Int(engine.snapshotState().volume.rounded()))%")
            return true
        default:
            break
        }

        if mods == [.command, .option] {
            if chars == "v" { openControlPanel(tab: 0, from: controlBar); return true }
            if chars == "a" { openControlPanel(tab: 1, from: controlBar); return true }
            if chars == "s" { openControlPanel(tab: 2, from: controlBar); return true }
        }
        if mods == [.command, .control] && chars == "v" {
            engine.toggleSubVisibility()
            toastView.show(engine.snapshotState().subVisible ? "Phụ đề: HIỆN" : "Phụ đề: ẨN")
            return true
        }
        if mods == [.command, .control] && chars == "f" {
            controlBarDidToggleFullscreen()
            return true
        }
        if mods == [.command] {
            if chars == "t" { toggleAlwaysOnTop(); return true }
            if chars == "0" { setWindowScale(0.5); return true }
            if chars == "1" { setWindowScale(1.0); return true }
            if chars == "2" { setWindowScale(1.5); return true }
            if chars == "o" { presentOpenFilePanel(); return true }
            if chars == "u" { presentOpenURLDialog(); return true }
        }
        if mods.isEmpty || mods == [.shift] {
            switch chars {
            case "f":
                controlBarDidToggleFullscreen(); return true
            case "m":
                controlBarDidToggleMute(); return true
            case "s":
                engine.cycleSub(forward: !mods.contains(.shift))
                toastView.show("Đã chuyển phụ đề")
                return true
            case ",":
                engine.adjustSubDelay(-0.1)
                toastView.show(String(format: "Trễ phụ đề %+.1fs", engine.snapshotState().userSubDelay))
                return true
            case ".":
                engine.adjustSubDelay(0.1)
                toastView.show(String(format: "Trễ phụ đề %+.1fs", engine.snapshotState().userSubDelay))
                return true
            case "/":
                engine.resetSubDelay()
                toastView.show("Trễ phụ đề 0.0s")
                return true
            case "z":
                engine.setSpeed(1.0)
                toastView.show("Tốc độ 1.0×")
                return true
            case "x":
                engine.multiplySpeed(0.9)
                toastView.show(String(format: "Tốc độ %.2f×", engine.snapshotState().speed))
                return true
            case "c":
                engine.multiplySpeed(1.1)
                toastView.show(String(format: "Tốc độ %.2f×", engine.snapshotState().speed))
                return true
            default:
                break
            }
        }
        return false
    }

    // MARK: - Window Lifecycle

    func windowDidEnterFullScreen(_ notification: Notification) {
        controlBar.update(state: engine.snapshotState(), isFullScreen: true)
        scheduleHudHide()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        NSCursor.setHiddenUntilMouseMoves(false)
        controlBar.update(state: engine.snapshotState(), isFullScreen: false)
        showHud()
    }

    func windowWillClose(_ notification: Notification) {
        hudHideTimer?.invalidate()
        stopBilingualSyncTimer()
        engine.shutdown()
    }
}
