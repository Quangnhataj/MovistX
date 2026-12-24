import Foundation
import Darwin

private struct RqbitCreateResponse: Decodable {
    struct Details: Decodable {
        struct FileItem: Decodable {
            let name: String
            let length: Int64
        }
        let id: Int
        let info_hash: String?
        let name: String?
        let files: [FileItem]
    }
    let id: Int
    let details: Details
}

private struct LT3CreateResponse: Decodable {
    let id: Int
    let file_idx: Int
    let file_name: String
    let file_size: Int64
    let stream_path: String
}

private struct RqbitListResponse: Decodable {
    struct Item: Decodable {
        let id: Int
    }
    let engine: String?
    let torrents: [Item]
}

/// Manages MovistX's primary P2P streaming engine:
/// - Tier 1A (Primary): Bundled LT3 (`libtorrent-rasterbar 2.1` C++ native arm64 via `lt_stream_daemon.py`) —
///   strict endgame deadlines, simultaneous MKV Head + Tail Cues prefetch, TCP-only turbo dialing (`8.78 MB/s`, `1.1s–1.4s` seeks).
/// - Tier 1B (Fallback): Bundled `rqbit 9.1.0` Rust arm64 standalone binary if Python/libtorrent is unavailable on host.
final class RqbitManager {
    static let shared = RqbitManager()

    let port: Int = 18090
    var baseURL: String { "http://127.0.0.1:\(port)" }

    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.local.MovistX.streammgr", qos: .userInitiated)
    private var serverProc: Process?
    private var isStarting = false
    private var didPurgeOnBoot = false
    private var startWaiters: [(Bool) -> Void] = []
    private var activeTorrentIDs: Set<Int> = []
    private var prepareToken: UInt64 = 0
    private var latestHash = ""
    private var isStopped = false // set on quit: never (re)spawn afterwards
    private var probedLT3 = false
    private var cachedLT3Launcher: (python: URL, script: URL)?
    private(set) var useLT3Backend: Bool = false

    var activeEngineDisplayName: String {
        stateLock.lock()
        let isLT3 = useLT3Backend
        stateLock.unlock()
        return isLT3 ? "libtorrent 2.1 C++ LT3" : "rqbit 9.1 Rust"
    }

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30.0
        cfg.timeoutIntervalForResource = 35.0
        cfg.httpShouldUsePipelining = false
        return URLSession(configuration: cfg)
    }()

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "mpg", "mpeg", "flv", "wmv"
    ]

    /// Persistent DHT & session directory for rqbit fallback.
    private lazy var rqbitDataDirURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("MovistX/rqbit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Persistent DHT directory for LT3 engine.
    private lazy var ltDataDirURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("MovistX/lt3", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Ephemeral temp directories for streamed pieces (wiped on switch & app quit -> 0B left).
    private let cacheDirURL = URL(fileURLWithPath: "/tmp/movistx-rqbit-cache", isDirectory: true)
    private let ltCacheDirURL = URL(fileURLWithPath: "/tmp/movistx-lt-cache", isDirectory: true)

    /// Curated fast live public trackers (ngosang trackers_best + top UDP mirrors).
    static let fastTrackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://open.tracker.cl:1337/announce",
        "udp://tracker.qu.ax:6969/announce",
        "udp://tracker-udp.gbitt.info:80/announce",
        "udp://tracker.startwork.cv:1337/announce",
        "udp://tracker.corpscorp.online:80/announce",
        "udp://tracker.bittor.pw:1337/announce",
        "udp://tracker2.dler.org:80/announce",
        "udp://tracker.dler.org:6969/announce",
        "http://tracker.dler.com:6969/announce",
        "http://tracker.dler.org:6969/announce",
        "udp://explodie.org:6969/announce",
        "https://tracker.aburaya.live:443/announce",
        "https://track3r.site:443/announce",
        "https://t1.hloli.org:443/announce",
        "http://tracker.edkj.club:6969/announce",
        "udp://tracker.t-rb.org:6969/announce",
        "udp://tracker.ixuexi.click:6969/announce",
        "udp://tracker.edkj.club:6969/announce",
        "udp://tracker.tryhackx.org:6969/announce",
        "udp://tracker.peerfect.org:6969/announce",
        "udp://tracker.opentrackr.com:6969/announce",
        "udp://tracker.ilibr.org:6969/announce",
        "udp://mail.segso.net:6969/announce",
        "udp://tracker.ducks.party:1984/announce",
        "udp://tracker.nyaa.vc:6969/announce",
        "udp://tracker.gmi.gd:6969/announce",
        "http://tracker.opentrackr.org:1337/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://opentracker.io:6969/announce",
        "wss://tracker.openwebtorrent.com",
        "wss://tracker.btorrent.xyz"
    ]

    private init() {}

    // MARK: - Binary Location & Process Lifecycle

    private func resolveLT3Launcher() -> (python: URL, script: URL)? {
        stateLock.lock()
        if probedLT3 {
            let cached = cachedLT3Launcher
            stateLock.unlock()
            return cached
        }
        stateLock.unlock()

        let fm = FileManager.default
        var scriptCandidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            scriptCandidates.append(res.appendingPathComponent("lt_stream_daemon.py"))
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            scriptCandidates.append(exeDir.appendingPathComponent("lt_stream_daemon.py"))
        }
        scriptCandidates.append(URL(fileURLWithPath: "/Users/lequangnhat/.gemini/antigravity/scratch/movistx/Sources/lt_stream_daemon.py"))

        guard let scriptURL = scriptCandidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
            stateLock.lock()
            probedLT3 = true
            cachedLT3Launcher = nil
            stateLock.unlock()
            return nil
        }

        let pyCandidates = [
            "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            NSHomeDirectory() + "/.venv/bin/python3",
            "/usr/bin/python3"
        ]

        var found: (URL, URL)? = nil
        for pyPath in pyCandidates where fm.isExecutableFile(atPath: pyPath) {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: pyPath)
            probe.arguments = ["-c", "import libtorrent"]
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            do {
                try probe.run()
                probe.waitUntilExit()
                if probe.terminationStatus == 0 {
                    found = (URL(fileURLWithPath: pyPath), scriptURL)
                    break
                }
            } catch {
                continue
            }
        }

        stateLock.lock()
        probedLT3 = true
        cachedLT3Launcher = found
        stateLock.unlock()
        return found
    }

    private func resolveRqbitBinaryURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("rqbit"))
            candidates.append(res.appendingPathComponent("rqbit-darwin-arm64"))
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(exeDir.appendingPathComponent("rqbit"))
        }
        candidates.append(URL(fileURLWithPath: "/Users/lequangnhat/.gemini/antigravity/scratch/movistx/Vendor/rqbit-darwin-arm64"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/rqbit"))
        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private func log(_ msg: String) {
        fputs("[MovistX/StreamMgr] \(msg)\n", stderr)
        fflush(stderr)
    }

    private func writeTrackersFile() -> URL {
        let trackersURL = rqbitDataDirURL.appendingPathComponent("trackers.txt")
        let content = Self.fastTrackers.joined(separator: "\n") + "\n"
        try? content.write(to: trackersURL, atomically: true, encoding: .utf8)
        return trackersURL
    }

    func ensureStarted(completion: @escaping (Bool) -> Void) {
        stateLock.lock()
        startWaiters.append(completion)
        if isStarting {
            stateLock.unlock()
            return
        }
        isStarting = true
        stateLock.unlock()

        checkHealth { [weak self] alive, isLT3 in
            guard let self else { return }
            if alive {
                self.stateLock.lock()
                self.useLT3Backend = isLT3
                self.stateLock.unlock()
                self.purgeStaleTorrentsOnBoot {
                    self.finishStartWaiters(success: true)
                }
                return
            }
            guard self.spawnProcess() else {
                self.log("Failed to find or spawn streaming daemon (LT3 or rqbit)")
                self.finishStartWaiters(success: false)
                return
            }
            self.pollUntilReady(attempt: 0)
        }
    }

    private func finishStartWaiters(success: Bool) {
        stateLock.lock()
        isStarting = false
        let callbacks = startWaiters
        startWaiters.removeAll()
        stateLock.unlock()
        for cb in callbacks {
            cb(success)
        }
    }

    private func spawnProcess() -> Bool {
        let fm = FileManager.default
        if let launcher = resolveLT3Launcher() {
            try? fm.removeItem(at: ltCacheDirURL)
            try? fm.createDirectory(at: ltCacheDirURL, withIntermediateDirectories: true)
            let proc = Process()
            proc.executableURL = launcher.python
            proc.arguments = [
                "-W", "ignore",
                "-u", launcher.script.path,
                "--port", String(port),
                "--state-dir", ltDataDirURL.path,
                "--cache-dir", ltCacheDirURL.path
            ]
            proc.currentDirectoryURL = ltDataDirURL
            let logFile = ltDataDirURL.appendingPathComponent("lt3.log")
            fm.createFile(atPath: logFile.path, contents: nil)
            if let fh = try? FileHandle(forWritingTo: logFile) {
                fh.truncateFile(atOffset: 0)
                proc.standardOutput = fh
                proc.standardError = fh
            } else {
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
            }
            do {
                try proc.run()
                stateLock.lock()
                if isStopped {
                    stateLock.unlock()
                    kill(proc.processIdentifier, SIGKILL)
                    return false
                }
                serverProc = proc
                didPurgeOnBoot = false
                useLT3Backend = true
                stateLock.unlock()
                log("spawned native arm64 libtorrent LT3 daemon pid=\(proc.processIdentifier) port=\(port)")
                return true
            } catch {
                log("LT3 spawn failed (\(error.localizedDescription)) — falling back to rqbit")
            }
        }

        guard let binURL = resolveRqbitBinaryURL() else { return false }
        try? fm.removeItem(at: cacheDirURL)
        try? fm.createDirectory(at: cacheDirURL, withIntermediateDirectories: true)
        let trackersURL = writeTrackersFile()

        let proc = Process()
        proc.executableURL = binURL
        proc.arguments = [
            "--http-api-listen-addr", "127.0.0.1:\(port)",
            "--http-api-allow-create",
            "--disable-upnp-port-forward",
            "--peer-limit", "80",
            "--trackers-filename", trackersURL.path,
            "server", "start",
            "--persistence-location", rqbitDataDirURL.path,
            cacheDirURL.path
        ]
        proc.currentDirectoryURL = rqbitDataDirURL
        let logFile = rqbitDataDirURL.appendingPathComponent("rqbit.log")
        fm.createFile(atPath: logFile.path, contents: nil)
        if let fh = try? FileHandle(forWritingTo: logFile) {
            fh.truncateFile(atOffset: 0)
            proc.standardOutput = fh
            proc.standardError = fh
        } else {
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
        }
        do {
            try proc.run()
            stateLock.lock()
            if isStopped {
                stateLock.unlock()
                kill(proc.processIdentifier, SIGKILL)
                return false
            }
            serverProc = proc
            didPurgeOnBoot = false
            useLT3Backend = false
            stateLock.unlock()
            log("spawned fallback rqbit 9.1 arm64 pid=\(proc.processIdentifier) port=\(port)")
            return true
        } catch {
            log("rqbit spawn error: \(error.localizedDescription)")
            return false
        }
    }

    private func checkHealth(completion: @escaping (Bool, Bool) -> Void) {
        guard let url = URL(string: "\(baseURL)/torrents") else {
            completion(false, false)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.2
        session.dataTask(with: req) { data, resp, err in
            if err == nil,
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200 {
                let isLT3 = data.flatMap { try? JSONDecoder().decode(RqbitListResponse.self, from: $0) }?.engine == "libtorrent-lt3"
                completion(true, isLT3)
            } else {
                completion(false, false)
            }
        }.resume()
    }

    private func pollUntilReady(attempt: Int) {
        if attempt >= 45 {
            log("timeout waiting for streaming HTTP API")
            finishStartWaiters(success: false)
            return
        }
        checkHealth { [weak self] alive, isLT3 in
            guard let self else { return }
            if alive {
                self.stateLock.lock()
                self.useLT3Backend = isLT3
                self.stateLock.unlock()
                self.purgeStaleTorrentsOnBoot {
                    self.finishStartWaiters(success: true)
                }
            } else {
                self.workQueue.asyncAfter(deadline: .now() + 0.15) {
                    self.pollUntilReady(attempt: attempt + 1)
                }
            }
        }
    }

    private func purgeStaleTorrentsOnBoot(completion: @escaping () -> Void) {
        stateLock.lock()
        let already = didPurgeOnBoot
        didPurgeOnBoot = true
        stateLock.unlock()
        if already {
            completion()
            return
        }

        guard let url = URL(string: "\(baseURL)/torrents") else {
            completion()
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        session.dataTask(with: req) { [weak self] data, _, _ in
            guard let self,
                  let data,
                  let list = try? JSONDecoder().decode(RqbitListResponse.self, from: data),
                  !list.torrents.isEmpty else {
                completion()
                return
            }
            let group = DispatchGroup()
            for item in list.torrents {
                group.enter()
                self.deleteTorrent(id: item.id, synchronous: false) {
                    group.leave()
                }
            }
            group.notify(queue: self.workQueue) {
                completion()
            }
        }.resume()
    }

    // MARK: - Stream Resolution & File Mapping

    func buildMagnet(infoHash: String, title: String, extraTrackers: [String]) -> String {
        let cleanHash = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let encodedTitle = title.isEmpty
            ? "video"
            : (title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "video")

        var seen = Set<String>()
        var trackers: [String] = []
        for raw in extraTrackers + Self.fastTrackers {
            let tr = raw.hasPrefix("tracker:") ? String(raw.dropFirst("tracker:".count)) : raw
            guard tr.hasPrefix("udp://") || tr.hasPrefix("http://") || tr.hasPrefix("https://") || tr.hasPrefix("wss://") else { continue }
            if seen.insert(tr).inserted { trackers.append(tr) }
        }

        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        var magnet = "magnet:?xt=urn:btih:\(cleanHash)&dn=\(encodedTitle)"
        for tr in trackers.prefix(40) {
            if let enc = tr.addingPercentEncoding(withAllowedCharacters: allowed) {
                magnet += "&tr=\(enc)"
            }
        }
        return magnet
    }

    func prepareStreamURL(
        infoHash: String,
        fileIdx: Int?,
        extraTrackers: [String],
        title: String,
        completion: @escaping (String?) -> Void
    ) {
        let cleanHash = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanHash.count == 40 || cleanHash.count == 32 else {
            completion(nil)
            return
        }

        stateLock.lock()
        prepareToken &+= 1
        let token = prepareToken
        latestHash = cleanHash
        let oldIDs = Array(activeTorrentIDs)
        activeTorrentIDs.removeAll()
        stateLock.unlock()

        for oldId in oldIDs {
            deleteTorrent(id: oldId, synchronous: false)
        }

        ensureStarted { [weak self] started in
            guard let self, started else {
                completion(nil)
                return
            }
            guard self.isCurrentToken(token) else { return }

            self.stateLock.lock()
            let isLT3 = self.useLT3Backend
            self.stateLock.unlock()

            let magnet = self.buildMagnet(infoHash: cleanHash, title: title, extraTrackers: extraTrackers)
            let t0 = CFAbsoluteTimeGetCurrent()

            if isLT3 {
                var urlStr = "\(self.baseURL)/torrents"
                if let fileIdx {
                    urlStr += "?file_idx=\(max(0, fileIdx))"
                }
                guard let addURL = URL(string: urlStr) else {
                    completion(nil)
                    return
                }
                var req = URLRequest(url: addURL)
                req.httpMethod = "POST"
                req.httpBody = magnet.data(using: .utf8)
                req.timeoutInterval = 28.0

                self.session.dataTask(with: req) { [weak self] data, resp, err in
                    guard let self else { return }
                    guard self.isCurrentToken(token) else {
                        // Superseded while waiting for metadata: the daemon still added it, so remove it
                        // (LT3 ids are never reused) or it keeps downloading beside the new stream.
                        if let data, let stale = try? JSONDecoder().decode(LT3CreateResponse.self, from: data) {
                            self.deleteTorrent(id: stale.id, synchronous: false)
                        }
                        return
                    }
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard err == nil,
                          (200...299).contains(code),
                          let data,
                          let parsed = try? JSONDecoder().decode(LT3CreateResponse.self, from: data) else {
                        let msg = err?.localizedDescription ?? "HTTP \(code)"
                        self.log("LT3 add torrent failed for \(cleanHash): \(msg)")
                        completion(nil)
                        return
                    }
                    self.stateLock.lock()
                    let current = self.prepareToken == token
                    if current {
                        self.activeTorrentIDs.insert(parsed.id)
                    }
                    self.stateLock.unlock()
                    guard current else {
                        self.deleteTorrent(id: parsed.id, synchronous: false)
                        return
                    }

                    let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())
                    self.log("LT3 metadata ready in \(elapsedMs)ms id=\(parsed.id) fileIdx=\(parsed.file_idx) file=\(parsed.file_name)")

                    let streamURL = "\(self.baseURL)\(parsed.stream_path)"
                    completion(streamURL)
                }.resume()
                return
            }

            // Fallback: rqbit 9.1.0
            guard let addURL = URL(string: "\(self.baseURL)/torrents?overwrite=true") else {
                completion(nil)
                return
            }
            var req = URLRequest(url: addURL)
            req.httpMethod = "POST"
            req.httpBody = magnet.data(using: .utf8)
            req.timeoutInterval = 28.0

            self.session.dataTask(with: req) { [weak self] data, resp, err in
                guard let self else { return }
                guard self.isCurrentToken(token) else {
                    if let data, let stale = try? JSONDecoder().decode(RqbitCreateResponse.self, from: data) {
                        self.deleteSupersededRqbit(id: stale.id, hash: cleanHash)
                    }
                    return
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard err == nil,
                      (200...299).contains(code),
                      let data,
                      let parsed = try? JSONDecoder().decode(RqbitCreateResponse.self, from: data),
                      !parsed.details.files.isEmpty else {
                    let msg = err?.localizedDescription ?? "HTTP \(code)"
                    self.log("rqbit add torrent failed for \(cleanHash): \(msg)")
                    completion(nil)
                    return
                }

                let tid = parsed.id
                self.stateLock.lock()
                let current = self.prepareToken == token
                if current {
                    self.activeTorrentIDs.insert(tid)
                }
                self.stateLock.unlock()
                guard current else {
                    self.deleteSupersededRqbit(id: tid, hash: cleanHash)
                    return
                }

                let files = parsed.details.files
                let chosenIdx = self.pickVideoFileIndex(from: files, preferredZeroBasedIdx: fileIdx)
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())
                self.log("rqbit metadata ready in \(elapsedMs)ms id=\(tid) fileIdx=\(chosenIdx) file=\(files[chosenIdx].name)")

                self.updateOnlyFiles(torrentID: tid, indices: [chosenIdx]) { [weak self] in
                    guard let self, self.isCurrentToken(token) else { return }
                    completion("\(self.baseURL)/torrents/\(tid)/stream/\(chosenIdx)")
                }
            }.resume()
        }
    }

    /// rqbit reuses the id for a repeated hash, so never delete the one the newest request wants.
    private func deleteSupersededRqbit(id: Int, hash: String) {
        stateLock.lock()
        let stillWanted = (hash == latestHash)
        stateLock.unlock()
        if !stillWanted { deleteTorrent(id: id, synchronous: false) }
    }

    private func isCurrentToken(_ token: UInt64) -> Bool {
        stateLock.lock()
        let ok = (prepareToken == token)
        stateLock.unlock()
        return ok
    }

    private func pickVideoFileIndex(
        from files: [RqbitCreateResponse.Details.FileItem],
        preferredZeroBasedIdx: Int?
    ) -> Int {
        func isVideo(_ f: RqbitCreateResponse.Details.FileItem) -> Bool {
            let ext = (f.name as NSString).pathExtension.lowercased()
            return Self.videoExtensions.contains(ext)
        }

        if let idx = preferredZeroBasedIdx, idx >= 0, idx < files.count, isVideo(files[idx]) {
            return idx
        }
        if let best = files.enumerated().filter({ isVideo($0.element) }).max(by: { $0.element.length < $1.element.length }) {
            return best.offset
        }
        return files.enumerated().max(by: { $0.element.length < $1.element.length })?.offset ?? 0
    }

    private func updateOnlyFiles(torrentID: Int, indices: [Int], completion: @escaping () -> Void) {
        guard let url = URL(string: "\(baseURL)/torrents/\(torrentID)/update_only_files"),
              let body = try? JSONSerialization.data(withJSONObject: ["only_files": indices]) else {
            completion()
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 3.0
        session.dataTask(with: req) { _, _, _ in
            completion()
        }.resume()
    }

    // MARK: - Cleanup & Shutdown

    private func deleteTorrent(id: Int, synchronous: Bool, completion: (() -> Void)? = nil) {
        guard let url = URL(string: "\(baseURL)/torrents/\(id)/delete") else {
            completion?()
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.5
        let sem = synchronous ? DispatchSemaphore(value: 0) : nil
        session.dataTask(with: req) { _, _, _ in
            sem?.signal()
            completion?()
        }.resume()
        _ = sem?.wait(timeout: .now() + 1.5)
    }

    func dropAllTorrents() {
        stateLock.lock()
        prepareToken &+= 1
        latestHash = ""
        let isLT3 = useLT3Backend
        let ids = Array(activeTorrentIDs)
        activeTorrentIDs.removeAll()
        stateLock.unlock()

        if isLT3, let wipeURL = URL(string: "\(baseURL)/wipe") {
            var req = URLRequest(url: wipeURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 1.5
            let sem = DispatchSemaphore(value: 0)
            session.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 1.5)
        } else {
            for id in ids {
                deleteTorrent(id: id, synchronous: true)
            }
        }
        try? FileManager.default.removeItem(at: ltCacheDirURL)
        try? FileManager.default.removeItem(at: cacheDirURL)
    }

    func stopServer() {
        stateLock.lock()
        prepareToken &+= 1
        isStopped = true
        let proc = serverProc
        serverProc = nil
        didPurgeOnBoot = false
        stateLock.unlock()

        if let proc, proc.isRunning {
            let pid = proc.processIdentifier
            log("stopping streaming daemon pid=\(pid)")
            proc.terminate()
            for _ in 0..<20 {
                if !proc.isRunning { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            if proc.isRunning {
                // Kill process group (-pid) to terminate daemon and any child processes
                kill(-pid, SIGKILL)
                Thread.sleep(forTimeInterval: 0.2)
                // Also kill single process as fallback if it's not a process group leader
                kill(pid, SIGKILL)
            }
        }
        
        // Log cache cleanup failures to diagnose orphaned cache issues
        do {
            try FileManager.default.removeItem(at: ltCacheDirURL)
        } catch {
            log("failed to remove LT3 cache at \(ltCacheDirURL.path): \(error.localizedDescription)")
        }
        do {
            try FileManager.default.removeItem(at: cacheDirURL)
        } catch {
            log("failed to remove rqbit cache at \(cacheDirURL.path): \(error.localizedDescription)")
        }
    }
}
