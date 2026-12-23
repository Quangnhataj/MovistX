import Cocoa

protocol MovistControlBarDelegate: AnyObject {
    func controlBarDidTogglePlay()
    func controlBarDidSeekRelative(_ delta: Double)
    func controlBarDidSeekAbsolute(_ seconds: Double)
    func controlBarDidToggleMute()
    func controlBarDidChangeVolume(_ volume: Double)
    func controlBarDidOpenCatalog()
    func controlBarDidOpenURL()
    func controlBarDidOpenFile()
    func controlBarDidClickSubtitles(from sender: NSView)
    func controlBarDidClickSettings(from sender: NSView)
    func controlBarDidToggleFullscreen()
}

final class MovistControlBar: NSVisualEffectView {
    weak var delegate: MovistControlBarDelegate?

    private let elapsedLabel = NSTextField(labelWithString: "00:00")
    private let remainingLabel = NSTextField(labelWithString: "-00:00")
    private let seekSlider = SeekSlider()
    private let volumeSlider = NSSlider(value: 100, minValue: 0, maxValue: 150, target: nil, action: nil)

    private let playButton = NSButton()
    private let muteButton = NSButton()
    private let fsButton = NSButton()
    private let subButton = NSButton()
    private let gearButton = NSButton()

    private var isScrubbing = false
    private var currentDuration: Double = 0
    private var lastPlaySym = "pause.fill"
    private var lastMuteSym = "speaker.wave.2.fill"
    private var lastFsSym = "arrow.up.left.and.arrow.down.right"
    private var lastElapsedText = "00:00"
    private var lastRemainingText = "-00:00"
    private var lastSliderMax: Double = 1.0
    private var lastSliderVal: Double = 0.0
    private var lastVolumeVal: Double = 100.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor

        elapsedLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        elapsedLabel.textColor = NSColor(white: 0.9, alpha: 1.0)
        elapsedLabel.alignment = .right
        elapsedLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true

        remainingLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        remainingLabel.textColor = NSColor(white: 0.72, alpha: 1.0)
        remainingLabel.alignment = .left
        remainingLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true

        seekSlider.minValue = 0
        seekSlider.maxValue = 1
        seekSlider.doubleValue = 0
        seekSlider.isContinuous = true
        seekSlider.onScrubStart = { [weak self] in
            self?.isScrubbing = true
        }
        seekSlider.onScrubEnd = { [weak self] val in
            guard let self else { return }
            self.isScrubbing = false
            self.delegate?.controlBarDidSeekAbsolute(val)
        }
        seekSlider.target = self
        seekSlider.action = #selector(seekSliderMoved(_:))

        let topRow = NSStackView(views: [elapsedLabel, seekSlider, remainingLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 10

        let catalogBtn = makeIconButton(symbol: "square.grid.2x2", tooltip: "Kho phim (Cmd+B)", action: #selector(catalogTapped))
        let urlBtn = makeIconButton(symbol: "link", tooltip: "Dán link Magnet / URL (Cmd+U)", action: #selector(urlTapped))
        let fileBtn = makeIconButton(symbol: "folder", tooltip: "Mở file phim (Cmd+O)", action: #selector(fileTapped))
        let leftStack = NSStackView(views: [catalogBtn, urlBtn, fileBtn])
        leftStack.spacing = 4

        let backBtn = makeIconButton(symbol: "gobackward.10", tooltip: "Tua lùi 10s (←)", action: #selector(backTapped))
        playButton.bezelStyle = .regularSquare
        playButton.isBordered = false
        playButton.contentTintColor = .white
        playButton.target = self
        playButton.action = #selector(playTapped)
        setButtonImage(playButton, symbol: "pause.fill", size: 17)
        playButton.widthAnchor.constraint(equalToConstant: 32).isActive = true
        playButton.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let fwdBtn = makeIconButton(symbol: "goforward.10", tooltip: "Tua tới 10s (→)", action: #selector(fwdTapped))
        let centerStack = NSStackView(views: [backBtn, playButton, fwdBtn])
        centerStack.spacing = 8

        muteButton.bezelStyle = .regularSquare
        muteButton.isBordered = false
        muteButton.contentTintColor = NSColor(white: 0.9, alpha: 1.0)
        muteButton.target = self
        muteButton.action = #selector(muteTapped)
        setButtonImage(muteButton, symbol: "speaker.wave.2.fill", size: 13)
        muteButton.widthAnchor.constraint(equalToConstant: 24).isActive = true

        volumeSlider.controlSize = .small
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeMoved(_:))
        volumeSlider.widthAnchor.constraint(equalToConstant: 72).isActive = true

        configureRightIconButton(subButton, symbol: "captions.bubble", tooltip: "Phụ đề & Song ngữ", action: #selector(subTapped))
        configureRightIconButton(gearButton, symbol: "gearshape", tooltip: "Âm thanh, Tốc độ & Dọn cache", action: #selector(gearTapped))
        configureRightIconButton(fsButton, symbol: "arrow.up.left.and.arrow.down.right", tooltip: "Toàn màn hình (Enter / F)", action: #selector(fsTapped))

        let rightStack = NSStackView(views: [muteButton, volumeSlider, subButton, gearButton, fsButton])
        rightStack.spacing = 6
        rightStack.alignment = .centerY

        let bottomRow = NSView()
        bottomRow.translatesAutoresizingMaskIntoConstraints = false
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        centerStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        bottomRow.addSubview(leftStack)
        bottomRow.addSubview(centerStack)
        bottomRow.addSubview(rightStack)

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: bottomRow.leadingAnchor),
            leftStack.centerYAnchor.constraint(equalTo: bottomRow.centerYAnchor),
            centerStack.centerXAnchor.constraint(equalTo: bottomRow.centerXAnchor),
            centerStack.centerYAnchor.constraint(equalTo: bottomRow.centerYAnchor),
            rightStack.trailingAnchor.constraint(equalTo: bottomRow.trailingAnchor),
            rightStack.centerYAnchor.constraint(equalTo: bottomRow.centerYAnchor),
            bottomRow.heightAnchor.constraint(equalToConstant: 28)
        ])

        let root = NSStackView(views: [topRow, bottomRow])
        root.orientation = .vertical
        root.spacing = 6
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
    }

    private func makeIconButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let btn = NSButton()
        configureRightIconButton(btn, symbol: symbol, tooltip: tooltip, action: action)
        return btn
    }

    private func configureRightIconButton(_ btn: NSButton, symbol: String, tooltip: String, action: Selector) {
        btn.bezelStyle = .regularSquare
        btn.isBordered = false
        btn.contentTintColor = NSColor(white: 0.92, alpha: 1.0)
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
        setButtonImage(btn, symbol: symbol, size: 14)
        btn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    private func setButtonImage(_ btn: NSButton, symbol: String, size: CGFloat) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    func update(state: MpvPlaybackState, isFullScreen: Bool) {
        currentDuration = max(0, state.duration)
        let targetMax = max(1, currentDuration)
        if abs(lastSliderMax - targetMax) > 0.001 {
            lastSliderMax = targetMax
            seekSlider.maxValue = targetMax
        }
        let clampedTime = min(max(0, state.timePos), targetMax)
        if !isScrubbing && (abs(lastSliderVal - clampedTime) > 0.2 || (clampedTime == 0 && lastSliderVal != 0)) {
            lastSliderVal = clampedTime
            seekSlider.doubleValue = clampedTime
        }
        let shownTime = isScrubbing ? seekSlider.doubleValue : state.timePos
        let elapsedText = Self.formatTime(shownTime)
        if elapsedText != lastElapsedText {
            lastElapsedText = elapsedText
            elapsedLabel.stringValue = elapsedText
        }
        let rem = max(0, currentDuration - shownTime)
        let remText = "-" + Self.formatTime(rem)
        if remText != lastRemainingText {
            lastRemainingText = remText
            remainingLabel.stringValue = remText
        }

        let playSym = state.isPaused ? "play.fill" : "pause.fill"
        if playSym != lastPlaySym {
            lastPlaySym = playSym
            setButtonImage(playButton, symbol: playSym, size: 17)
        }
        let muteSym = (state.isMuted || state.volume <= 0.5) ? "speaker.slash.fill" : "speaker.wave.2.fill"
        if muteSym != lastMuteSym {
            lastMuteSym = muteSym
            setButtonImage(muteButton, symbol: muteSym, size: 13)
        }
        if abs(lastVolumeVal - state.volume) > 0.1 {
            lastVolumeVal = state.volume
            volumeSlider.doubleValue = state.volume
        }
        let fsSym = isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        if fsSym != lastFsSym {
            lastFsSym = fsSym
            setButtonImage(fsButton, symbol: fsSym, size: 13)
        }
    }

    static func formatTime(_ sec: Double) -> String {
        guard sec.isFinite && sec >= 0 else { return "00:00" }
        let total = Int(sec)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    @objc private func seekSliderMoved(_ sender: NSSlider) {
        let val = sender.doubleValue
        elapsedLabel.stringValue = Self.formatTime(val)
        remainingLabel.stringValue = "-" + Self.formatTime(max(0, currentDuration - val))
    }

    @objc private func playTapped() { delegate?.controlBarDidTogglePlay() }
    @objc private func backTapped() { delegate?.controlBarDidSeekRelative(-10) }
    @objc private func fwdTapped() { delegate?.controlBarDidSeekRelative(10) }
    @objc private func muteTapped() { delegate?.controlBarDidToggleMute() }
    @objc private func volumeMoved(_ sender: NSSlider) { delegate?.controlBarDidChangeVolume(sender.doubleValue) }
    @objc private func catalogTapped() { delegate?.controlBarDidOpenCatalog() }
    @objc private func urlTapped() { delegate?.controlBarDidOpenURL() }
    @objc private func fileTapped() { delegate?.controlBarDidOpenFile() }
    @objc private func subTapped() { delegate?.controlBarDidClickSubtitles(from: subButton) }
    @objc private func gearTapped() { delegate?.controlBarDidClickSettings(from: gearButton) }
    @objc private func fsTapped() { delegate?.controlBarDidToggleFullscreen() }
}

final class SeekSlider: NSSlider {
    var onScrubStart: (() -> Void)?
    var onScrubEnd: ((Double) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onScrubStart?()
        super.mouseDown(with: event)
        onScrubEnd?(doubleValue)
    }
}

final class MovistWelcomeCard: NSVisualEffectView {
    let urlField = NSTextField()
    private let recentStack = NSStackView()
    private let recentHeader = NSTextField(labelWithString: "Mở gần đây:")
    var onPlayURL: ((String) -> Void)?
    var onOpenFile: (() -> Void)?
    var onCleanCache: (() -> Void)?

    static let recentKey = "MovistXRecentTargets"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor

        let titleLbl = NSTextField(labelWithString: "MovistX")
        titleLbl.font = NSFont.systemFont(ofSize: 24, weight: .bold)
        titleLbl.textColor = .white

        let subLbl = NSTextField(labelWithString: "Giao diện Movist · Lõi IINA VideoToolbox 4K · Tự dọn cache Stremio")
        subLbl.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        subLbl.textColor = NSColor(white: 0.72, alpha: 1.0)

        urlField.placeholderString = "Paste link Stremio (http://localhost:11470/...) hoặc kéo thả file phim vào đây"
        urlField.font = NSFont.systemFont(ofSize: 13)
        urlField.focusRingType = .exterior
        urlField.bezelStyle = .roundedBezel
        urlField.target = self
        urlField.action = #selector(playTapped)
        urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 460).isActive = true

        let playBtn = NSButton(title: "Phát ngay", target: self, action: #selector(playTapped))
        playBtn.bezelStyle = .rounded
        playBtn.keyEquivalent = "\r"

        let fileBtn = NSButton(title: "Mở file…", target: self, action: #selector(openFileTapped))
        fileBtn.bezelStyle = .rounded

        let cleanBtn = NSButton(title: "Dọn cache Stremio", target: self, action: #selector(cleanTapped))
        cleanBtn.bezelStyle = .rounded

        let btnRow = NSStackView(views: [playBtn, fileBtn, NSView(), cleanBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8

        recentHeader.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        recentHeader.textColor = NSColor(white: 0.65, alpha: 1.0)
        recentStack.orientation = .vertical
        recentStack.alignment = .leading
        recentStack.spacing = 4

        let stack = NSStackView(views: [titleLbl, subLbl, urlField, btnRow, recentHeader, recentStack])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            urlField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            recentStack.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        reloadRecents()
    }

    static func recordRecent(_ target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        list.removeAll { $0 == trimmed }
        list.insert(trimmed, at: 0)
        if list.count > 5 { list = Array(list.prefix(5)) }
        UserDefaults.standard.set(list, forKey: recentKey)
    }

    func reloadRecents() {
        recentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let list = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        recentHeader.isHidden = list.isEmpty
        recentStack.isHidden = list.isEmpty
        for item in list {
            let label = item.hasPrefix("http") ? item : URL(fileURLWithPath: item).lastPathComponent
            let short = label.count > 64 ? String(label.prefix(61)) + "…" : label
            let btn = NSButton(title: "▶  " + short, target: self, action: #selector(recentTapped(_:)))
            btn.bezelStyle = .recessed
            btn.isBordered = false
            btn.contentTintColor = NSColor(white: 0.85, alpha: 1.0)
            btn.font = NSFont.systemFont(ofSize: 11.5)
            btn.alignment = .left
            btn.toolTip = item
            recentStack.addArrangedSubview(btn)
        }
    }

    func prefillFromClipboardIfNeeded() {
        guard urlField.stringValue.isEmpty else { return }
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if clip.hasPrefix("http://") || clip.hasPrefix("https://") || clip.hasPrefix("/") {
                urlField.stringValue = clip
            }
        }
    }

    @objc private func playTapped() {
        let text = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onPlayURL?(text)
    }

    @objc private func recentTapped(_ sender: NSButton) {
        if let target = sender.toolTip, !target.isEmpty {
            urlField.stringValue = target
            onPlayURL?(target)
        }
    }

    @objc private func openFileTapped() { onOpenFile?() }
    @objc private func cleanTapped() { onCleanCache?() }
}

final class MovistTopInfoPill: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private var lastText: String = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.12).cgColor

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor(white: 0.92, alpha: 1.0)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 184),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setText(_ text: String) {
        guard text != lastText else { return }
        lastText = text
        label.stringValue = text
    }
}

final class MovistToastView: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor
        alphaValue = 0
        isHidden = true

        label.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(_ text: String, duration: TimeInterval = 1.1) {
        hideWork?.cancel()
        label.stringValue = text
        isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            animator().alphaValue = 1.0
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self.animator().alphaValue = 0.0
            }, completionHandler: {
                if self.alphaValue == 0 { self.isHidden = true }
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}

final class BilingualSubOverlay: NSView {
    private let stack = NSStackView()
    private let origLabel = NSTextField(wrappingLabelWithString: "")
    private let transLabel = NSTextField(wrappingLabelWithString: "")

    private var currentOrig = ""
    private var currentTrans = ""
    private var currentMode: BilingualSubMode = .bilingual
    private var currentScale: Double = 1.0
    private var lastSuperviewWidth: CGFloat = 0

    weak var centerXConstraint: NSLayoutConstraint?
    weak var bottomConstraint: NSLayoutConstraint?

    private static let offsetXKey = "MovistXBilingualSubOffsetX"
    private static let offsetYKey = "MovistXBilingualSubOffsetY"
    static let defaultBottomOffset: CGFloat = -26

    private(set) var offsetX: CGFloat = CGFloat(UserDefaults.standard.double(forKey: offsetXKey))
    private(set) var bottomOffset: CGFloat = {
        if UserDefaults.standard.object(forKey: offsetYKey) != nil {
            return CGFloat(UserDefaults.standard.double(forKey: offsetYKey))
        }
        return defaultBottomOffset
    }()

    private var dragStartPoint: NSPoint?
    private var dragStartOffsetX: CGFloat = 0
    private var dragStartBottomOffset: CGFloat = defaultBottomOffset
    private var isDraggingMoved = false
    private var isAvoidingHud = false

    var effectiveBottomOffset: CGFloat {
        (isAvoidingHud && bottomOffset > -118) ? -118 : bottomOffset
    }

    func setHudAvoidance(_ active: Bool) {
        if isAvoidingHud == active { return }
        isAvoidingHud = active
        guard dragStartPoint == nil else { return }
        bottomConstraint?.constant = effectiveBottomOffset
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true

        for lbl in [origLabel, transLabel] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.isBezeled = false
            lbl.drawsBackground = false
            lbl.alignment = .center
            lbl.lineBreakMode = .byWordWrapping
            lbl.maximumNumberOfLines = 3
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.wantsLayer = true
            lbl.layer?.masksToBounds = false
            lbl.layer?.shadowColor = NSColor.black.cgColor
            lbl.layer?.shadowOpacity = 0.92
            lbl.layer?.shadowRadius = 7.0
            lbl.layer?.shadowOffset = CGSize(width: 0, height: -1.0)
        }

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(origLabel)
        stack.addArrangedSubview(transLabel)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        let targetWidth = max(240, min(940, (superview?.bounds.width ?? 1060) * 0.86))
        if abs(origLabel.preferredMaxLayoutWidth - targetWidth) > 2 {
            origLabel.preferredMaxLayoutWidth = targetWidth
            transLabel.preferredMaxLayoutWidth = targetWidth
        }
        let sw = superview?.bounds.width ?? 1060
        if abs(sw - lastSuperviewWidth) > 24 && (!currentOrig.isEmpty || !currentTrans.isEmpty) {
            lastSuperviewWidth = sw
            renderAttributedLines()
        }
        super.layout()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, (!currentOrig.isEmpty || !currentTrans.isEmpty) else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func resetCursorRects() {
        if !isHidden && (!currentOrig.isEmpty || !currentTrans.isEmpty) {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    func setLines(orig: String, trans: String, mode: BilingualSubMode) {
        let cleanOrig = orig.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTrans = trans.trimmingCharacters(in: .whitespacesAndNewlines)
        let showOrig = (mode == .bilingual || mode == .origOnly) && !cleanOrig.isEmpty
        let showTrans = (mode == .bilingual || mode == .transOnly) && !cleanTrans.isEmpty

        if !showOrig && !showTrans {
            if !isHidden || !currentOrig.isEmpty || !currentTrans.isEmpty {
                currentOrig = ""
                currentTrans = ""
                currentMode = mode
                origLabel.attributedStringValue = NSAttributedString(string: "")
                transLabel.attributedStringValue = NSAttributedString(string: "")
                origLabel.isHidden = true
                transLabel.isHidden = true
                isHidden = true
            }
            return
        }

        if cleanOrig == currentOrig && cleanTrans == currentTrans && mode == currentMode && !isHidden {
            return
        }
        currentOrig = cleanOrig
        currentTrans = cleanTrans
        currentMode = mode
        origLabel.isHidden = !showOrig
        transLabel.isHidden = !showTrans
        renderAttributedLines()
        isHidden = false
        window?.invalidateCursorRects(for: self)
    }

    func setText(_ text: String) {
        setLines(orig: "", trans: text, mode: .transOnly)
    }

    func updateScale(_ scale: Double) {
        let clamped = max(0.5, min(2.5, scale))
        if abs(clamped - currentScale) < 0.02 { return }
        currentScale = clamped
        if !isHidden && (!currentOrig.isEmpty || !currentTrans.isEmpty) {
            renderAttributedLines()
        }
    }

    private func renderAttributedLines() {
        let winWidth = superview?.bounds.width ?? 1060
        let winFactor = max(0.84, min(1.48, Double(winWidth) / 1060.0))

        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0.0, alpha: 0.96)
        shadow.shadowBlurRadius = 3.0
        shadow.shadowOffset = NSSize(width: 0, height: -1.0)

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        para.lineSpacing = 2.0

        if !origLabel.isHidden && !currentOrig.isEmpty {
            let enSize = CGFloat(max(16.0, min(48.0, 24.0 * currentScale * winFactor)))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: enSize, weight: .semibold),
                .foregroundColor: NSColor(white: 1.0, alpha: 1.0),
                .shadow: shadow,
                .paragraphStyle: para
            ]
            origLabel.attributedStringValue = NSAttributedString(string: currentOrig, attributes: attrs)
        }

        if !transLabel.isHidden && !currentTrans.isEmpty {
            let viSize = CGFloat(max(14.0, min(44.0, 21.5 * currentScale * winFactor)))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: viSize, weight: .medium),
                .foregroundColor: NSColor(white: 0.99, alpha: 1.0),
                .shadow: shadow,
                .paragraphStyle: para
            ]
            transLabel.attributedStringValue = NSAttributedString(string: currentTrans, attributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            offsetX = 0
            bottomOffset = Self.defaultBottomOffset
            centerXConstraint?.constant = 0
            bottomConstraint?.constant = effectiveBottomOffset
            UserDefaults.standard.set(0.0, forKey: Self.offsetXKey)
            UserDefaults.standard.set(Double(Self.defaultBottomOffset), forKey: Self.offsetYKey)
            return
        }
        guard let superview else { return }
        dragStartPoint = superview.convert(event.locationInWindow, from: nil)
        dragStartOffsetX = offsetX
        dragStartBottomOffset = effectiveBottomOffset
        isDraggingMoved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview, let start = dragStartPoint else { return }
        let cur = superview.convert(event.locationInWindow, from: nil)
        let dx = cur.x - start.x
        let dy = cur.y - start.y
        if !isDraggingMoved {
            if hypot(dx, dy) < 5.0 { return }
            isDraggingMoved = true
            isAvoidingHud = false
            NSCursor.closedHand.push()
        }
        let maxX = max(120, superview.bounds.width * 0.44)
        let minBottom = -max(120, superview.bounds.height - 64)
        offsetX = min(maxX, max(-maxX, dragStartOffsetX + dx))
        bottomOffset = min(-8, max(minBottom, dragStartBottomOffset - dy))
        centerXConstraint?.constant = offsetX
        bottomConstraint?.constant = bottomOffset
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingMoved {
            NSCursor.pop()
            UserDefaults.standard.set(Double(offsetX), forKey: Self.offsetXKey)
            UserDefaults.standard.set(Double(bottomOffset), forKey: Self.offsetYKey)
        }
        dragStartPoint = nil
        isDraggingMoved = false
    }
}

final class MovistPanelViewController: NSViewController {
    private let engine: MpvEngine
    private let initialTab: Int
    private let onToggleOnTop: (Bool) -> Void
    private let onOpenSubFile: () -> Void
    private let onCleanNow: () -> Void
    private let onAutoTranslateChanged: (() -> Void)?

    private let segControl = NSSegmentedControl(labels: ["Video", "Âm thanh", "Phụ đề", "Mạng"], trackingMode: .selectOne, target: nil, action: nil)
    private let tabContainer = NSView()
    private let videoPage = NSView()
    private let audioPage = NSView()
    private let subPage = NSView()
    private let netPage = NSView()

    // Shared footer
    private let hwStatusLabel = NSTextField(labelWithString: "—")
    private let autoCleanCheckbox = NSButton(checkboxWithTitle: "Tự dọn cache torrent khi thoát", target: nil, action: nil)

    // Video tab controls
    private let hwdecPopup = NSPopUpButton()
    private let hdrCheckbox = NSButton(checkboxWithTitle: "HDR Tone Mapping (Hable)", target: nil, action: nil)
    private let aspectPopup = NSPopUpButton()
    private let rotateSeg = NSSegmentedControl(labels: ["0°", "90°", "180°", "270°"], trackingMode: .selectOne, target: nil, action: nil)
    private let brightSlider = NSSlider(value: 0, minValue: -50, maxValue: 50, target: nil, action: nil)
    private let contrastSlider = NSSlider(value: 0, minValue: -50, maxValue: 50, target: nil, action: nil)
    private let satSlider = NSSlider(value: 0, minValue: -50, maxValue: 50, target: nil, action: nil)
    private let onTopCheckbox = NSButton(checkboxWithTitle: "Luôn nổi trên cùng (Cmd+T)", target: nil, action: nil)

    // Audio tab controls
    private let audioPopup = NSPopUpButton()
    private let audioDelayLabel = NSTextField(labelWithString: "0.0s")
    private let speedLabel = NSTextField(labelWithString: "1.00×")

    // Subtitle tab controls
    private let subVisCheckbox = NSButton(checkboxWithTitle: "Hiện phụ đề (Cmd+Ctrl+V)", target: nil, action: nil)
    private let autoTransCheckbox = NSButton(checkboxWithTitle: "Tự dịch phụ đề Anh → Việt (Song ngữ)", target: nil, action: nil)
    private let bilingualModePopup = NSPopUpButton()
    private let bilingualSyncLabel = NSTextField(labelWithString: "+0.3s")
    private let pgsHintLabel = NSTextField(wrappingLabelWithString: "Phụ đề hiện tại là ảnh bitmap (PGS) — chọn phụ đề SRT/ASS để dịch song ngữ.")
    private let primarySubPopup = NSPopUpButton()
    private let secondarySubPopup = NSPopUpButton()
    private let subScaleLabel = NSTextField(labelWithString: "100%")
    private let subPosLabel = NSTextField(labelWithString: "96")
    private let subDelayLabel = NSTextField(labelWithString: "0.0s")

    // Network / Debrid tab controls
    private let debridPopup = NSPopUpButton()
    private let debridKeyField = NSTextField()
    private let debridStatusLabel = NSTextField(wrappingLabelWithString: "")

    static let autoCleanKey = "MovistXAutoCleanStremioCache"
    static let autoTranslateKey = "MovistXAutoTranslateVi"

    init(
        engine: MpvEngine,
        initialTab: Int,
        isOnTop: Bool,
        onToggleOnTop: @escaping (Bool) -> Void,
        onOpenSubFile: @escaping () -> Void,
        onCleanNow: @escaping () -> Void,
        onAutoTranslateChanged: (() -> Void)? = nil
    ) {
        self.engine = engine
        self.initialTab = initialTab
        self.onToggleOnTop = onToggleOnTop
        self.onOpenSubFile = onOpenSubFile
        self.onCleanNow = onCleanNow
        self.onAutoTranslateChanged = onAutoTranslateChanged
        super.init(nibName: nil, bundle: nil)
        onTopCheckbox.state = isOnTop ? .on : .off
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 504))
        view = root

        segControl.segmentStyle = .texturedRounded
        segControl.selectedSegment = max(0, min(3, initialTab))
        segControl.target = self
        segControl.action = #selector(tabChanged)

        buildVideoPage()
        buildAudioPage()
        buildSubPage()
        buildNetPage()

        tabContainer.translatesAutoresizingMaskIntoConstraints = false
        for p in [videoPage, audioPage, subPage, netPage] {
            p.translatesAutoresizingMaskIntoConstraints = false
            tabContainer.addSubview(p)
            NSLayoutConstraint.activate([
                p.topAnchor.constraint(equalTo: tabContainer.topAnchor),
                p.bottomAnchor.constraint(equalTo: tabContainer.bottomAnchor),
                p.leadingAnchor.constraint(equalTo: tabContainer.leadingAnchor),
                p.trailingAnchor.constraint(equalTo: tabContainer.trailingAnchor)
            ])
        }

        let sep = NSBox()
        sep.boxType = .separator

        hwStatusLabel.font = NSFont.systemFont(ofSize: 11)
        hwStatusLabel.textColor = NSColor(white: 0.72, alpha: 1.0)

        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.autoCleanKey) == nil {
            defaults.set(true, forKey: Self.autoCleanKey)
        }
        autoCleanCheckbox.state = defaults.bool(forKey: Self.autoCleanKey) ? .on : .off
        autoCleanCheckbox.target = self
        autoCleanCheckbox.action = #selector(autoCleanTapped)

        let cleanNowBtn = NSButton(title: "Dọn cache / RAM ngay", target: self, action: #selector(cleanNowTapped))
        cleanNowBtn.bezelStyle = .rounded

        let rootStack = NSStackView(views: [segControl, tabContainer, sep, hwStatusLabel, autoCleanCheckbox, cleanNowBtn])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            rootStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            rootStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            rootStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            segControl.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            tabContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            cleanNowBtn.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])

        selectTab(segControl.selectedSegment)
        refresh()
    }

    private func buildVideoPage() {
        hwdecPopup.addItem(withTitle: "Auto (VideoToolbox)")
        hwdecPopup.lastItem?.representedObject = "auto"
        hwdecPopup.addItem(withTitle: "VideoToolbox Copy")
        hwdecPopup.lastItem?.representedObject = "auto-copy"
        hwdecPopup.addItem(withTitle: "Software (CPU)")
        hwdecPopup.lastItem?.representedObject = "no"
        hwdecPopup.target = self
        hwdecPopup.action = #selector(hwdecChanged)

        hdrCheckbox.target = self
        hdrCheckbox.action = #selector(hdrTapped)

        for (title, val) in [("Mặc định", "-1"), ("16:9", "16:9"), ("16:10", "16:10"), ("21:9", "21:9"), ("4:3", "4:3")] {
            aspectPopup.addItem(withTitle: title)
            aspectPopup.lastItem?.representedObject = val
        }
        aspectPopup.target = self
        aspectPopup.action = #selector(aspectChanged)

        rotateSeg.target = self
        rotateSeg.action = #selector(rotateChanged)

        for s in [brightSlider, contrastSlider, satSlider] {
            s.isContinuous = true
            s.target = self
            s.action = #selector(eqChanged)
            s.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        }
        let resetEqBtn = NSButton(title: "Reset màu", target: self, action: #selector(resetEqTapped))
        resetEqBtn.bezelStyle = .rounded

        onTopCheckbox.target = self
        onTopCheckbox.action = #selector(onTopTapped)

        let stack = NSStackView(views: [
            makeLabeledRow("Giải mã:", hwdecPopup),
            hdrCheckbox,
            makeLabeledRow("Tỷ lệ:", aspectPopup),
            makeLabeledRow("Xoay hình:", rotateSeg),
            makeLabeledRow("Độ sáng:", brightSlider),
            makeLabeledRow("Tương phản:", contrastSlider),
            makeLabeledRow("Bão hòa:", satSlider),
            makeRow([onTopCheckbox, NSView(), resetEqBtn])
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        embedStack(stack, in: videoPage)
    }

    private func buildAudioPage() {
        audioPopup.target = self
        audioPopup.action = #selector(audioChanged)

        let adMinus = NSButton(title: "-0.1s", target: self, action: #selector(aDelayDown))
        let adReset = NSButton(title: "0", target: self, action: #selector(aDelayReset))
        let adPlus = NSButton(title: "+0.1s", target: self, action: #selector(aDelayUp))
        audioDelayLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let aDelayRow = NSStackView(views: [NSTextField(labelWithString: "Độ trễ:"), adMinus, audioDelayLabel, adPlus, adReset])
        aDelayRow.spacing = 6

        speedLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        let speeds: [(String, Double)] = [("0.5×", 0.5), ("0.75×", 0.75), ("1.0×", 1.0), ("1.25×", 1.25), ("1.5×", 1.5), ("2.0×", 2.0)]
        let speedBtns: [NSButton] = speeds.map { title, val in
            let b = NSButton(title: title, target: self, action: #selector(speedTapped(_:)))
            b.tag = Int((val * 100).rounded())
            b.bezelStyle = .rounded
            return b
        }
        let speedHeader = NSStackView(views: [NSTextField(labelWithString: "Tốc độ phát:"), speedLabel])
        speedHeader.spacing = 6
        let speedRow = NSStackView(views: speedBtns)
        speedRow.spacing = 4

        let stack = NSStackView(views: [
            makeLabeledRow("Kênh tiếng:", audioPopup),
            aDelayRow,
            speedHeader,
            speedRow
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        embedStack(stack, in: audioPage)
    }

    private func buildSubPage() {
        subVisCheckbox.target = self
        subVisCheckbox.action = #selector(toggleSubVis)

        primarySubPopup.target = self
        primarySubPopup.action = #selector(primarySubChanged)
        secondarySubPopup.target = self
        secondarySubPopup.action = #selector(secondarySubChanged)

        let sizeMinus = NSButton(title: "A-", target: self, action: #selector(sizeDown))
        let sizeReset = NSButton(title: "100%", target: self, action: #selector(sizeReset))
        let sizePlus = NSButton(title: "A+", target: self, action: #selector(sizeUp))
        subScaleLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let sizeRow = NSStackView(views: [NSTextField(labelWithString: "Cỡ chữ:"), sizeMinus, subScaleLabel, sizePlus, sizeReset])
        sizeRow.spacing = 6

        let posUp = NSButton(title: "Lên", target: self, action: #selector(posUp))
        let posReset = NSButton(title: "96", target: self, action: #selector(posReset))
        let posDown = NSButton(title: "Xuống", target: self, action: #selector(posDown))
        subPosLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let posRow = NSStackView(views: [NSTextField(labelWithString: "Vị trí:"), posUp, subPosLabel, posDown, posReset])
        posRow.spacing = 6

        let dMinus = NSButton(title: "-0.1s", target: self, action: #selector(delayDown))
        let dReset = NSButton(title: "0", target: self, action: #selector(delayReset))
        let dPlus = NSButton(title: "+0.1s", target: self, action: #selector(delayUp))
        subDelayLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let delayRow = NSStackView(views: [NSTextField(labelWithString: "Độ trễ:"), dMinus, subDelayLabel, dPlus, dReset])
        delayRow.spacing = 6

        let addBtn = NSButton(title: "Thêm file phụ đề (.srt / .ass)…", target: self, action: #selector(addSubTapped))
        addBtn.bezelStyle = .rounded

        autoTransCheckbox.target = self
        autoTransCheckbox.action = #selector(autoTransTapped)

        bilingualModePopup.removeAllItems()
        for m in BilingualSubMode.allCases {
            bilingualModePopup.addItem(withTitle: m.displayTitle)
            bilingualModePopup.lastItem?.representedObject = m.rawValue
        }
        bilingualModePopup.target = self
        bilingualModePopup.action = #selector(bilingualModeChanged)

        let bsMinus = NSButton(title: "-0.1s", target: self, action: #selector(biSyncDown))
        let bsReset = NSButton(title: "0.3s", target: self, action: #selector(biSyncReset))
        let bsPlus = NSButton(title: "+0.1s", target: self, action: #selector(biSyncUp))
        bilingualSyncLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let biSyncRow = NSStackView(views: [NSTextField(labelWithString: "Đồng bộ:"), bsMinus, bilingualSyncLabel, bsPlus, bsReset])
        biSyncRow.spacing = 6

        pgsHintLabel.font = NSFont.systemFont(ofSize: 11)
        pgsHintLabel.textColor = .secondaryLabelColor
        pgsHintLabel.isHidden = true

        let stack = NSStackView(views: [
            subVisCheckbox,
            makeLabeledRow("Phụ đề chính:", primarySubPopup),
            makeLabeledRow("Phụ đề phụ:", secondarySubPopup),
            autoTransCheckbox,
            makeLabeledRow("Chế độ:", bilingualModePopup),
            biSyncRow,
            pgsHintLabel,
            sizeRow,
            posRow,
            delayRow,
            addBtn
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        embedStack(stack, in: subPage)
        addBtn.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func buildNetPage() {
        let engineHeader = NSTextField(wrappingLabelWithString: "Lõi P2P: libtorrent 2.1 C++ LT3 (arm64 · prefetch Head+Cues · dự phòng rqbit 9.1 · 0B SSD)")
        engineHeader.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        engineHeader.textColor = NSColor(white: 0.85, alpha: 1.0)

        let tierNote = NSTextField(wrappingLabelWithString: "Tùy chọn CDN (TorBox / Real-Debrid): có key sẽ phát HTTPS trực tiếp (<1s lên hình, tua tức thì); bỏ trống vẫn xem P2P miễn phí.")
        tierNote.font = NSFont.systemFont(ofSize: 11)
        tierNote.textColor = .secondaryLabelColor

        debridPopup.removeAllItems()
        for p in DebridProvider.allCases {
            debridPopup.addItem(withTitle: p.displayName)
            debridPopup.lastItem?.representedObject = p.rawValue
        }

        debridKeyField.placeholderString = "Dán API Key TorBox / Real-Debrid (tùy chọn)"
        debridKeyField.font = NSFont.systemFont(ofSize: 12)
        debridKeyField.bezelStyle = .roundedBezel

        let saveBtn = NSButton(title: "Lưu cấu hình Mạng", target: self, action: #selector(saveDebridTapped))
        saveBtn.bezelStyle = .rounded

        let clearBtn = NSButton(title: "Xóa Key", target: self, action: #selector(clearDebridTapped))
        clearBtn.bezelStyle = .rounded

        debridStatusLabel.font = NSFont.systemFont(ofSize: 11)
        debridStatusLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [
            engineHeader,
            tierNote,
            makeLabeledRow("Nguồn phát:", debridPopup),
            debridKeyField,
            makeRow([saveBtn, clearBtn]),
            debridStatusLabel
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        embedStack(stack, in: netPage)
        debridKeyField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func embedStack(_ stack: NSStackView, in host: NSView) {
        stack.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: host.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor)
        ])
    }

    private func makeLabeledRow(_ title: String, _ control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12)
        label.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [label, control])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    private func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    func selectTab(_ index: Int) {
        segControl.selectedSegment = index
        videoPage.isHidden = index != 0
        audioPage.isHidden = index != 1
        subPage.isHidden = index != 2
        netPage.isHidden = index != 3
    }

    func refresh() {
        let st = engine.snapshotState()

        // Footer live decode badge
        let hw = st.hwdecCurrent.isEmpty || st.hwdecCurrent == "no" ? "Software" : st.hwdecCurrent
        let codec = st.videoCodec.isEmpty ? "—" : st.videoCodec.uppercased()
        let res = (st.videoWidth > 0 && st.videoHeight > 0) ? "\(st.videoWidth)×\(st.videoHeight)" : "—"
        hwStatusLabel.stringValue = "Giải mã: \(hw) · \(codec) · \(res)"

        // Video tab
        if let idx = hwdecPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == st.hwdecPref }) {
            hwdecPopup.selectItem(at: idx)
        }
        hdrCheckbox.state = (st.toneMapping != "clip") ? .on : .off
        if let idx = aspectPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == st.videoAspect }) {
            aspectPopup.selectItem(at: idx)
        }
        rotateSeg.selectedSegment = max(0, min(3, (st.videoRotate / 90) % 4))
        brightSlider.doubleValue = st.brightness
        contrastSlider.doubleValue = st.contrast
        satSlider.doubleValue = st.saturation

        // Audio tab
        let tracks = engine.listTracks()
        let audioTracks = tracks.filter { $0.type == "audio" }
        audioPopup.removeAllItems()
        for t in audioTracks {
            audioPopup.addItem(withTitle: t.displayName)
            audioPopup.lastItem?.representedObject = String(t.id)
        }
        if audioTracks.isEmpty {
            audioPopup.addItem(withTitle: "Mặc định")
        } else if let idx = audioPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == st.audioId }) {
            audioPopup.selectItem(at: idx)
        }
        audioDelayLabel.stringValue = String(format: "%+.1fs", st.audioDelay)
        speedLabel.stringValue = String(format: "%.2f×", st.speed)

        // Sub tab
        subVisCheckbox.state = st.subVisible ? .on : .off
        subScaleLabel.stringValue = String(format: "%.0f%%", st.subScale * 100)
        subPosLabel.stringValue = "\(st.subPos)"
        subDelayLabel.stringValue = String(format: "%+.1fs", st.userSubDelay)
        bilingualSyncLabel.stringValue = String(format: "%+.1fs", BilingualSubEngine.syncOffsetSec)
        if let idx = bilingualModePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == BilingualSubMode.current.rawValue }) {
            bilingualModePopup.selectItem(at: idx)
        }

        let subTracks = tracks.filter { $0.type == "sub" }
        for (popup, selectedId) in [(primarySubPopup, st.primarySubId), (secondarySubPopup, st.secondarySubId)] {
            popup.removeAllItems()
            popup.addItem(withTitle: "Tắt")
            popup.lastItem?.representedObject = "no"
            for t in subTracks {
                popup.addItem(withTitle: t.displayName)
                popup.lastItem?.representedObject = String(t.id)
            }
            if let idx = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedId }) {
                popup.selectItem(at: idx)
            }
        }
        let autoEnabled = UserDefaults.standard.object(forKey: Self.autoTranslateKey) as? Bool ?? true
        autoTransCheckbox.state = autoEnabled ? .on : .off
        if let activeSub = subTracks.first(where: { String($0.id) == st.primarySubId }), !activeSub.isTextSubtitle {
            pgsHintLabel.isHidden = false
        } else {
            pgsHintLabel.isHidden = true
        }

        // Network tab
        let curProvider = DebridService.shared.provider
        if let idx = debridPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == curProvider.rawValue }) {
            debridPopup.selectItem(at: idx)
        }
        debridKeyField.stringValue = DebridService.shared.apiKey
        debridStatusLabel.stringValue = DebridService.shared.isConfigured
            ? "Đang bật CDN: \(curProvider.displayName) (tự fallback P2P nếu chưa cache)"
            : "Đang dùng: P2P Miễn phí (\(RqbitManager.shared.activeEngineDisplayName))"
    }

    @objc private func tabChanged() { selectTab(segControl.selectedSegment) }
    @objc private func hwdecChanged() {
        if let m = hwdecPopup.selectedItem?.representedObject as? String { engine.setHwdecMode(m); refresh() }
    }
    @objc private func hdrTapped() { engine.setToneMapping(enabled: hdrCheckbox.state == .on) }
    @objc private func aspectChanged() {
        if let a = aspectPopup.selectedItem?.representedObject as? String { engine.setAspectRatio(a) }
    }
    @objc private func rotateChanged() { engine.setRotation(rotateSeg.selectedSegment * 90) }
    @objc private func eqChanged() {
        engine.setVideoEQ(brightness: brightSlider.doubleValue, contrast: contrastSlider.doubleValue, saturation: satSlider.doubleValue)
    }
    @objc private func resetEqTapped() {
        engine.resetVideoEQ()
        brightSlider.doubleValue = 0; contrastSlider.doubleValue = 0; satSlider.doubleValue = 0
    }
    @objc private func onTopTapped() { onToggleOnTop(onTopCheckbox.state == .on) }
    @objc private func audioChanged() {
        if let id = audioPopup.selectedItem?.representedObject as? String { engine.setAudioTrack(id) }
    }
    @objc private func aDelayDown() { engine.adjustAudioDelay(-0.1); refresh() }
    @objc private func aDelayUp() { engine.adjustAudioDelay(0.1); refresh() }
    @objc private func aDelayReset() { engine.resetAudioDelay(); refresh() }
    @objc private func speedTapped(_ sender: NSButton) {
        engine.setSpeed(Double(sender.tag) / 100.0)
        refresh()
    }
    @objc private func toggleSubVis() {
        engine.toggleSubVisibility()
        onAutoTranslateChanged?()
    }
    @objc private func primarySubChanged() {
        if let id = primarySubPopup.selectedItem?.representedObject as? String {
            engine.setPrimarySub(id)
            refresh()
            onAutoTranslateChanged?()
        }
    }
    @objc private func secondarySubChanged() {
        if let id = secondarySubPopup.selectedItem?.representedObject as? String {
            engine.setSecondarySub(id)
            onAutoTranslateChanged?()
        }
    }
    @objc private func autoTransTapped() {
        UserDefaults.standard.set(autoTransCheckbox.state == .on, forKey: Self.autoTranslateKey)
        onAutoTranslateChanged?()
    }
    @objc private func bilingualModeChanged() {
        if let raw = bilingualModePopup.selectedItem?.representedObject as? String,
           let mode = BilingualSubMode(rawValue: raw) {
            BilingualSubMode.current = mode
            onAutoTranslateChanged?()
        }
    }
    @objc private func biSyncDown() {
        BilingualSubEngine.syncOffsetSec -= 0.1
        refresh()
        onAutoTranslateChanged?()
    }
    @objc private func biSyncUp() {
        BilingualSubEngine.syncOffsetSec += 0.1
        refresh()
        onAutoTranslateChanged?()
    }
    @objc private func biSyncReset() {
        BilingualSubEngine.syncOffsetSec = BilingualSubEngine.defaultSyncOffset
        refresh()
        onAutoTranslateChanged?()
    }
    @objc private func sizeDown() { engine.adjustSubScale(factor: 0.9); refresh(); onAutoTranslateChanged?() }
    @objc private func sizeUp() { engine.adjustSubScale(factor: 1.1); refresh(); onAutoTranslateChanged?() }
    @objc private func sizeReset() { engine.resetSubScale(); refresh(); onAutoTranslateChanged?() }
    @objc private func posUp() { engine.adjustSubPos(-3); refresh() }
    @objc private func posDown() { engine.adjustSubPos(3); refresh() }
    @objc private func posReset() { engine.resetSubPos(); refresh() }
    @objc private func delayDown() { engine.adjustSubDelay(-0.1); refresh() }
    @objc private func delayUp() { engine.adjustSubDelay(0.1); refresh() }
    @objc private func delayReset() { engine.resetSubDelay(); refresh() }
    @objc private func addSubTapped() { onOpenSubFile() }
    @objc private func autoCleanTapped() {
        UserDefaults.standard.set(autoCleanCheckbox.state == .on, forKey: Self.autoCleanKey)
    }
    @objc private func cleanNowTapped() { onCleanNow() }

    @objc private func saveDebridTapped() {
        let raw = (debridPopup.selectedItem?.representedObject as? String) ?? DebridProvider.none.rawValue
        let chosen = DebridProvider(rawValue: raw) ?? .none
        let key = debridKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if chosen != .none && key.isEmpty {
            debridStatusLabel.stringValue = "Vui lòng dán API Key trước khi bật \(chosen.displayName)."
            return
        }
        DebridService.shared.provider = chosen
        DebridService.shared.apiKey = key
        refresh()
        debridStatusLabel.stringValue = DebridService.shared.isConfigured
            ? "Đã lưu ✓ Đang bật \(chosen.displayName)"
            : "Đã lưu ✓ Đang dùng P2P Miễn phí (\(RqbitManager.shared.activeEngineDisplayName))"
    }

    @objc private func clearDebridTapped() {
        DebridService.shared.provider = .none
        DebridService.shared.apiKey = ""
        refresh()
        debridStatusLabel.stringValue = "Đã xóa API Key · Quay về P2P Miễn phí (\(RqbitManager.shared.activeEngineDisplayName))"
    }
}
