import Foundation

enum DebridProvider: String, CaseIterable {
    case none = "none"
    case torbox = "torbox"
    case realdebrid = "realdebrid"

    var displayName: String {
        switch self {
        case .none: return "P2P Miễn phí (rqbit 9.1)"
        case .torbox: return "TorBox CDN"
        case .realdebrid: return "Real-Debrid CDN"
        }
    }
}

/// Optional Tier-2 Debrid CDN resolver (TorBox / Real-Debrid).
/// Resolves cached infoHashes into direct HTTPS CDN links for instant startup & seeking,
/// and returns `nil` cleanly on uncached/error cases so MovistX falls back to rqbit P2P.
final class DebridService {
    static let shared = DebridService()

    static let providerKey = "MovistXDebridProvider"
    static let apiKeyKey = "MovistXDebridApiKey"

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "mpg", "mpeg", "flv", "wmv"
    ]

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 10.0
        return URLSession(configuration: cfg)
    }()

    private init() {}

    var provider: DebridProvider {
        get {
            let raw = UserDefaults.standard.string(forKey: Self.providerKey) ?? DebridProvider.none.rawValue
            return DebridProvider(rawValue: raw) ?? .none
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.providerKey)
        }
    }

    var apiKey: String {
        get {
            (UserDefaults.standard.string(forKey: Self.apiKeyKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.apiKeyKey)
        }
    }

    var isConfigured: Bool {
        provider != .none && !apiKey.isEmpty
    }

    private func log(_ msg: String) {
        fputs("[MovistX/Debrid] \(msg)\n", stderr)
        fflush(stderr)
    }

    func resolveDirectURL(
        infoHash: String,
        fileIdx: Int?,
        completion: @escaping (String?) -> Void
    ) {
        let cleanHash = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeProvider = provider
        let token = apiKey
        guard activeProvider != .none, !token.isEmpty, (cleanHash.count == 40 || cleanHash.count == 32) else {
            completion(nil)
            return
        }

        switch activeProvider {
        case .none:
            completion(nil)
        case .torbox:
            resolveTorBox(hash: cleanHash, fileIdx: fileIdx, token: token, completion: completion)
        case .realdebrid:
            resolveRealDebrid(hash: cleanHash, fileIdx: fileIdx, token: token, completion: completion)
        }
    }

    // MARK: - TorBox

    private func resolveTorBox(hash: String, fileIdx: Int?, token: String, completion: @escaping (String?) -> Void) {
        let checkURL = "https://api.torbox.app/v1/api/torrents/checkcached?hash=\(hash)&format=list"
        requestJSON(url: checkURL, method: "GET", token: token) { [weak self] json, status in
            guard let self else { completion(nil); return }
            let cachedItems = json?["data"] as? [[String: Any]] ?? []
            guard status == 200, !cachedItems.isEmpty else {
                self.log("TorBox hash \(hash) not cached (status=\(status)) -> fallback P2P")
                completion(nil)
                return
            }

            let magnet = "magnet:?xt=urn:btih:\(hash)"
            self.requestJSON(
                url: "https://api.torbox.app/v1/api/torrents/createtorrent",
                method: "POST",
                token: token,
                formParams: ["magnet": magnet, "seed": "1", "allow_zip": "false"]
            ) { createJson, createStatus in
                guard createStatus == 200,
                      let dataDict = createJson?["data"] as? [String: Any],
                      let tid = (dataDict["torrent_id"] as? NSNumber)?.intValue else {
                    self.log("TorBox createtorrent failed status=\(createStatus) -> fallback P2P")
                    completion(nil)
                    return
                }

                let listURL = "https://api.torbox.app/v1/api/torrents/mylist?id=\(tid)&bypass_cache=true"
                self.requestJSON(url: listURL, method: "GET", token: token) { listJson, listStatus in
                    guard listStatus == 200,
                          let info = listJson?["data"] as? [String: Any] else {
                        completion(nil)
                        return
                    }
                    let isFinished = (info["download_finished"] as? Bool == true) || (info["cached"] as? Bool == true)
                    let files = info["files"] as? [[String: Any]] ?? []
                    guard isFinished, !files.isEmpty,
                          let chosenFileId = self.pickBestFileId(files: files, idKey: "id", pathKeys: ["short_name", "name"], sizeKey: "size", preferredZeroIdx: fileIdx) else {
                        self.log("TorBox torrent \(tid) not instant-ready -> fallback P2P")
                        completion(nil)
                        return
                    }

                    let encToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
                    let dlURL = "https://api.torbox.app/v1/api/torrents/requestdl?token=\(encToken)&torrent_id=\(tid)&file_id=\(chosenFileId)&redirect=true"
                    self.log("TorBox direct CDN ready torrent=\(tid) file=\(chosenFileId)")
                    completion(dlURL)
                }
            }
        }
    }

    // MARK: - Real-Debrid

    private func resolveRealDebrid(hash: String, fileIdx: Int?, token: String, completion: @escaping (String?) -> Void) {
        let magnet = "magnet:?xt=urn:btih:\(hash)"
        requestJSON(
            url: "https://api.real-debrid.com/rest/1.0/torrents/addMagnet",
            method: "POST",
            token: token,
            formParams: ["magnet": magnet]
        ) { [weak self] addJson, addStatus in
            guard let self,
                  (200...299).contains(addStatus),
                  let tid = addJson?["id"] as? String else {
                self?.log("Real-Debrid addMagnet failed status=\(addStatus) -> fallback P2P")
                completion(nil)
                return
            }

            let infoURL = "https://api.real-debrid.com/rest/1.0/torrents/info/\(tid)"
            self.requestJSON(url: infoURL, method: "GET", token: token) { infoJson, infoStatus in
                let files = infoJson?["files"] as? [[String: Any]] ?? []
                guard infoStatus == 200,
                      !files.isEmpty,
                      let chosenId = self.pickBestFileId(files: files, idKey: "id", pathKeys: ["path"], sizeKey: "bytes", preferredZeroIdx: fileIdx) else {
                    self.deleteRealDebridTorrent(id: tid, token: token)
                    completion(nil)
                    return
                }

                self.requestJSON(
                    url: "https://api.real-debrid.com/rest/1.0/torrents/selectFiles/\(tid)",
                    method: "POST",
                    token: token,
                    formParams: ["files": String(chosenId)]
                ) { _, selStatus in
                    guard (200...299).contains(selStatus) else {
                        self.deleteRealDebridTorrent(id: tid, token: token)
                        completion(nil)
                        return
                    }

                    self.requestJSON(url: infoURL, method: "GET", token: token) { postJson, postStatus in
                        let statusStr = (postJson?["status"] as? String ?? "").lowercased()
                        let links = postJson?["links"] as? [String] ?? []
                        guard postStatus == 200, statusStr == "downloaded", let firstLink = links.first else {
                            self.log("Real-Debrid \(tid) uncached (status=\(statusStr)) -> fallback P2P")
                            self.deleteRealDebridTorrent(id: tid, token: token)
                            completion(nil)
                            return
                        }

                        self.requestJSON(
                            url: "https://api.real-debrid.com/rest/1.0/unrestrict/link",
                            method: "POST",
                            token: token,
                            formParams: ["link": firstLink]
                        ) { unJson, unStatus in
                            guard (200...299).contains(unStatus),
                                  let dl = unJson?["download"] as? String,
                                  !dl.isEmpty else {
                                self.log("Real-Debrid unrestrict failed status=\(unStatus) -> fallback P2P")
                                completion(nil)
                                return
                            }
                            self.log("Real-Debrid direct CDN ready link=\(dl.prefix(48))...")
                            completion(dl)
                        }
                    }
                }
            }
        }
    }

    private func deleteRealDebridTorrent(id: String, token: String) {
        requestJSON(
            url: "https://api.real-debrid.com/rest/1.0/torrents/delete/\(id)",
            method: "DELETE",
            token: token
        ) { _, _ in }
    }

    // MARK: - Helpers

    private func pickBestFileId(
        files: [[String: Any]],
        idKey: String,
        pathKeys: [String],
        sizeKey: String,
        preferredZeroIdx: Int?
    ) -> Int? {
        struct Entry {
            let id: Int
            let path: String
            let size: Int64
            let isVideo: Bool
        }
        let parsed: [Entry] = files.compactMap { dict in
            guard let id = (dict[idKey] as? NSNumber)?.intValue else { return nil }
            let path = pathKeys.compactMap { dict[$0] as? String }.first ?? ""
            let size = (dict[sizeKey] as? NSNumber)?.int64Value ?? 0
            let ext = (path as NSString).pathExtension.lowercased()
            return Entry(id: id, path: path, size: size, isVideo: Self.videoExtensions.contains(ext))
        }.sorted { $0.id < $1.id }

        guard !parsed.isEmpty else { return nil }
        if let idx = preferredZeroIdx, idx >= 0, idx < parsed.count, parsed[idx].isVideo {
            return parsed[idx].id
        }
        return parsed.filter(\.isVideo).max(by: { $0.size < $1.size })?.id
            ?? parsed.max(by: { $0.size < $1.size })?.id
    }

    private func requestJSON(
        url urlString: String,
        method: String,
        token: String,
        formParams: [String: String]? = nil,
        completion: @escaping ([String: Any]?, Int) -> Void
    ) {
        guard let url = URL(string: urlString) else {
            completion(nil, 0)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let formParams {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+&=")
            let bodyStr = formParams.map { k, v in
                let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
                let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
                return "\(ek)=\(ev)"
            }.joined(separator: "&")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyStr.data(using: .utf8)
        }
        session.dataTask(with: req) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard err == nil, let data,
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil, code)
                return
            }
            completion(dict, code)
        }.resume()
    }
}
