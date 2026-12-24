import Cocoa
import UniformTypeIdentifiers

/// Playback positions that survive app restarts.
enum ResumeStore {
    private static let key = "MovistXResume" // [id: [position, savedAt]]

    static func position(for ids: [String]) -> Double? {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
        return ids.compactMap { all[$0] }.filter { $0.count == 2 }.max { $0[1] < $1[1] }?[0]
    }

    static func save(_ position: Double?, for ids: [String]) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
        let now = Date().timeIntervalSince1970
        for id in ids { all[id] = position.map { [$0, now] } }
        while all.count > 200, let oldest = all.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }) {
            all[oldest.key] = nil
        }
        UserDefaults.standard.set(all, forKey: key)
    }
}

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
    private let catalogView = MovistCatalogView()
    private let topInfoPill = MovistTopInfoPill()
    private let bilingualSubOverlay = BilingualSubOverlay()
    private static let embeddedLookaheadSec: Double = 3.5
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
    private var pendingOnlineSubPath: String?
    private var didAttachOnlineSubForCurrentFile = false
    private var currentCatalogTitle = ""
    private var pausedByCatalog = false
    private var loadGeneration: UInt64 = 0
    private var isResolvingStream = false // keeps the connect status visible while mpv is still idle
    private var isCurrentFileLoaded = false
    private var resumeIds: [String] = []        // ids of the file on screen
    private var pendingResumeIds: [String] = [] // ids of the file being opened
    private var pendingResumeAt: Double?
    private var lastResumeSaveCFA: CFAbsoluteTime = 0

    init() {
        self.videoView = VideoLayerView(engine: engine)
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let winW: CGFloat = min(1180, screenFrame.width * 0.86)
        let winH: CGFloat = min(740, screenFrame.height * 0.84)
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
        catalogView.translatesAutoresizingMaskIntoConstraints = false
        topInfoPill.translatesAutoresizingMaskIntoConstraints = false
        bilingualSubOverlay.translatesAutoresizingMaskIntoConstraints = false
        toastView.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(videoView)
        content.addSubview(bilingualSubOverlay)
        content.addSubview(topInfoPill)
        content.addSubview(controlBar)
        content.addSubview(catalogView)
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

            catalogView.topAnchor.constraint(equalTo: content.topAnchor),
            catalogView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            catalogView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            catalogView.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            toastView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            toastView.topAnchor.constraint(equalTo: content.topAnchor, constant: 62)
        ])

        catalogView.onPlayCatalogStream = { [weak self] stream, imdbId, mediaType, videoId, displayTitle, dub in
            self?.playCatalogStream(stream: stream, imdbId: imdbId, mediaType: mediaType, videoId: videoId, displayTitle: displayTitle, dub: dub)
        }
        catalogView.onPlayURL = { [weak self] target in
            self?.openTarget(target)
        }
        catalogView.onOpenFile = { [weak self] in
            self?.presentOpenFilePanel()
        }
        catalogView.onResumePlayback = { [weak self] in
            self?.toggleCatalog()
        }
        catalogView.onCleanCache = { [weak self] in
            RqbitManager.shared.dropAllTorrents()
            self?.cancelPendingResolve()
            let mb = AppDelegate.clearStremioCache(notify: true)
            DispatchQueue.main.async {
                self?.toastView.show(mb > 0 ? String(format: "Đã dọn %.1f MB cache", mb) : "Đã dọn cache rqbit (0B)")
            }
        }

        topInfoPill.isHidden = true
    }

    /// dropAllTorrents() silences a pending prepare, so restore the UI here.
    private func cancelPendingResolve() {
        guard isResolvingStream else { return }
        loadGeneration &+= 1
        isResolvingStream = false
        topInfoPill.isHidden = true
        if engine.snapshotState().isIdle { catalogView.isHidden = false }
    }

    func saveResumePosition() {
        guard isCurrentFileLoaded, !resumeIds.isEmpty else { return }
        let st = engine.snapshotState()
        guard !st.isIdle, st.duration > 300, st.timePos > 30 else { return }
        lastResumeSaveCFA = CFAbsoluteTimeGetCurrent()
        let finished = st.timePos > st.duration * 0.95
        ResumeStore.save(finished ? nil : st.timePos - 3, for: resumeIds)
    }

    /// Saves the outgoing file, then returns where the incoming one should start.
    private func prepareResume(ids: [String], explicit: Double? = nil) -> Double? {
        saveResumePosition()
        resumeIds = []
        pendingResumeIds = ids
        pendingResumeAt = explicit == nil ? ResumeStore.position(for: ids) : nil
        return explicit ?? pendingResumeAt
    }

    func openTarget(_ target: String, startSeconds: Double? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let isMagnet = trimmed.lowercased().hasPrefix("magnet:")
        let resumeId = isMagnet ? TorrentBridge.infoHash(from: trimmed).map { "bt:" + $0.lowercased() } : trimmed
        let startAt = prepareResume(ids: resumeId.map { [$0] } ?? [], explicit: startSeconds)
        loadGeneration &+= 1
        pendingOnlineSubPath = nil
        isResolvingStream = false
        isCurrentFileLoaded = false
        currentCatalogTitle = ""
        MovistWelcomeCard.recordRecent(trimmed)
        catalogView.reloadRecents()
        didAutoResizeForCurrentFile = false
        didAttachOnlineSubForCurrentFile = false
        pausedByCatalog = false
        catalogView.isHidden = true

        if trimmed.lowercased().hasPrefix("magnet:") {
            guard let hash = TorrentBridge.infoHash(from: trimmed) else {
                catalogView.isHidden = false
                toastView.show("Link magnet không hợp lệ", duration: 3.0)
                return
            }
            let trackers = Self.extractTrackers(fromMagnet: trimmed)
            let dnTitle = Self.extractDisplayName(fromMagnet: trimmed) ?? "MovistX Stream"
            currentCatalogTitle = dnTitle
            window?.title = dnTitle
            resolveAndLoadTorrent(
                infoHash: hash,
                fileIdx: nil,
                extraTrackers: trackers,
                displayTitle: dnTitle,
                startSeconds: startAt
            )
            return
        }

        topInfoPill.setText("Đang mở luồng…")
        topInfoPill.isHidden = false
        topInfoPill.alphaValue = 1.0
        engine.load(trimmed, startSeconds: startAt)
        window?.makeFirstResponder(videoView)
        showHud()
    }

    // MARK: - Kho Phim & Stream Hybrid (Debrid CDN -> rqbit 9.1 Rust arm64 P2P)

    private static func extractTrackers(fromMagnet magnet: String) -> [String] {
        guard let comps = URLComponents(string: magnet) else { return [] }
        return (comps.queryItems ?? [])
            .filter { $0.name.lowercased() == "tr" }
            .compactMap { $0.value?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func extractDisplayName(fromMagnet magnet: String) -> String? {
        guard let comps = URLComponents(string: magnet) else { return nil }
        let dn = comps.queryItems?.first(where: { $0.name.lowercased() == "dn" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (dn?.isEmpty == false) ? dn : nil
    }

    private func resolveAndLoadTorrent(
        infoHash: String,
        fileIdx: Int?,
        extraTrackers: [String],
        displayTitle: String,
        startSeconds: Double?
    ) {
        loadGeneration &+= 1
        let gen = loadGeneration
        let cleanHash = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        isResolvingStream = true
        isCurrentFileLoaded = false

        topInfoPill.isHidden = false
        topInfoPill.alphaValue = 1.0
        window?.makeFirstResponder(videoView)
        showHud()

        func startRqbit() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.topInfoPill.setText("Đang kết nối peer (\(RqbitManager.shared.activeEngineDisplayName))…")
                self.topInfoPill.isHidden = false
                self.topInfoPill.alphaValue = 1.0
            }
            RqbitManager.shared.prepareStreamURL(
                infoHash: cleanHash,
                fileIdx: fileIdx,
                extraTrackers: extraTrackers,
                title: displayTitle
            ) { [weak self] streamURL in
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == gen else { return }
                    self.isResolvingStream = false
                    guard let streamURL else {
                        self.catalogView.isHidden = false
                        self.topInfoPill.isHidden = true
                        self.toastView.show("Không tìm thấy luồng P2P", duration: 3.0)
                        return
                    }
                    self.topInfoPill.setText("Đang nạp luồng (\(RqbitManager.shared.activeEngineDisplayName))…")
                    self.engine.load(streamURL, startSeconds: startSeconds)
                    self.window?.makeFirstResponder(self.videoView)
                    self.showHud()
                }
            }
        }

        if DebridService.shared.isConfigured {
            topInfoPill.setText("Đang kết nối \(DebridService.shared.provider.displayName)…")
            DebridService.shared.resolveDirectURL(infoHash: cleanHash, fileIdx: fileIdx) { [weak self] directURL in
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == gen else { return }
                    if let directURL {
                        self.isResolvingStream = false
                        self.topInfoPill.setText("CDN trực tiếp · Đang nạp…")
                        self.engine.load(directURL, startSeconds: startSeconds)
                        self.window?.makeFirstResponder(self.videoView)
                        self.showHud()
                    } else {
                        startRqbit()
                    }
                }
            }
        } else {
            startRqbit()
        }
    }

    private func playCatalogStream(
        stream: RankedStream,
        imdbId: String,
        mediaType: String,
        videoId: String,
        displayTitle: String,
        dub: Bool = false
    ) {
        var ids = ["id:" + videoId]
        if !stream.infoHash.isEmpty { ids.append("bt:" + stream.infoHash.lowercased()) }
        let startAt = stream.externalOnly == true ? nil : prepareResume(ids: ids)
        pendingOnlineSubPath = nil
        didAttachOnlineSubForCurrentFile = false
        didAutoResizeForCurrentFile = false
        pausedByCatalog = false
        currentCatalogTitle = displayTitle

        // Nguồn Việt phát trực tiếp (m3u8): mở thẳng, không qua rqbit P2P.
        if let direct = stream.directURL, stream.infoHash.isEmpty {
            catalogView.isHidden = true
            window?.title = displayTitle
            if stream.externalOnly == true {
                // Link nhúng (StreamC…) chỉ mở được bằng trình duyệt ngoài.
                if let url = URL(string: direct) { NSWorkspace.shared.open(url) }
                catalogView.isHidden = false
                return
            }
            // New load: invalidate any pending resolve and the outgoing file.
            loadGeneration &+= 1
            isResolvingStream = false
            isCurrentFileLoaded = false
            // Stream Việt đã có sub/lồng tiếng gắn sẵn → không chồng sub Anh.
            let vnSource = stream.viDub == true || stream.viSub == true || dub == true
            if !vnSource {
                let gen = loadGeneration
                CatalogService.shared.fetchBestEnglishSubtitle(
                    type: mediaType,
                    videoId: videoId,
                    releaseHint: stream.filename
                ) { [weak self] subPath in
                    guard let self, let subPath else { return }
                    DispatchQueue.main.async {
                        guard self.loadGeneration == gen else { return }
                        self.pendingOnlineSubPath = subPath
                        self.attachOnlineSubIfNeeded()
                    }
                }
            }
            engine.load(direct, startSeconds: startAt ?? 0)
            window?.makeFirstResponder(videoView)
            showHud()
            return
        }

        let subGeneration = loadGeneration &+ 1 // value resolveAndLoadTorrent assigns below
        let skipEnglishSub = stream.viDub == true || stream.viSub == true || (dub == true && stream.directURL != nil)
        if !skipEnglishSub {
            CatalogService.shared.fetchBestEnglishSubtitle(
                type: mediaType,
                videoId: videoId,
                releaseHint: stream.filename
            ) { [weak self] subPath in
                guard let self, let subPath else { return }
                DispatchQueue.main.async {
                    guard self.loadGeneration == subGeneration else { return }
                    self.pendingOnlineSubPath = subPath
                    self.attachOnlineSubIfNeeded()
                }
            }
        }

        let magnetURL = RqbitManager.shared.buildMagnet(
            infoHash: stream.infoHash,
            title: displayTitle,
            extraTrackers: stream.extraTrackers
        )
        MovistWelcomeCard.recordRecent(magnetURL)
        catalogView.reloadRecents()
        catalogView.isHidden = true
        window?.title = displayTitle
        resolveAndLoadTorrent(
            infoHash: stream.infoHash,
            fileIdx: stream.fileIdx,
            extraTrackers: stream.extraTrackers,
            displayTitle: displayTitle,
            startSeconds: startAt
        )
    }

    func toggleCatalog() {
        let st = engine.snapshotState()
        if catalogView.isHidden {
            saveResumePosition()
            if !st.isIdle && !st.isPaused {
                engine.togglePause()
                pausedByCatalog = true
            } else {
                pausedByCatalog = false
            }
            let title = currentCatalogTitle.isEmpty ? (window?.title ?? "Phim đang phát") : currentCatalogTitle
            catalogView.setResumeAvailable(!st.isIdle, title: title)
            catalogView.reloadRecents()
            catalogView.isHidden = false
            controlBar.isHidden = true
            topInfoPill.isHidden = true
            NSCursor.setHiddenUntilMouseMoves(false)
            catalogView.focus()
        } else if !st.isIdle {
            catalogView.isHidden = true
            if pausedByCatalog && engine.snapshotState().isPaused {
                engine.togglePause()
            }
            pausedByCatalog = false
            window?.makeFirstResponder(videoView)
            showHud()
        }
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
                self?.bilingualEngine.loadExternalSubtitleFile(url.path) { success in
                    guard success, let self else { return }
                    self.engine.addExternalSub(url.path)
                    self.toastView.show("Đã nạp phụ đề: \(url.lastPathComponent)")
                    let st = self.engine.snapshotState()
                    self.updateBilingualEngineState(state: st)
                }
            }
        }
    }

    func presentOpenURLDialog() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Mở link Magnet / Stremio / URL"
        alert.informativeText = "Paste link (magnet:?xt=... hoặc http://localhost:11470/...) để phát ngay bằng MovistX:"
        alert.addButton(withTitle: "Phát ngay")
        alert.addButton(withTitle: "Hủy")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           clip.hasPrefix("magnet:") || clip.hasPrefix("http://") || clip.hasPrefix("https://") || clip.hasPrefix("/") {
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
        let isBg = ProcessInfo.processInfo.arguments.contains("--bg") || ProcessInfo.processInfo.environment["MOVISTX_QA_BG"] == "1"
        guard !isBg, !didAutoResizeForCurrentFile,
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
        if isResolvingStream { return }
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
        catalogView.isHidden = true
        lastLookaheadFedKey = ""
        loggedBilingualSyncCount = 0
        isBilingualModeActive = false
        didAttachOnlineSubForCurrentFile = false
        stopBilingualSyncTimer()
        bilingualEngine.clearAll()
        bilingualSubOverlay.setLines(orig: "", trans: "", mode: BilingualSubMode.current)
        if currentCatalogTitle.isEmpty {
            window?.title = URL(string: target)?.lastPathComponent ?? "MovistX"
        }
        updateTopPillVisibility(state: engine.snapshotState())
    }

    func mpvDidLoadFile() {
        // A previous file can finish loading while the next one is still resolving
        isCurrentFileLoaded = !isResolvingStream
        if isCurrentFileLoaded {
            resumeIds = pendingResumeIds
            if let at = pendingResumeAt, at > 0 {
                toastView.show(String(format: "Xem tiếp từ %d:%02d", Int(at) / 60, Int(at) % 60), duration: 2.5)
            }
            pendingResumeAt = nil
        }
        let st = engine.snapshotState()
        resizeToVideoAspectIfNeeded(state: st)
        updateTopPillVisibility(state: st)
        controlBar.update(state: st, isFullScreen: window?.styleMask.contains(.fullScreen) == true)
        updateBilingualEngineState(state: st)
        attachOnlineSubIfNeeded()
        scheduleHudHide()
    }

    private func attachOnlineSubIfNeeded() {
        guard isCurrentFileLoaded, !didAttachOnlineSubForCurrentFile,
              let subPath = pendingOnlineSubPath else { return }
        let subTracks = engine.listTracks().filter { $0.type == "sub" }
        let hasTextSub = subTracks.contains { $0.isTextSubtitle }
        guard !hasTextSub else { return }
        didAttachOnlineSubForCurrentFile = true
        bilingualEngine.loadExternalSubtitleFile(subPath) { [weak self] success in
            guard success, let self else { return }
            self.engine.addExternalSub(subPath)
            self.updateBilingualEngineState(state: self.engine.snapshotState())
            self.toastView.show("Đã tự nạp phụ đề Anh → Song ngữ Việt")
        }
    }

    func mpvDidSeek() {
        if bilingualEngine.hasExternalCues {
            bilingualEngine.prefetchUpcoming(at: engine.interpolatedTimePos())
        } else {
            bilingualEngine.clearEmbeddedQueue()
        }
        lastLookaheadFedKey = ""
        syncBilingualOverlay(force: true)
    }

    func mpvDidEndFile(reason: Int, errorCode: Int, errorText: String?) {
        saveResumePosition()
        isCurrentFileLoaded = false
        let st = engine.snapshotState()
        lastLookaheadFedKey = ""
        isBilingualModeActive = false
        stopBilingualSyncTimer()
        bilingualEngine.clearAll()
        bilingualSubOverlay.setLines(orig: "", trans: "", mode: BilingualSubMode.current)

        if reason == 4 {
            catalogView.isHidden = false
            topInfoPill.isHidden = true
            toastView.show("Không phát được: \(errorText ?? "Lỗi \(errorCode)")", duration: 2.5)
        } else if st.isIdle {
            catalogView.setResumeAvailable(false, title: "")
            catalogView.isHidden = false
            topInfoPill.isHidden = true
        }
    }

    func mpvWillAutoRecoverStremio(resumeSeconds: Double) {
        catalogView.isHidden = true
        topInfoPill.setText("Đang khởi động lại luồng Stremio…")
        topInfoPill.isHidden = false
        topInfoPill.alphaValue = 1.0
        toastView.show("Stremio vừa tắt — đang tự bật server nhẹ và phát tiếp…", duration: 2.5)
    }

    func mpvPropertyChanged(name: String, state: MpvPlaybackState) {
        if name == "pause" || (name == "time-pos" && CFAbsoluteTimeGetCurrent() - lastResumeSaveCFA > 10) {
            saveResumePosition()
        }
        if name == "volume" { UserDefaults.standard.set(state.volume, forKey: "MovistXVolume") }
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
        if name == "pause" || name == "paused-for-cache" {
            syncBilingualOverlay(force: true)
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
                        lookaheadSec: Self.embeddedLookaheadSec
                    )
                }
            }
            syncBilingualOverlay(force: true)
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
                self?.syncBilingualOverlay(force: true)
            }
        }
        let active = computeBilingualActive(state: state)
        isBilingualModeActive = active
        if active {
            let lookahead = bilingualEngine.hasExternalCues ? 0.0 : Self.embeddedLookaheadSec
            engine.setBilingualOverlayMode(active: true, lookaheadSeconds: lookahead)
            startBilingualSyncTimer()
            syncBilingualOverlay(force: true)
        } else {
            engine.setBilingualOverlayMode(active: false, lookaheadSeconds: 0.0)
            stopBilingualSyncTimer()
            bilingualSubOverlay.setLines(orig: "", trans: "", mode: BilingualSubMode.current)
        }
    }

    private func startBilingualSyncTimer() {
        guard bilingualSyncTimer == nil else { return }
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            self?.syncBilingualOverlay(force: false)
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        bilingualSyncTimer = timer
    }

    private func stopBilingualSyncTimer() {
        bilingualSyncTimer?.invalidate()
        bilingualSyncTimer = nil
    }

    private func syncBilingualOverlay(force: Bool = false) {
        let mode = BilingualSubMode.current
        let st = engine.snapshotState()
        if !force && (st.isBuffering || st.isPaused) { return }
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
        bilingualEngine.loadExternalSubtitleFile(path) { [weak self] success in
            guard success, let self else { return }
            self.engine.addExternalSub(path)
            self.updateBilingualEngineState(state: self.engine.snapshotState())
            self.toastView.show("Đã nạp phụ đề: \(URL(fileURLWithPath: path).lastPathComponent)")
        }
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

    func controlBarDidOpenCatalog() {
        toggleCatalog()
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
                RqbitManager.shared.dropAllTorrents()
                self?.cancelPendingResolve()
                let mb = AppDelegate.clearStremioCache(notify: true)
                self?.toastView.show(mb > 0 ? String(format: "Đã dọn %.1f MB cache", mb) : "Đã dọn cache rqbit (0B)")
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

        // In the catalog, plain keys must not drive the hidden player.
        if !catalogView.isHidden && !mods.contains(.command) && event.keyCode != 53 { return false }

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
            if chars == "b" { toggleCatalog(); return true }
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
        saveResumePosition()
        hudHideTimer?.invalidate()
        stopBilingualSyncTimer()
        engine.shutdown()
    }
}
