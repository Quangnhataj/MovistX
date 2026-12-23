import Foundation
import AppKit
import Darwin

/// Cầu nối magnet → qBittorrent (tải tuần tự) → HTTP Range server nội bộ kiểm tra pieceStates → mpv.
/// Đảm bảo mpv chỉ đọc các mảnh đã tải xong (tránh lỗ sparse 0x00 gây vỡ hình/EOF giả),
/// tự đợi mượt nếu xem đuổi kịp tốc độ tải, và tự xoá sạch file/torrent khi xem xong hoặc thoát app.
final class TorrentBridge {
    static let shared = TorrentBridge()

    private let apiBase = "http://127.0.0.1:8080"
    private let username = "admin"
    private let password = "movistx2026"
    private let qbAppPath = "/Applications/qBittorrent.app"

    let downloadDir: String = {
        // Cache tạm: qBittorrent kéo tuần tự vào đây để MovistX phát trực tiếp,
        // xem xong hoặc thoát app sẽ tự xoá sạch (không giữ phim trong máy).
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/MovistX/torrents")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let queue = DispatchQueue(label: "com.local.MovistX.torrent", qos: .userInitiated)
    private let stateLock = NSLock()

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 15
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        return URLSession(configuration: cfg)
    }()

    private static let publicTrackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://explodie.org:6969/announce",
        "udp://tracker.qu.ax:6969/announce",
        "http://tracker.opentrackr.org:1337/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://opentracker.io:6969/announce"
    ]

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg"
    ]

    // Trạng thái phiên tải hiện tại
    private(set) var activeHash: String?
    private(set) var activeFilePath: String?
    private(set) var activeName: String = ""
    private(set) var lastProgress: Double = 0
    private(set) var lastSpeed: Int64 = 0
    private(set) var isComplete = false

    private var launchedByMovistX = false
    private var polling = false
    private var sessionToken: UInt64 = 0
    private var readyDelivered = false
    private var activeFileSize: Int64 = 0
    private var activeFileOffset: Int64 = 0
    private var activeFileStartPiece: Int = 0
    private var activeFileEndPiece: Int = 0
    private var activePieceSize: Int64 = 0
    private var pieceStates: [Int] = []

    private var progressHandler: ((String) -> Void)?
    private var readyHandler: ((String) -> Void)?
    private var failureHandler: ((String) -> Void)?

    private var startedAt = CFAbsoluteTimeGetCurrent()
    private var lastDataAt = CFAbsoluteTimeGetCurrent()

    // Local HTTP Range proxy (piece-gated)
    private var listenFD: Int32 = -1
    private var proxyPort: UInt16 = 0
    private var proxyRunning = false

    // MARK: - Public

    func buildMagnet(infoHash: String, title: String, extraTrackers: [String]) -> String {
        let cleanHash = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let encodedTitle = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "video"
        var magnet = "magnet:?xt=urn:btih:\(cleanHash)&dn=\(encodedTitle)"

        var seen = Set<String>()
        var allTrackers: [String] = []
        for tr in Self.publicTrackers {
            if seen.insert(tr).inserted { allTrackers.append(tr) }
        }
        for src in extraTrackers {
            let tr = src.hasPrefix("tracker:") ? String(src.dropFirst("tracker:".count)) : src
            guard tr.hasPrefix("udp://") || tr.hasPrefix("http://") || tr.hasPrefix("https://") else { continue }
            if seen.insert(tr).inserted { allTrackers.append(tr) }
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        for tr in allTrackers.prefix(20) {
            if let enc = tr.addingPercentEncoding(withAllowedCharacters: allowed) {
                magnet += "&tr=\(enc)"
            }
        }
        return magnet
    }

    func start(
        magnet: String,
        progress: @escaping (String) -> Void,
        ready: @escaping (String) -> Void,
        failure: @escaping (String) -> Void
    ) {
        guard let hash = Self.infoHash(from: magnet) else {
            failure("Link magnet không hợp lệ")
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            let previousHash = self.activeHash
            self.resetForNewSession(hash: hash)
            let token = self.sessionToken
            self.progressHandler = progress
            self.readyHandler = ready
            self.failureHandler = failure
            self.startedAt = CFAbsoluteTimeGetCurrent()
            self.lastDataAt = self.startedAt

            guard self.startProxyIfNeeded() else {
                self.fail("Không mở được cổng stream nội bộ", token: token)
                return
            }

            progress("Đang bật qBittorrent…")
            self.ensureServer { [weak self] serverOK in
                guard let self, self.isCurrentToken(token) else { return }
                guard serverOK else {
                    self.fail("Không mở được qBittorrent (WebUI 8080)", token: token)
                    return
                }
                self.login { [weak self] loggedIn in
                    guard let self, self.isCurrentToken(token) else { return }
                    guard loggedIn else {
                        self.fail("Không đăng nhập được qBittorrent WebUI", token: token)
                        return
                    }
                    let proceedAdd = {
                        self.configureQbittorrentOptimal {
                            self.addTorrent(magnet: magnet, hash: hash) { [weak self] added in
                                guard let self, self.isCurrentToken(token) else { return }
                                if !added {
                                    self.fail("qBittorrent từ chối torrent này", token: token)
                                    return
                                }
                                self.beginPolling(hash: hash, token: token)
                            }
                        }
                    }
                    if let previousHash, previousHash != hash {
                        self.deleteTorrentFromQB(hash: previousHash) {
                            proceedAdd()
                        }
                    } else {
                        proceedAdd()
                    }
                }
            }
        }
    }

    /// Dọn torrent đang chạy khỏi qBittorrent + xóa file cache khi chuyển sang video khác.
    func cleanupActiveTorrent(completion: (() -> Void)? = nil) {
        stateLock.lock()
        sessionToken &+= 1
        polling = false
        let hash = activeHash
        activeHash = nil
        activeFilePath = nil
        pieceStates = []
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            if let hash {
                self.deleteTorrentFromQB(hash: hash) {
                    Self.wipeDownloadDir()
                    completion?()
                }
            } else {
                Self.wipeDownloadDir()
                completion?()
            }
        }
    }

    /// Gọi khi thoát MovistX: xóa sạch torrent + file cache và tắt qBittorrent nếu MovistX tự bật.
    func cleanupAndQuit() {
        stateLock.lock()
        sessionToken &+= 1
        polling = false
        let hash = activeHash
        let shouldQuitQB = launchedByMovistX
        activeHash = nil
        activeFilePath = nil
        pieceStates = []
        launchedByMovistX = false
        stateLock.unlock()

        stopProxy()

        if let hash {
            let sem = DispatchSemaphore(value: 0)
            deleteTorrentFromQB(hash: hash) { sem.signal() }
            _ = sem.wait(timeout: .now() + 2.0)
        }
        Self.wipeDownloadDir()

        if shouldQuitQB {
            let sem = DispatchSemaphore(value: 0)
            perform("/api/v2/app/shutdown", method: "POST") { _, _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 1.0)
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: "org.qbittorrent.qBittorrent") {
                app.terminate()
            }
        }
    }

    func stop() {
        stateLock.lock()
        sessionToken &+= 1
        polling = false
        stateLock.unlock()
    }

    private static func wipeDownloadDir() {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Movies/MovistX-Downloads")
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for item in items {
            try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(item))
        }
    }

    // MARK: - Session

    private func isCurrentToken(_ token: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionToken == token
    }

    private func resetForNewSession(hash: String) {
        stateLock.lock()
        sessionToken &+= 1
        polling = false
        readyDelivered = false
        activeHash = hash
        activeFilePath = nil
        activeName = ""
        lastProgress = 0
        lastSpeed = 0
        isComplete = false
        activeFileSize = 0
        activeFileOffset = 0
        activeFileStartPiece = 0
        activeFileEndPiece = 0
        activePieceSize = 0
        pieceStates = []
        stateLock.unlock()
    }

    private func fail(_ message: String, token: UInt64) {
        guard isCurrentToken(token) else { return }
        stateLock.lock()
        polling = false
        stateLock.unlock()
        let handler = failureHandler
        DispatchQueue.main.async { handler?(message) }
    }

    // MARK: - qBittorrent lifecycle

    private func ensureServer(completion: @escaping (Bool) -> Void) {
        perform("/api/v2/app/version") { [weak self] _, code in
            guard let self else { return }
            if code == 200 {
                completion(true)
                return
            }
            self.launchQbittorrent()
            self.pollServer(deadline: CFAbsoluteTimeGetCurrent() + 25, completion: completion)
        }
    }

    private func pollServer(deadline: CFAbsoluteTime, completion: @escaping (Bool) -> Void) {
        if CFAbsoluteTimeGetCurrent() > deadline {
            completion(false)
            return
        }
        perform("/api/v2/app/version") { [weak self] _, code in
            guard let self else { return }
            if code == 200 {
                completion(true)
                return
            }
            self.queue.asyncAfter(deadline: .now() + 0.4) {
                self.pollServer(deadline: deadline, completion: completion)
            }
        }
    }

    private func launchQbittorrent() {
        guard FileManager.default.fileExists(atPath: qbAppPath) else { return }
        stateLock.lock()
        launchedByMovistX = true
        stateLock.unlock()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = ["--confirm-legal-notice", "--no-splash"]
        cfg.activates = false
        cfg.hides = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: qbAppPath), configuration: cfg) { _, _ in }
    }

    private func login(completion: @escaping (Bool) -> Void) {
        perform(
            "/api/v2/auth/login",
            method: "POST",
            form: ["username": username, "password": password]
        ) { data, code in
            if code == 200 || code == 204 {
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                completion(body.isEmpty || body.contains("Ok"))
            } else {
                completion(false)
            }
        }
    }

    private func configureQbittorrentOptimal(completion: @escaping () -> Void) {
        let prefs: [String: Any] = [
            "preallocate_all": false,
            "incomplete_files_ext": false,
            "max_connec": 100,
            "max_connec_per_torrent": 80,
            "dl_limit": 0,
            "save_path": downloadDir
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: prefs),
              let jsonStr = String(data: data, encoding: .utf8) else {
            completion()
            return
        }
        perform("/api/v2/app/setPreferences", method: "POST", form: ["json": jsonStr]) { _, _ in
            completion()
        }
    }

    private func addTorrent(magnet: String, hash: String, completion: @escaping (Bool) -> Void) {
        let form: [String: String] = [
            "urls": magnet,
            "savepath": downloadDir,
            "sequentialDownload": "true",
            "firstLastPiecePrio": "false",
            "autoTMM": "false",
            "category": "MovistX",
            "stopped": "false"
        ]
        perform("/api/v2/torrents/add", method: "POST", form: form) { [weak self] data, code in
            guard let self else { return }
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if code == 200, !body.contains("Fails") {
                completion(true)
                return
            }
            self.torrentInfo(hash: hash) { info in
                completion(info != nil)
            }
        }
    }

    private func deleteTorrentFromQB(hash: String, completion: @escaping () -> Void) {
        perform(
            "/api/v2/torrents/delete",
            method: "POST",
            form: ["hashes": hash, "deleteFiles": "true"]
        ) { _, _ in
            completion()
        }
    }

    // MARK: - Polling & Piece Tracking

    private func beginPolling(hash: String, token: UInt64) {
        guard !hash.isEmpty else { return }
        stateLock.lock()
        polling = true
        stateLock.unlock()
        pollOnce(hash: hash, token: token)
    }

    private func pollOnce(hash: String, token: UInt64) {
        guard isCurrentToken(token) else { return }
        stateLock.lock()
        let isPolling = polling
        stateLock.unlock()
        guard isPolling else { return }

        torrentInfo(hash: hash) { [weak self] info in
            guard let self, self.isCurrentToken(token) else { return }
            guard let info else {
                self.queue.asyncAfter(deadline: .now() + 0.8) { self.pollOnce(hash: hash, token: token) }
                return
            }

            let progress = (info["progress"] as? Double) ?? 0
            let speed = (info["dlspeed"] as? Int64) ?? Int64((info["dlspeed"] as? Double) ?? 0)
            let state = (info["state"] as? String) ?? ""
            let savePath = (info["save_path"] as? String) ?? self.downloadDir
            let name = (info["name"] as? String) ?? ""

            self.lastProgress = progress
            self.lastSpeed = speed
            self.activeName = name
            if progress > 0.0001 || speed > 0 { self.lastDataAt = CFAbsoluteTimeGetCurrent() }
            self.isComplete = progress >= 0.999

            // Ensure sequentialDownload is active and firstLastPiecePrio stays disabled so piece 0 loads immediately
            let seq = (info["seq_dl"] as? Bool) ?? false
            let flp = (info["f_l_piece_prio"] as? Bool) ?? false
            if !seq {
                self.perform("/api/v2/torrents/toggleSequentialDownload", method: "POST", form: ["hashes": hash]) { _, _ in }
            }
            if flp {
                self.perform("/api/v2/torrents/toggleFirstLastPiecePrio", method: "POST", form: ["hashes": hash]) { _, _ in }
            }

            if self.activeFilePath == nil || self.activePieceSize <= 0 {
                self.resolveMetadata(hash: hash, savePath: savePath) { [weak self] in
                    self?.fetchPieceStatesAndAdvance(hash: hash, progress: progress, speed: speed, state: state, token: token)
                }
                return
            }

            self.fetchPieceStatesAndAdvance(hash: hash, progress: progress, speed: speed, state: state, token: token)
        }
    }

    private func fetchPieceStatesAndAdvance(hash: String, progress: Double, speed: Int64, state: String, token: UInt64) {
        perform("/api/v2/torrents/pieceStates?hash=\(hash)") { [weak self] data, code in
            guard let self, self.isCurrentToken(token) else { return }
            if code == 200, let data,
               let states = try? JSONSerialization.jsonObject(with: data) as? [Int], !states.isEmpty {
                self.stateLock.lock()
                self.pieceStates = states
                self.stateLock.unlock()
            }

            if !self.readyDelivered, self.isInitialStreamReady() {
                self.readyDelivered = true
                let streamURL = "http://127.0.0.1:\(self.proxyPort)/stream/video.mkv"
                fputs("[MovistX/Torrent] stream ready -> \(streamURL)\n", stderr)
                fflush(stderr)
                let handler = self.readyHandler
                DispatchQueue.main.async { handler?(streamURL) }
            }

            self.publishProgress(progress: progress, speed: speed, state: state)

            let idle = CFAbsoluteTimeGetCurrent() - self.lastDataAt
            if !self.readyDelivered, idle > 90 {
                self.fail("Torrent không có peer/dữ liệu sau 90s", token: token)
                return
            }

            let interval: TimeInterval = self.isComplete ? 3.0 : (self.readyDelivered ? 0.45 : 0.6)
            self.queue.asyncAfter(deadline: .now() + interval) {
                self.pollOnce(hash: hash, token: token)
            }
        }
    }

    private static func resolveExistingPath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return path }
        let qbPath = path + ".!qB"
        if fm.fileExists(atPath: qbPath) { return qbPath }
        return nil
    }

    private func isInitialStreamReady() -> Bool {
        stateLock.lock()
        let path = activeFilePath
        let fSize = activeFileSize
        let pSize = activePieceSize
        let startP = activeFileStartPiece
        let endP = activeFileEndPiece
        let states = pieceStates
        let complete = isComplete
        stateLock.unlock()

        guard Self.resolveExistingPath(path) != nil else { return false }
        if complete { return true }
        guard fSize > 0, pSize > 0, !states.isEmpty, endP < states.count, startP <= endP else { return false }

        var contig = 0
        for p in startP...endP {
            if states[p] == 2 {
                contig += 1
            } else {
                break
            }
        }
        let contigBytes = Int64(contig) * pSize
        let targetBytes = min(Int64(8 * 1024 * 1024), max(Int64(4 * 1024 * 1024), pSize))
        return contig >= 1 && contigBytes >= targetBytes
    }

    private func resolveMetadata(hash: String, savePath: String, completion: @escaping () -> Void) {
        let group = DispatchGroup()
        var pieceSize: Int64 = 0
        var filesArr: [[String: Any]] = []

        group.enter()
        perform("/api/v2/torrents/properties?hash=\(hash)") { data, code in
            if code == 200, let data,
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                pieceSize = (dict["piece_size"] as? Int64) ?? Int64((dict["piece_size"] as? Int) ?? 0)
            }
            group.leave()
        }

        group.enter()
        perform("/api/v2/torrents/files?hash=\(hash)") { data, code in
            if code == 200, let data,
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                filesArr = arr
            }
            group.leave()
        }

        group.notify(queue: queue) { [weak self] in
            guard let self else { completion(); return }
            var bestIdx = -1
            var bestPath = ""
            var bestSize: Int64 = 0
            var bestOffset: Int64 = 0
            var bestRange: (Int, Int) = (0, 0)
            var runningOffset: Int64 = 0

            let sortedFiles = filesArr.sorted {
                ((($0["index"] as? Int) ?? 0)) < ((($1["index"] as? Int) ?? 0))
            }
            for file in sortedFiles {
                let sz = (file["size"] as? Int64) ?? Int64((file["size"] as? Int) ?? 0)
                if let rel = file["name"] as? String, sz > 0 {
                    let ext = (rel as NSString).pathExtension.lowercased()
                    if Self.videoExtensions.contains(ext) && sz > bestSize {
                        bestIdx = (file["index"] as? Int) ?? 0
                        bestSize = sz
                        bestOffset = runningOffset
                        bestPath = (savePath as NSString).appendingPathComponent(rel)
                        if let pr = file["piece_range"] as? [Int], pr.count >= 2 {
                            bestRange = (pr[0], pr[1])
                        } else if pieceSize > 0 {
                            bestRange = (Int(runningOffset / pieceSize), Int((runningOffset + sz - 1) / pieceSize))
                        }
                    }
                }
                runningOffset += sz
            }

            self.stateLock.lock()
            if bestIdx >= 0 {
                self.activeFilePath = bestPath
                self.activeFileSize = bestSize
                self.activeFileOffset = bestOffset
                self.activePieceSize = pieceSize
                self.activeFileStartPiece = bestRange.0
                self.activeFileEndPiece = bestRange.1
            }
            self.stateLock.unlock()
            if bestIdx >= 0 {
                fputs("[MovistX/Torrent] resolved file=\((bestPath as NSString).lastPathComponent) size=\(bestSize) pieceSize=\(pieceSize) pieces=\(bestRange.0)..\(bestRange.1)\n", stderr)
                fflush(stderr)
            }
            completion()
        }
    }

    private func publishProgress(progress: Double, speed: Int64, state: String) {
        guard !readyDelivered else { return }
        let handler = progressHandler
        let speedMB = Double(speed) / (1024.0 * 1024.0)
        let pct = Int((progress * 100).rounded())
        let text: String
        if speedMB >= 0.05 {
            text = String(format: "qBittorrent %d%% · %.1f MB/s", pct, speedMB)
        } else if Self.isStalledState(state) {
            text = String(format: "qBittorrent %d%% · đang tìm peer…", pct)
        } else {
            text = String(format: "qBittorrent %d%% · đang nạp…", pct)
        }
        DispatchQueue.main.async { handler?(text) }
    }

    private static func isStalledState(_ state: String) -> Bool {
        state.contains("stalled") || state.contains("metaDL") || state.contains("queued")
    }

    // MARK: - Local Piece-Gated HTTP Range Server

    private func startProxyIfNeeded() -> Bool {
        stateLock.lock()
        if proxyRunning && listenFD >= 0 && proxyPort > 0 {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // OS picks free ephemeral port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return false
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        stateLock.lock()
        listenFD = fd
        proxyPort = port
        proxyRunning = true
        stateLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return true
    }

    private func stopProxy() {
        stateLock.lock()
        proxyRunning = false
        let fd = listenFD
        listenFD = -1
        proxyPort = 0
        stateLock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            stateLock.lock()
            let running = proxyRunning
            stateLock.unlock()
            if !running { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buf = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n > 0, let reqStr = String(bytes: buf[0..<n], encoding: .utf8) else { return }

        let lines = reqStr.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let isHead = firstLine.hasPrefix("HEAD ")

        stateLock.lock()
        let path = activeFilePath
        let fSize = activeFileSize
        let token = sessionToken
        stateLock.unlock()

        guard let actualPath = Self.resolveExistingPath(path), fSize > 0, let fh = FileHandle(forReadingAtPath: actualPath) else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = sendAll(fd, data: Data(resp.utf8))
            return
        }
        defer { try? fh.close() }

        var rangeStart: Int64 = 0
        var rangeEnd: Int64 = fSize - 1
        var hasRange = false

        for line in lines {
            if line.lowercased().hasPrefix("range: bytes=") {
                let val = line.dropFirst("range: bytes=".count).trimmingCharacters(in: .whitespaces)
                let parts = val.split(separator: "-", omittingEmptySubsequences: false)
                if parts.count == 2 {
                    if let s = Int64(parts[0]) {
                        rangeStart = max(0, min(fSize - 1, s))
                        hasRange = true
                    }
                    if !parts[1].isEmpty, let e = Int64(parts[1]) {
                        rangeEnd = max(rangeStart, min(fSize - 1, e))
                    }
                }
                break
            }
        }

        let contentLen = rangeEnd - rangeStart + 1
        var header = hasRange ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Type: video/x-matroska\r\n"
        header += "Content-Length: \(contentLen)\r\n"
        if hasRange {
            header += "Content-Range: bytes \(rangeStart)-\(rangeEnd)/\(fSize)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        guard sendAll(fd, data: Data(header.utf8)) else { return }
        if isHead { return }

        let chunkSize: Int64 = 524_288 // 512 KB chunks
        var cursor = rangeStart
        while cursor <= rangeEnd {
            let chunkEnd = min(rangeEnd, cursor + chunkSize - 1)
            let len = Int(chunkEnd - cursor + 1)

            if !waitUntilPiecesReady(startByte: cursor, endByte: chunkEnd, token: token) {
                return
            }

            try? fh.seek(toOffset: UInt64(cursor))
            let data = fh.readData(ofLength: len)
            if data.isEmpty { return }
            if !sendAll(fd, data: data) { return }
            cursor += Int64(data.count)
        }
    }

    private func waitUntilPiecesReady(startByte: Int64, endByte: Int64, token: UInt64) -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + 60.0
        while CFAbsoluteTimeGetCurrent() < deadline {
            stateLock.lock()
            let valid = (sessionToken == token) && proxyRunning
            let complete = isComplete
            let pSize = activePieceSize
            let offset = activeFileOffset
            let states = pieceStates
            stateLock.unlock()

            if !valid { return false }
            if complete { return true }

            if pSize > 0 && !states.isEmpty {
                let firstP = Int((offset + startByte) / pSize)
                let lastP = min(states.count - 1, Int((offset + endByte) / pSize))
                if firstP >= 0 && firstP <= lastP && lastP < states.count {
                    var allReady = true
                    for p in firstP...lastP {
                        if states[p] != 2 {
                            allReady = false
                            break
                        }
                    }
                    if allReady { return true }
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    private func sendAll(_ fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var sent = 0
            let total = rawBuf.count
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    // MARK: - Helpers

    private func torrentInfo(hash: String, completion: @escaping ([String: Any]?) -> Void) {
        perform("/api/v2/torrents/info?hashes=\(hash)") { data, code in
            guard code == 200, let data,
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = arr.first else {
                completion(nil)
                return
            }
            completion(first)
        }
    }

    private func perform(
        _ path: String,
        method: String = "GET",
        form: [String: String]? = nil,
        completion: @escaping (Data?, Int) -> Void
    ) {
        guard let url = URL(string: apiBase + path) else {
            completion(nil, -1)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(apiBase, forHTTPHeaderField: "Referer")
        request.setValue(apiBase, forHTTPHeaderField: "Origin")
        if let form {
            var comps = URLComponents()
            comps.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        session.dataTask(with: request) { data, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            completion(data, code)
        }.resume()
    }

    // MARK: - Magnet parsing

    static func infoHash(from magnet: String) -> String? {
        guard magnet.lowercased().hasPrefix("magnet:") else { return nil }
        guard let comps = URLComponents(string: magnet) else { return nil }
        let xts = (comps.queryItems ?? []).filter { $0.name.lowercased() == "xt" }
        for item in xts {
            guard var value = item.value else { continue }
            let lower = value.lowercased()
            guard lower.hasPrefix("urn:btih:") else { continue }
            value = String(value.dropFirst("urn:btih:".count))
            if value.count == 40, value.allSatisfy({ $0.isHexDigit }) {
                return value.lowercased()
            }
            if value.count == 32, let decoded = base32ToHex(value) {
                return decoded
            }
        }
        return nil
    }

    private static func base32ToHex(_ input: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var buffer = 0
        var bits = 0
        var bytes: [UInt8] = []
        for ch in input.uppercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | idx
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 0xFF))
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
