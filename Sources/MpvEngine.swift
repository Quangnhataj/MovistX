import Foundation

struct MediaTrack: Equatable {
    let id: Int
    let type: String // "video", "audio", "sub"
    let codec: String
    let title: String
    let lang: String
    let selected: Bool

    var isTextSubtitle: Bool {
        let c = codec.lowercased()
        return c == "subrip" || c == "srt" || c == "ass" || c == "ssa" || c == "webvtt" || c == "mov_text" || c == "text"
    }

    var displayName: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if !lang.isEmpty && !title.lowercased().contains(lang.lowercased()) {
            parts.append("[\(lang.uppercased())]")
        }
        if type == "sub" && !codec.isEmpty {
            let shortCodec = codec.lowercased().contains("pgs") ? "PGS" : codec.uppercased()
            if !title.lowercased().contains(shortCodec.lowercased()) {
                parts.append("(\(shortCodec))")
            }
        }
        if parts.isEmpty {
            return "#\(id)"
        }
        return parts.joined(separator: " ")
    }
}

protocol MpvEngineDelegate: AnyObject {
    func mpvDidStartLoading(target: String)
    func mpvDidLoadFile()
    func mpvDidSeek()
    func mpvDidEndFile(reason: Int, errorCode: Int, errorText: String?)
    func mpvPropertyChanged(name: String, state: MpvPlaybackState)
    func mpvWillAutoRecoverStremio(resumeSeconds: Double)
}

struct MpvPlaybackState {
    var timePos: Double = 0
    var lastTimePosCFA: CFAbsoluteTime = 0
    var duration: Double = 0
    var isPaused: Bool = false
    var isIdle: Bool = true
    var isBuffering: Bool = false
    var cacheBufferingPct: Int = 0
    var cacheSpeedBytes: Int64 = 0
    var volume: Double = 100
    var isMuted: Bool = false
    var speed: Double = 1.0
    var subVisible: Bool = true
    var subDelay: Double = 0.0
    var userSubDelay: Double = 0.0
    var subScale: Double = 1.0
    var subPos: Int = 96
    var currentSubText: String = ""
    var currentSubStart: Double = 0.0
    var currentSubEnd: Double = 0.0
    var primarySubId: String = "auto"
    var secondarySubId: String = "no"
    var audioId: String = "auto"
    var audioDelay: Double = 0.0
    var hwdecPref: String = "auto"
    var toneMapping: String = "hable"
    var videoAspect: String = "-1"
    var videoRotate: Int = 0
    var brightness: Double = 0
    var contrast: Double = 0
    var saturation: Double = 0
    var hwdecCurrent: String = ""
    var videoCodec: String = ""
    var videoWidth: Int = 0
    var videoHeight: Int = 0
    var mediaTitle: String = ""
    var trackCount: Int = 0
    var seekRestartCount: UInt64 = 0
    var lastSeekRestartPos: Double = 0
}

final class MpvEngine {
    weak var delegate: MpvEngineDelegate?

    private let stateLock = NSLock()
    private let renderLock = NSLock()
    private var mpv: OpaquePointer?
    private var renderCtx: OpaquePointer?
    private let eventQueue = DispatchQueue(label: "com.local.MovistX.mpvEvents", qos: .userInteractive)
    private let commandQueue = DispatchQueue(label: "com.local.MovistX.mpvCmd", qos: .userInitiated)
    private let eventLoopDone = DispatchSemaphore(value: 0)
    private var eventLoopStarted = false
    private var isShuttingDown = false
    private var updateCallback: (() -> Void)?
    private var pendingLoadTarget: String?
    private var pendingStartSeconds: Double?
    private(set) var state = MpvPlaybackState()
    private var cachedTracks: [MediaTrack] = []
    private var currentTarget: String = ""
    private var loadStartCFA: CFAbsoluteTime = 0
    private var didLogFirstFrame = false
    private var seekStartCFA: CFAbsoluteTime = 0
    private var isSeekingInFlight = false
    private var lastTimeDispatchCFA: CFAbsoluteTime = 0
    private var lastCacheDispatchCFA: CFAbsoluteTime = 0
    private var lastBufferingPctDispatchCFA: CFAbsoluteTime = 0
    private var ownedStremioProc: Process?
    private var lastStremioRecoveryCFA: CFAbsoluteTime = 0
    private var pendingStremioProbeWork: DispatchWorkItem?
    private var pendingStremioProbeId: UInt64 = 0
    private var userSubDelay: Double = 0.0
    private var bilingualOverlayActive = false
    private var bilingualLookaheadSec: Double = 0.0
    private var hwdecErrorCount: Int = 0
    private var lastHwdecErrorCFA: CFAbsoluteTime = 0
    private var lastHwdecRecoveryCFA: CFAbsoluteTime = 0
    private var pendingHwdecRecoveryWork: DispatchWorkItem?

    var hasRenderContext: Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        return renderCtx != nil
    }

    init() {
        let handle = mpv_create()
        self.mpv = handle
        guard let handle else { return }

        // Core rendering & M2 8GB VideoToolbox hardware decode + HDR Hable tone-mapping
        setOption("vo", "libmpv")
        setOption("hwdec", "auto")
        setOption("hwdec-codecs", "all")
        setOption("gpu-hwdec-interop", "auto")
        setOption("tone-mapping", "hable")
        setOption("hdr-compute-peak", "no")
        // Must match the Display P3 colorspace set on the video layer
        setOption("target-prim", "display-p3")
        setOption("target-trc", "srgb")
        setOption("framedrop", "vo")
        setOption("video-sync", "audio")
        // Clean Open-GOP HEVC decode without multi-second hr-seek stalls or gray corrupted frames
        setOption("hr-seek", "no")
        setOption("hr-seek-framedrop", "yes")
        setOption("vd-lavc-show-all", "no")
        setOption("vd-lavc-framedrop", "none")
        setOption("vd-lavc-software-fallback", "15")
        setOption("hwdec-extra-frames", "8")
        setOption("keep-open", "yes")
        setOption("idle", "yes")

        // Skip unused LuaJIT scripts/overlays (~15-20 MB RAM & instant init)
        setOption("load-scripts", "no")
        setOption("ytdl", "no")
        setOption("load-stats-overlay", "no")
        setOption("load-osd-console", "no")
        setOption("load-auto-profiles", "no")

        // Instant HTTP/MKV stream loading & agile seeking without mid-cluster corruption
        setOption("demuxer-mkv-probe-video-duration", "no")
        setOption("demuxer-mkv-subtitle-preroll", "no")
        setOption("demuxer-lavf-probesize", "524288")
        setOption("demuxer-lavf-analyzeduration", "0.8")
        setOption("network-timeout", "60")
        setOption("force-seekable", "yes")

        // Balanced 60s 4K readahead cushion & instant keyframe range seeking
        setOption("stream-buffer-size", "512KiB")
        setOption("cache", "auto") // network only; local files need no RAM cache
        setOption("demuxer-seekable-cache", "yes")
        setOption("cache-pause", "yes")
        setOption("cache-pause-initial", "no")
        setOption("cache-pause-wait", "2")
        setOption("cache-secs", "60")
        setOption("demuxer-readahead-secs", "60")
        setOption("demuxer-hysteresis-secs", "0")
        setOption("demuxer-max-bytes", "256MiB")
        setOption("demuxer-max-back-bytes", "96MiB")
        setOption("demuxer-donate-buffer", "yes")

        // Movist-style crisp white borderless subtitles + Vietnamese/English priority
        setOption("sub-auto", "fuzzy")
        setOption("slang", "vi,vie,en,eng")
        setOption("alang", "vi,vie,en,eng,ja,jpn,ko,kor")
        setOption("sub-font", "SF Pro Display")
        setOption("sub-font-size", "44")
        setOption("sub-color", "#FFFFFFFF")
        setOption("sub-border-color", "#CC000000")
        setOption("sub-border-size", "1.8")
        setOption("sub-shadow-color", "#AA000000")
        setOption("sub-shadow-offset", "1.5")
        setOption("sub-back-color", "#00000000")
        setOption("sub-margin-y", "34")
        setOption("sub-pos", "96")
        setOption("sub-spacing", "0.2")

        // Let AppKit drive audio/OSD natively without mpv OSC clutter
        setOption("osc", "no")
        if let vol = UserDefaults.standard.object(forKey: "MovistXVolume") as? Double {
            setOption("volume", String(vol))
        }
        setOption("osd-level", "0")

        let initRc = mpv_initialize(handle)
        if initRc < 0 {
            logStderr("[MovistX] mpv_initialize failed with code \(initRc)")
            return
        }
        logStderr("[MovistX] mpv_initialize ok")

        observeProperties(handle)
        _ = "warn".withCString { mpv_request_log_messages(handle, $0) }
        startEventLoop()
    }

    deinit {
        shutdown()
    }

    private func logStderr(_ msg: String) {
        fputs(msg + "\n", stderr)
        fflush(stderr)
    }

    private func setOption(_ key: String, _ value: String) {
        guard let mpv else { return }
        let rc = key.withCString { kPtr in
            value.withCString { vPtr in
                mpv_set_option_string(mpv, kPtr, vPtr)
            }
        }
        if rc < 0 {
            logStderr("[MovistX] setOption \(key)=\(value) failed rc=\(rc)")
        }
    }

    private func setPropertyAsync(_ key: String, _ value: String) {
        commandQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let handle = self.mpv
            let stopping = self.isShuttingDown
            self.stateLock.unlock()
            guard !stopping, let handle else { return }
            _ = key.withCString { kPtr in
                value.withCString { vPtr in
                    mpv_set_property_string(handle, kPtr, vPtr)
                }
            }
        }
    }

    private func getStringProperty(_ key: String, handle: OpaquePointer) -> String? {
        return key.withCString { kPtr in
            guard let raw = mpv_get_property_string(handle, kPtr) else { return nil }
            defer { mpv_free(raw) }
            return String(cString: raw)
        }
    }

    private func observeProperties(_ handle: OpaquePointer) {
        let props: [(String, mpv_format)] = [
            ("time-pos", MPV_FORMAT_DOUBLE),
            ("duration", MPV_FORMAT_DOUBLE),
            ("pause", MPV_FORMAT_FLAG),
            ("paused-for-cache", MPV_FORMAT_FLAG),
            ("cache-buffering-state", MPV_FORMAT_INT64),
            ("cache-speed", MPV_FORMAT_INT64),
            ("volume", MPV_FORMAT_DOUBLE),
            ("mute", MPV_FORMAT_FLAG),
            ("speed", MPV_FORMAT_DOUBLE),
            ("sub-visibility", MPV_FORMAT_FLAG),
            ("sub-delay", MPV_FORMAT_DOUBLE),
            ("sub-scale", MPV_FORMAT_DOUBLE),
            ("sub-pos", MPV_FORMAT_INT64),
            ("sub-text", MPV_FORMAT_STRING),
            ("sid", MPV_FORMAT_STRING),
            ("secondary-sid", MPV_FORMAT_STRING),
            ("aid", MPV_FORMAT_STRING),
            ("audio-delay", MPV_FORMAT_DOUBLE),
            ("hwdec", MPV_FORMAT_STRING),
            ("tone-mapping", MPV_FORMAT_STRING),
            ("video-aspect-override", MPV_FORMAT_STRING),
            ("video-rotate", MPV_FORMAT_INT64),
            ("brightness", MPV_FORMAT_DOUBLE),
            ("contrast", MPV_FORMAT_DOUBLE),
            ("saturation", MPV_FORMAT_DOUBLE),
            ("hwdec-current", MPV_FORMAT_STRING),
            ("video-codec", MPV_FORMAT_STRING),
            ("width", MPV_FORMAT_INT64),
            ("height", MPV_FORMAT_INT64),
            ("media-title", MPV_FORMAT_STRING),
            ("track-list/count", MPV_FORMAT_INT64)
        ]
        for (name, fmt) in props {
            _ = name.withCString { ptr in
                mpv_observe_property(handle, 0, ptr, fmt)
            }
        }
    }

    func attachRenderContext(onFrameNeeded: @escaping () -> Void) -> Bool {
        renderLock.lock()
        guard let mpv else {
            renderLock.unlock()
            return false
        }
        if renderCtx != nil {
            self.updateCallback = onFrameNeeded
            renderLock.unlock()
            return true
        }
        var ctx: OpaquePointer?
        let rc = movistx_create_gl_render_context(mpv, &ctx)
        if rc < 0 || ctx == nil {
            renderLock.unlock()
            logStderr("[MovistX] movistx_create_gl_render_context failed: \(rc)")
            return false
        }
        logStderr("[MovistX] gl render context attached")
        self.renderCtx = ctx
        self.updateCallback = onFrameNeeded
        let queuedTarget = self.pendingLoadTarget
        let queuedStart = self.pendingStartSeconds
        self.pendingLoadTarget = nil
        self.pendingStartSeconds = nil
        renderLock.unlock()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        movistx_set_update_callback(ctx, { rawCtx in
            guard let rawCtx else { return }
            let engine = Unmanaged<MpvEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.notifyFrameNeeded()
        }, selfPtr)

        if let queuedTarget {
            DispatchQueue.main.async { [weak self] in
                self?.performLoad(queuedTarget, startSeconds: queuedStart)
            }
        }
        return true
    }

    private func notifyFrameNeeded() {
        renderLock.lock()
        let cb = updateCallback
        renderLock.unlock()
        cb?()
    }

    func checkNeedsFrameUpdate() -> Bool {
        renderLock.lock()
        let ctx = renderCtx
        renderLock.unlock()
        guard let ctx else { return false }
        let flags = movistx_render_update(ctx)
        return (flags & UInt64(MPV_RENDER_UPDATE_FRAME)) != 0
    }

    func renderFrame(width: Int32, height: Int32, reportSwap: Bool = true) {
        renderLock.lock()
        let ctx = renderCtx
        renderLock.unlock()
        if let ctx {
            _ = movistx_render_current_fbo(ctx, width, height, reportSwap ? 1 : 0)
        } else {
            movistx_clear_black()
        }
    }

    func detachRenderContext() {
        renderLock.lock()
        let ctx = renderCtx
        renderCtx = nil
        updateCallback = nil
        renderLock.unlock()
        if let ctx {
            movistx_free_render_context(ctx)
        }
    }

    private func refreshTracksOnEventThread(_ handle: OpaquePointer) {
        let countStr = getStringProperty("track-list/count", handle: handle) ?? "0"
        let count = Int(countStr) ?? 0
        var tracks: [MediaTrack] = []
        tracks.reserveCapacity(count)
        for i in 0..<count {
            let type = getStringProperty("track-list/\(i)/type", handle: handle) ?? ""
            let idStr = getStringProperty("track-list/\(i)/id", handle: handle) ?? "0"
            let id = Int(idStr) ?? 0
            let codec = getStringProperty("track-list/\(i)/codec", handle: handle) ?? ""
            let title = getStringProperty("track-list/\(i)/title", handle: handle) ?? ""
            let lang = getStringProperty("track-list/\(i)/lang", handle: handle) ?? ""
            let selected = (getStringProperty("track-list/\(i)/selected", handle: handle) ?? "") == "yes"
            if !type.isEmpty && id > 0 {
                tracks.append(MediaTrack(id: id, type: type, codec: codec, title: title, lang: lang, selected: selected))
            }
        }
        stateLock.lock()
        self.cachedTracks = tracks
        stateLock.unlock()
    }

    private func preferTextSubtitleIfNeeded(_ handle: OpaquePointer) {
        stateLock.lock()
        let subTracks = cachedTracks.filter { $0.type == "sub" }
        stateLock.unlock()
        guard !subTracks.isEmpty else { return }

        // If user has a Vietnamese track, let slang handle it; if current selected track is PGS/bitmap, prefer SRT/ASS text track
        let hasVietnamese = subTracks.contains {
            let l = $0.lang.lowercased()
            return l == "vi" || l == "vie"
        }
        if hasVietnamese { return }

        let currentSelected = subTracks.first(where: { $0.selected })
        if let sel = currentSelected, sel.isTextSubtitle { return }

        let textSubs = subTracks.filter { $0.isTextSubtitle }
        guard !textSubs.isEmpty else { return }

        let best = textSubs.first(where: {
            let l = $0.lang.lowercased()
            return (l == "en" || l == "eng") && !$0.title.lowercased().contains("sdh")
        }) ?? textSubs.first(where: {
            let l = $0.lang.lowercased()
            return l == "en" || l == "eng"
        }) ?? textSubs[0]

        setPropertyAsync("sid", String(best.id))
        logStderr("[MovistX] auto-selected text subtitle sid=\(best.id) (\(best.codec) \(best.lang))")
    }

    private func startEventLoop() {
        stateLock.lock()
        eventLoopStarted = true
        let doneSem = eventLoopDone
        stateLock.unlock()

        eventQueue.async { [weak self] in
            defer { doneSem.signal() }
            while let self {
                self.stateLock.lock()
                let stop = self.isShuttingDown
                let maybeHandle = self.mpv
                self.stateLock.unlock()
                guard let handle = maybeHandle, !stop else { break }

                guard let evPtr = mpv_wait_event(handle, 0.25) else { continue }
                let ev = evPtr.pointee
                if ev.event_id == MPV_EVENT_NONE { continue }
                if ev.event_id == MPV_EVENT_SHUTDOWN { break }

                switch ev.event_id {
                case MPV_EVENT_START_FILE:
                    self.stateLock.lock()
                    self.state.isIdle = false
                    self.state.isBuffering = true
                    self.state.currentSubText = ""
                    self.state.timePos = 0
                    self.state.duration = 0
                    self.didLogFirstFrame = false
                    let target = self.currentTarget
                    self.stateLock.unlock()
                    DispatchQueue.main.async {
                        self.delegate?.mpvDidStartLoading(target: target)
                    }

                case MPV_EVENT_FILE_LOADED:
                    self.refreshTracksOnEventThread(handle)
                    self.preferTextSubtitleIfNeeded(handle)
                    self.setPropertyAsync("start", "none")
                    let hwNow = self.getStringProperty("hwdec-current", handle: handle) ?? "none"
                    let codecNow = self.getStringProperty("video-codec", handle: handle) ?? ""
                    self.stateLock.lock()
                    let loadMs = self.loadStartCFA > 0 ? Int(((CFAbsoluteTimeGetCurrent() - self.loadStartCFA) * 1000).rounded()) : 0
                    self.state.isIdle = false
                    self.state.isBuffering = false
                    self.state.hwdecCurrent = hwNow
                    if !codecNow.isEmpty { self.state.videoCodec = codecNow }
                    self.stateLock.unlock()
                    self.logStderr("[MovistX] load-ms=\(loadMs) hwdec-current=\(hwNow) video-codec=\(codecNow)")
                    DispatchQueue.main.async {
                        self.delegate?.mpvDidLoadFile()
                    }

                case MPV_EVENT_PLAYBACK_RESTART:
                    self.stateLock.lock()
                    let shouldLog = !self.didLogFirstFrame && self.loadStartCFA > 0
                    if shouldLog { self.didLogFirstFrame = true }
                    let firstMs = shouldLog ? Int(((CFAbsoluteTimeGetCurrent() - self.loadStartCFA) * 1000).rounded()) : 0
                    let wasSeeking = self.isSeekingInFlight
                    let seekMs = (wasSeeking && self.seekStartCFA > 0)
                        ? Int(((CFAbsoluteTimeGetCurrent() - self.seekStartCFA) * 1000).rounded())
                        : 0
                    self.isSeekingInFlight = false
                    self.seekStartCFA = 0
                    self.stateLock.unlock()
                    if shouldLog {
                        let hwNow = self.getStringProperty("hwdec-current", handle: handle) ?? "none"
                        let codecNow = self.getStringProperty("video-codec", handle: handle) ?? ""
                        self.logStderr("[MovistX] first-frame-ms=\(firstMs) hwdec-current=\(hwNow) video-codec=\(codecNow)")
                    }
                    if wasSeeking {
                        var posNow = 0.0
                        _ = "time-pos".withCString { mpv_get_property(handle, $0, MPV_FORMAT_DOUBLE, &posNow) }
                        self.stateLock.lock()
                        self.state.seekRestartCount &+= 1
                        self.state.lastSeekRestartPos = posNow
                        self.stateLock.unlock()
                        self.logStderr(String(format: "[MovistX] seek-restart-ms=%d pos=%.2f", seekMs, posNow))
                    }

                case MPV_EVENT_END_FILE:
                    let reason = Int(movistx_read_end_file_reason(evPtr))
                    let errCode = Int(movistx_read_end_file_error(evPtr))
                    let errText: String? = errCode < 0 ? String(cString: mpv_error_string(Int32(errCode))) : nil
                    self.logStderr("[MovistX] end-file reason=\(reason) errCode=\(errCode) err=\(errText ?? "none")")
                    self.stateLock.lock()
                    self.pendingStremioProbeId &+= 1
                    self.pendingStremioProbeWork?.cancel()
                    self.pendingStremioProbeWork = nil
                    self.state.isBuffering = false
                    self.state.currentSubText = ""
                    let endedTarget = self.currentTarget
                    let endedTimePos = self.state.timePos
                    let endedDur = self.state.duration
                    if reason == 0 || reason == 2 || reason == 4 {
                        self.state.isIdle = true
                    }
                    self.stateLock.unlock()
                    if self.isLocalStremioURL(endedTarget),
                       endedTimePos > 1.0,
                       (reason == 4 || (reason == 0 && endedDur > 60.0 && endedTimePos < endedDur - 20.0)) {
                        self.maybeAutoRecoverStremio(target: endedTarget, resumePos: endedTimePos)
                    }
                    DispatchQueue.main.async {
                        self.delegate?.mpvDidEndFile(reason: reason, errorCode: errCode, errorText: errText)
                    }

                case MPV_EVENT_LOG_MESSAGE:
                    if let logData = ev.data {
                        let msg = logData.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                        let prefix = msg.prefix.map { String(cString: $0) } ?? "mpv"
                        let text = (msg.text.map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            self.logStderr("[mpv/\(prefix)] \(text)")
                            // Track hwdec decode errors for auto-recovery
                            if prefix == "vd" && (text.contains("Error while decoding frame") || text.contains("Falling back to software")) {
                                self.stateLock.lock()
                                self.hwdecErrorCount += 1
                                self.lastHwdecErrorCFA = CFAbsoluteTimeGetCurrent()
                                self.stateLock.unlock()
                            }
                        }
                    }

                case MPV_EVENT_SEEK:
                    self.stateLock.lock()
                    if !self.isSeekingInFlight {
                        self.seekStartCFA = CFAbsoluteTimeGetCurrent()
                        self.isSeekingInFlight = true
                    }
                    self.stateLock.unlock()
                    self.logStderr("[MovistX] event=MPV_EVENT_SEEK")
                    DispatchQueue.main.async {
                        self.delegate?.mpvDidSeek()
                    }

                case MPV_EVENT_PROPERTY_CHANGE:
                    guard let propData = ev.data else { break }
                    let propPtr = propData.assumingMemoryBound(to: mpv_event_property.self)
                    let propName = String(cString: propPtr.pointee.name)
                    if propName == "track-list/count" || propName == "sid" || propName == "secondary-sid" || propName == "aid" {
                        self.refreshTracksOnEventThread(handle)
                    }
                    var subStartVal = 0.0
                    var subEndVal = 0.0
                    if propName == "sub-text" {
                        var s: Double = 0
                        var e: Double = 0
                        if "sub-start".withCString({ mpv_get_property(handle, $0, MPV_FORMAT_DOUBLE, &s) }) >= 0 {
                            subStartVal = s
                        }
                        if "sub-end".withCString({ mpv_get_property(handle, $0, MPV_FORMAT_DOUBLE, &e) }) >= 0 {
                            subEndVal = e
                        }
                    }
                    self.handlePropertyChange(name: propName, propPtr: propPtr, subStart: subStartVal, subEnd: subEndVal)

                default:
                    break
                }
            }
        }
    }

    private func handlePropertyChange(
        name: String,
        propPtr: UnsafePointer<mpv_event_property>,
        subStart: Double = 0,
        subEnd: Double = 0
    ) {
        let prop = propPtr.pointee
        stateLock.lock()
        switch name {
        case "time-pos":
            if prop.format == MPV_FORMAT_DOUBLE {
                state.timePos = movistx_read_event_double(propPtr)
                state.lastTimePosCFA = CFAbsoluteTimeGetCurrent()
            }
        case "duration":
            if prop.format == MPV_FORMAT_DOUBLE { state.duration = movistx_read_event_double(propPtr) }
        case "pause":
            if prop.format == MPV_FORMAT_FLAG { state.isPaused = movistx_read_event_flag(propPtr) != 0 }
        case "paused-for-cache":
            if prop.format == MPV_FORMAT_FLAG {
                let bufferingNow = movistx_read_event_flag(propPtr) != 0
                if bufferingNow != state.isBuffering {
                    logStderr("[MovistX] paused-for-cache=\(bufferingNow)")
                }
                state.isBuffering = bufferingNow
                pendingStremioProbeId &+= 1
                pendingStremioProbeWork?.cancel()
                pendingStremioProbeWork = nil
                if bufferingNow && state.timePos > 1.0 && isLocalStremioURL(currentTarget) {
                    let tgt = currentTarget
                    let pos = state.timePos
                    let probeId = pendingStremioProbeId
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.stateLock.lock()
                        let shouldProbe = !self.isShuttingDown
                            && self.pendingStremioProbeId == probeId
                            && self.state.isBuffering
                            && self.currentTarget == tgt
                        if self.pendingStremioProbeId == probeId {
                            self.pendingStremioProbeWork = nil
                        }
                        self.stateLock.unlock()
                        if shouldProbe {
                            self.maybeAutoRecoverStremio(target: tgt, resumePos: pos)
                        }
                    }
                    pendingStremioProbeWork = work
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5.0, execute: work)
                }
            }
        case "cache-buffering-state":
            if prop.format == MPV_FORMAT_INT64 { state.cacheBufferingPct = Int(movistx_read_event_int64(propPtr)) }
        case "cache-speed":
            if prop.format == MPV_FORMAT_INT64 { state.cacheSpeedBytes = movistx_read_event_int64(propPtr) }
        case "volume":
            if prop.format == MPV_FORMAT_DOUBLE { state.volume = movistx_read_event_double(propPtr) }
        case "mute":
            if prop.format == MPV_FORMAT_FLAG { state.isMuted = movistx_read_event_flag(propPtr) != 0 }
        case "speed":
            if prop.format == MPV_FORMAT_DOUBLE { state.speed = movistx_read_event_double(propPtr) }
        case "sub-visibility":
            if prop.format == MPV_FORMAT_FLAG { state.subVisible = movistx_read_event_flag(propPtr) != 0 }
        case "sub-delay":
            if prop.format == MPV_FORMAT_DOUBLE { state.subDelay = movistx_read_event_double(propPtr) }
        case "sub-scale":
            if prop.format == MPV_FORMAT_DOUBLE { state.subScale = movistx_read_event_double(propPtr) }
        case "sub-pos":
            if prop.format == MPV_FORMAT_INT64 { state.subPos = Int(movistx_read_event_int64(propPtr)) }
        case "sub-text":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.currentSubText = String(cString: c)
                state.currentSubStart = subStart
                state.currentSubEnd = subEnd
            } else if prop.format == MPV_FORMAT_NONE {
                state.currentSubText = ""
                state.currentSubStart = 0
                state.currentSubEnd = 0
            }
        case "sid":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.primarySubId = String(cString: c)
            }
        case "secondary-sid":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.secondarySubId = String(cString: c)
            }
        case "aid":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.audioId = String(cString: c)
            }
        case "audio-delay":
            if prop.format == MPV_FORMAT_DOUBLE { state.audioDelay = movistx_read_event_double(propPtr) }
        case "hwdec":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.hwdecPref = String(cString: c)
            }
        case "tone-mapping":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.toneMapping = String(cString: c)
            }
        case "video-aspect-override":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.videoAspect = String(cString: c)
            }
        case "video-rotate":
            if prop.format == MPV_FORMAT_INT64 { state.videoRotate = Int(movistx_read_event_int64(propPtr)) }
        case "brightness":
            if prop.format == MPV_FORMAT_DOUBLE { state.brightness = movistx_read_event_double(propPtr) }
        case "contrast":
            if prop.format == MPV_FORMAT_DOUBLE { state.contrast = movistx_read_event_double(propPtr) }
        case "saturation":
            if prop.format == MPV_FORMAT_DOUBLE { state.saturation = movistx_read_event_double(propPtr) }
        case "hwdec-current":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                let hwVal = String(cString: c)
                state.hwdecCurrent = hwVal
                logStderr("[MovistX] hwdec-current=\(hwVal)")
                // Auto-recover hwdec after stable playback period
                if hwVal.isEmpty && state.hwdecPref == "auto" && hwdecErrorCount >= 3 {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastHwdecRecoveryCFA > 10.0 {
                        scheduleHwdecRecovery()
                    }
                }
            }
        case "video-codec":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.videoCodec = String(cString: c)
            }
        case "width":
            if prop.format == MPV_FORMAT_INT64 { state.videoWidth = Int(movistx_read_event_int64(propPtr)) }
        case "height":
            if prop.format == MPV_FORMAT_INT64 { state.videoHeight = Int(movistx_read_event_int64(propPtr)) }
        case "media-title":
            if prop.format == MPV_FORMAT_STRING, let c = movistx_read_event_string(propPtr) {
                state.mediaTitle = String(cString: c)
            }
        case "track-list/count":
            if prop.format == MPV_FORMAT_INT64 { state.trackCount = Int(movistx_read_event_int64(propPtr)) }
        default:
            break
        }
        let snapshot = state
        var shouldNotifyMain = true
        if name == "time-pos" {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastTimeDispatchCFA < 0.2 {
                shouldNotifyMain = false
            } else {
                lastTimeDispatchCFA = now
            }
        } else if name == "cache-speed" {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastCacheDispatchCFA < 0.4 {
                shouldNotifyMain = false
            } else {
                lastCacheDispatchCFA = now
            }
        } else if name == "cache-buffering-state" {
            let pct = state.cacheBufferingPct
            let now = CFAbsoluteTimeGetCurrent()
            if pct > 0 && pct < 100 && (now - lastBufferingPctDispatchCFA) < 0.25 {
                shouldNotifyMain = false
            } else {
                lastBufferingPctDispatchCFA = now
            }
        }
        stateLock.unlock()

        if shouldNotifyMain {
            DispatchQueue.main.async {
                self.delegate?.mpvPropertyChanged(name: name, state: snapshot)
            }
        }
    }

    func snapshotState() -> MpvPlaybackState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state
    }

    func interpolatedTimePos() -> Double {
        stateLock.lock()
        let base = state.timePos
        let lastCFA = state.lastTimePosCFA
        let spd = state.speed
        let moving = !state.isPaused && !state.isBuffering && !state.isIdle && lastCFA > 0
        stateLock.unlock()
        guard moving else { return base }
        let dt = max(0.0, min(1.0, CFAbsoluteTimeGetCurrent() - lastCFA))
        return base + dt * spd
    }

    func listTracks() -> [MediaTrack] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedTracks
    }

    func load(_ urlOrPath: String, startSeconds: Double? = nil) {
        let trimmed = urlOrPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, mpv != nil else { return }
        renderLock.lock()
        let ready = renderCtx != nil
        if !ready {
            pendingLoadTarget = trimmed
            pendingStartSeconds = startSeconds
            renderLock.unlock()
            logStderr("[MovistX] queued loadfile until gl context ready: \(trimmed)")
            return
        }
        renderLock.unlock()
        performLoad(trimmed, startSeconds: startSeconds)
    }

    private func isLocalStremioURL(_ str: String) -> Bool {
        guard let url = URL(string: str),
              let host = url.host?.lowercased() else { return false }
        return (host == "localhost" || host == "127.0.0.1") && url.port == 11470
    }

    @discardableResult
    private func startHeadlessStremioServerIfNeeded() -> Bool {
        stateLock.lock()
        if isShuttingDown {
            stateLock.unlock()
            return false
        }
        if let existing = ownedStremioProc, existing.isRunning {
            stateLock.unlock()
            return true
        }
        let nodePath = "/Applications/Stremio.app/Contents/MacOS/node"
        let serverPath = "/Applications/Stremio.app/Contents/MacOS/server.js"
        guard FileManager.default.isExecutableFile(atPath: nodePath),
              FileManager.default.fileExists(atPath: serverPath) else {
            stateLock.unlock()
            logStderr("[MovistX] Stremio node/server.js not found")
            return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [serverPath]
        proc.currentDirectoryURL = URL(fileURLWithPath: "/Applications/Stremio.app/Contents/MacOS")
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            ownedStremioProc = proc
            stateLock.unlock()
            logStderr("[MovistX] started headless stremio server pid=\(proc.processIdentifier)")
            return true
        } catch {
            stateLock.unlock()
            logStderr("[MovistX] failed to start headless stremio server: \(error)")
            return false
        }
    }

    private func maybeAutoRecoverStremio(target: String, resumePos: Double) {
        guard isLocalStremioURL(target), resumePos > 1.0 else { return }
        stateLock.lock()
        let now = CFAbsoluteTimeGetCurrent()
        if isShuttingDown || (now - lastStremioRecoveryCFA) < 8.0 {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let probeURL = URL(string: "http://127.0.0.1:11470/settings") else { return }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 1.5
            cfg.timeoutIntervalForResource = 1.8
            let session = URLSession(configuration: cfg)
            let sem = DispatchSemaphore(value: 0)
            var connectionRefused = false
            session.dataTask(with: probeURL) { _, _, err in
                if let nsErr = err as NSError?, nsErr.code == NSURLErrorCannotConnectToHost {
                    connectionRefused = true
                }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 2.0)
            session.finishTasksAndInvalidate()

            guard connectionRefused else { return }

            self.stateLock.lock()
            let now2 = CFAbsoluteTimeGetCurrent()
            guard !self.isShuttingDown, (now2 - self.lastStremioRecoveryCFA) >= 8.0 else {
                self.stateLock.unlock()
                return
            }
            self.lastStremioRecoveryCFA = now2
            let current = self.currentTarget
            self.stateLock.unlock()

            guard current == target else { return }
            let resumeSec = max(0.0, resumePos - 2.0)
            self.logStderr(String(format: "[MovistX] Stremio server dropped mid-playback — auto-recovering at %.1fs", resumeSec))
            DispatchQueue.main.async {
                self.delegate?.mpvWillAutoRecoverStremio(resumeSeconds: resumeSec)
                self.performLoad(target, startSeconds: resumeSec)
            }
        }
    }

    private func scheduleHwdecRecovery() {
        stateLock.lock()
        pendingHwdecRecoveryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let now = CFAbsoluteTimeGetCurrent()
            let errorCnt = self.hwdecErrorCount
            let lastErr = self.lastHwdecErrorCFA
            let hwCurrent = self.state.hwdecCurrent
            let hwPref = self.state.hwdecPref
            guard !self.isShuttingDown, hwCurrent.isEmpty, hwPref == "auto", errorCnt >= 3 else {
                self.stateLock.unlock()
                return
            }
            // Only recover if no new errors in last 5 seconds (stable playback)
            if now - lastErr < 5.0 {
                self.stateLock.unlock()
                return
            }
            self.lastHwdecRecoveryCFA = now
            self.hwdecErrorCount = 0
            self.stateLock.unlock()
            self.logStderr("[MovistX] hwdec dropped after decode errors — attempting recovery with hwdec=auto")
            self.setPropertyAsync("hwdec", "auto")
        }
        pendingHwdecRecoveryWork = work
        stateLock.unlock()
        commandQueue.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    private func ensureStremioUnlockedIfNeeded(for urlString: String, completion: @escaping () -> Void) {
        guard isLocalStremioURL(urlString),
              let url = URL(string: urlString),
              let host = url.host?.lowercased() else {
            completion()
            return
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.5
        cfg.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: cfg)

        let finishLock = NSLock()
        var didFinish = false
        let finishOnce: () -> Void = {
            finishLock.lock()
            if didFinish {
                finishLock.unlock()
                return
            }
            didFinish = true
            finishLock.unlock()
            session.finishTasksAndInvalidate()
            completion()
        }

        guard let settingsURL = URL(string: "http://\(host):11470/settings") else {
            finishOnce()
            return
        }

        func unlockAndComplete(data: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = json["values"] as? [String: Any] else {
                finishOnce()
                return
            }

            let cacheSize = (values["cacheSize"] as? NSNumber)?.int64Value ?? 0
            let hardLimit = (values["btDownloadSpeedHardLimit"] as? NSNumber)?.int64Value ?? 0
            let maxConn = (values["btMaxConnections"] as? NSNumber)?.intValue ?? 0
            let handshakeMs = (values["btHandshakeTimeout"] as? NSNumber)?.intValue ?? 20000

            if cacheSize >= 1_073_741_824 && hardLimit >= 20_000_000 && maxConn >= 55 && maxConn <= 80 && handshakeMs <= 5000 {
                finishOnce()
                return
            }

            var postReq = URLRequest(url: settingsURL)
            postReq.httpMethod = "POST"
            postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "cacheSize": 5_368_709_120,
                "btMaxConnections": 65,
                "btHandshakeTimeout": 4000,
                "btRequestTimeout": 3000,
                "btDownloadSpeedSoftLimit": 20_971_520,
                "btDownloadSpeedHardLimit": 36_700_160,
                "btMinPeersForStable": 8,
                "btProfile": "ultra-fast"
            ]
            postReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            session.dataTask(with: postReq) { [weak self] _, _, _ in
                self?.logStderr("[MovistX] auto-unlocked Stremio engine (5GB cache, 65 conn, 4s handshake, 35MB/s limit)")
                let parts = url.pathComponents.filter { $0 != "/" }
                if let hash = parts.first(where: { $0.count == 40 && $0.allSatisfy({ $0.isHexDigit }) }),
                   let rmURL = URL(string: "http://\(host):11470/\(hash)/remove") {
                    session.dataTask(with: rmURL) { _, _, _ in
                        finishOnce()
                    }.resume()
                } else {
                    finishOnce()
                }
            }.resume()
        }

        func pollSettings(attempt: Int) {
            stateLock.lock()
            let stopping = isShuttingDown
            stateLock.unlock()
            if stopping || attempt >= 24 {
                finishOnce()
                return
            }
            session.dataTask(with: settingsURL) { [weak self] data, resp, err in
                if err == nil,
                   let http = resp as? HTTPURLResponse,
                   http.statusCode == 200,
                   let data {
                    unlockAndComplete(data: data)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
                    guard self != nil else {
                        finishOnce()
                        return
                    }
                    pollSettings(attempt: attempt + 1)
                }
            }.resume()
        }

        session.dataTask(with: settingsURL) { [weak self] data, resp, err in
            if err == nil,
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               let data {
                unlockAndComplete(data: data)
                return
            }
            if self?.startHeadlessStremioServerIfNeeded() == true {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
                    pollSettings(attempt: 1)
                }
            } else {
                finishOnce()
            }
        }.resume()
    }

    private func performLoad(_ trimmed: String, startSeconds: Double? = nil) {
        guard !trimmed.isEmpty, mpv != nil else { return }
        logStderr("[MovistX] loadfile=\(trimmed)" + (startSeconds != nil ? " start=\(startSeconds!)" : ""))
        stateLock.lock()
        pendingStremioProbeId &+= 1
        pendingStremioProbeWork?.cancel()
        pendingStremioProbeWork = nil
        currentTarget = trimmed
        loadStartCFA = CFAbsoluteTimeGetCurrent()
        didLogFirstFrame = false
        userSubDelay = 0.0
        state.userSubDelay = 0.0
        state.timePos = 0
        state.lastTimePosCFA = 0
        state.isIdle = false
        state.isBuffering = true
        state.currentSubText = ""
        state.currentSubStart = 0
        state.currentSubEnd = 0
        cachedTracks = []
        let activeLookahead = bilingualOverlayActive ? bilingualLookaheadSec : 0.0
        stateLock.unlock()
        setPropertyAsync("sub-delay", String(format: "%.2f", -activeLookahead))

        ensureStremioUnlockedIfNeeded(for: trimmed) { [weak self] in
            guard let self else { return }
            self.commandQueue.async {
                self.stateLock.lock()
                let stop = self.isShuttingDown
                let handle = self.mpv
                let stillSame = (self.currentTarget == trimmed)
                self.stateLock.unlock()
                guard !stop, stillSame, let handle else { return }

                let startStr = startSeconds.map { String(format: "%.1f", max(0.0, $0)) } ?? "none"
                _ = "start".withCString { kPtr in
                    startStr.withCString { vPtr in
                        mpv_set_property_string(handle, kPtr, vPtr)
                    }
                }
                _ = "pause".withCString { kPtr in
                    "no".withCString { vPtr in
                        mpv_set_property_string(handle, kPtr, vPtr)
                    }
                }
                _ = "loadfile".withCString { cmd in
                    trimmed.withCString { arg1 in
                        "replace".withCString { arg2 in
                            movistx_command_async_3(handle, cmd, arg1, arg2)
                        }
                    }
                }
            }
        }
    }

    func togglePause() {
        guard let mpv else { return }
        _ = "cycle".withCString { a0 in
            "pause".withCString { a1 in
                movistx_command_async_2(mpv, a0, a1)
            }
        }
    }

    func seek(relative seconds: Double) {
        guard let mpv else { return }
        stateLock.lock()
        seekStartCFA = CFAbsoluteTimeGetCurrent()
        isSeekingInFlight = true
        stateLock.unlock()
        let secStr = String(format: "%.2f", seconds)
        _ = "seek".withCString { a0 in
            secStr.withCString { a1 in
                "relative+keyframes".withCString { a2 in
                    movistx_command_async_3(mpv, a0, a1, a2)
                }
            }
        }
    }

    func seek(absolute seconds: Double) {
        guard let mpv else { return }
        let clamped = max(0.0, seconds)
        stateLock.lock()
        seekStartCFA = CFAbsoluteTimeGetCurrent()
        isSeekingInFlight = true
        stateLock.unlock()
        let secStr = String(format: "%.2f", clamped)
        _ = "seek".withCString { a0 in
            secStr.withCString { a1 in
                "absolute+keyframes".withCString { a2 in
                    movistx_command_async_3(mpv, a0, a1, a2)
                }
            }
        }
    }

    func setVolume(_ vol: Double) {
        let clamped = max(0, min(150, vol))
        setPropertyAsync("volume", String(format: "%.0f", clamped))
    }

    func adjustVolume(delta: Double) {
        setVolume(snapshotState().volume + delta)
    }

    func toggleMute() {
        guard let mpv else { return }
        _ = "cycle".withCString { a0 in
            "mute".withCString { a1 in
                movistx_command_async_2(mpv, a0, a1)
            }
        }
    }

    func setSpeed(_ speed: Double) {
        let clamped = max(0.25, min(4.0, speed))
        setPropertyAsync("speed", String(format: "%.2f", clamped))
    }

    func multiplySpeed(_ factor: Double) {
        setSpeed(snapshotState().speed * factor)
    }

    func toggleSubVisibility() {
        guard let mpv else { return }
        _ = "cycle".withCString { a0 in
            "sub-visibility".withCString { a1 in
                movistx_command_async_2(mpv, a0, a1)
            }
        }
    }

    func cycleSub(forward: Bool = true) {
        guard let mpv else { return }
        _ = "cycle".withCString { a0 in
            "sub".withCString { a1 in
                (forward ? "up" : "down").withCString { a2 in
                    movistx_command_async_3(mpv, a0, a1, a2)
                }
            }
        }
    }

    func setPrimarySub(_ idOrNo: String) {
        setPropertyAsync("sid", idOrNo)
    }

    func setSecondarySub(_ idOrNo: String) {
        setPropertyAsync("secondary-sid", idOrNo)
    }

    func setAudioTrack(_ idOrAuto: String) {
        setPropertyAsync("aid", idOrAuto)
    }

    func setBilingualOverlayMode(active: Bool, lookaheadSeconds: Double) {
        stateLock.lock()
        let nextLookahead = active ? max(0.0, lookaheadSeconds) : 0.0
        let changed = (bilingualOverlayActive != active) || abs(bilingualLookaheadSec - nextLookahead) > 0.01
        bilingualOverlayActive = active
        bilingualLookaheadSec = nextLookahead
        let effectiveDelay = userSubDelay - nextLookahead
        stateLock.unlock()

        guard changed else { return }
        if active {
            setPropertyAsync("sub-color", "#00FFFFFF")
            setPropertyAsync("sub-border-color", "#00000000")
            setPropertyAsync("sub-shadow-color", "#00000000")
            setPropertyAsync("sub-ass-override", "force")
        } else {
            setPropertyAsync("sub-color", "#FFFFFFFF")
            setPropertyAsync("sub-border-color", "#CC000000")
            setPropertyAsync("sub-shadow-color", "#AA000000")
            setPropertyAsync("sub-ass-override", "yes")
        }
        setPropertyAsync("sub-delay", String(format: "%.2f", effectiveDelay))
    }

    func adjustSubDelay(_ delta: Double) {
        stateLock.lock()
        userSubDelay = ((userSubDelay + delta) * 10.0).rounded() / 10.0
        state.userSubDelay = userSubDelay
        let effective = userSubDelay - (bilingualOverlayActive ? bilingualLookaheadSec : 0.0)
        stateLock.unlock()
        setPropertyAsync("sub-delay", String(format: "%.2f", effective))
    }

    func resetSubDelay() {
        stateLock.lock()
        userSubDelay = 0.0
        state.userSubDelay = 0.0
        let effective = -(bilingualOverlayActive ? bilingualLookaheadSec : 0.0)
        stateLock.unlock()
        setPropertyAsync("sub-delay", String(format: "%.2f", effective))
    }

    func adjustSubScale(factor: Double) {
        let next = max(0.4, min(2.5, snapshotState().subScale * factor))
        setPropertyAsync("sub-scale", String(format: "%.2f", next))
    }

    func resetSubScale() {
        setPropertyAsync("sub-scale", "1.0")
    }

    func setSubPos(_ pos: Int) {
        let clamped = max(5, min(100, pos))
        setPropertyAsync("sub-pos", String(clamped))
    }

    func adjustSubPos(_ delta: Int) {
        setSubPos(snapshotState().subPos + delta)
    }

    func resetSubPos() {
        setSubPos(96)
    }

    func setHwdecMode(_ mode: String) {
        setPropertyAsync("hwdec", mode)
    }

    func setToneMapping(enabled: Bool) {
        setPropertyAsync("tone-mapping", enabled ? "hable" : "clip")
    }

    func setAspectRatio(_ aspect: String) {
        setPropertyAsync("video-aspect-override", aspect)
    }

    func setRotation(_ degrees: Int) {
        let norm = ((degrees % 360) + 360) % 360
        setPropertyAsync("video-rotate", String(norm))
    }

    func setVideoEQ(brightness: Double? = nil, contrast: Double? = nil, saturation: Double? = nil) {
        if let brightness { setPropertyAsync("brightness", String(format: "%.0f", max(-100, min(100, brightness)))) }
        if let contrast { setPropertyAsync("contrast", String(format: "%.0f", max(-100, min(100, contrast)))) }
        if let saturation { setPropertyAsync("saturation", String(format: "%.0f", max(-100, min(100, saturation)))) }
    }

    func resetVideoEQ() {
        setVideoEQ(brightness: 0, contrast: 0, saturation: 0)
    }

    func adjustAudioDelay(_ delta: Double) {
        setPropertyAsync("audio-delay", String(format: "%.2f", snapshotState().audioDelay + delta))
    }

    func resetAudioDelay() {
        setPropertyAsync("audio-delay", "0")
    }

    func addExternalSub(_ path: String) {
        guard let mpv else { return }
        _ = "sub-add".withCString { a0 in
            path.withCString { a1 in
                "select".withCString { a2 in
                    movistx_command_async_3(mpv, a0, a1, a2)
                }
            }
        }
    }

    func shutdown() {
        stateLock.lock()
        if isShuttingDown {
            stateLock.unlock()
            return
        }
        isShuttingDown = true
        pendingStremioProbeId &+= 1
        pendingStremioProbeWork?.cancel()
        pendingStremioProbeWork = nil
        let handle = mpv
        let didStartLoop = eventLoopStarted
        mpv = nil
        stateLock.unlock()

        if let handle {
            mpv_wakeup(handle)
        }
        if didStartLoop {
            _ = eventLoopDone.wait(timeout: .now() + 1.5)
        }
        commandQueue.sync {}
        detachRenderContext()
        if let handle {
            mpv_terminate_destroy(handle)
        }
    }

    func stopOwnedStremioServer() {
        stateLock.lock()
        let proc = ownedStremioProc
        ownedStremioProc = nil
        stateLock.unlock()
        guard let proc, proc.isRunning else { return }
        logStderr("[MovistX] stopping headless stremio server pid=\(proc.processIdentifier)")
        proc.terminate()
        for _ in 0..<20 {
            if !proc.isRunning { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }
}
