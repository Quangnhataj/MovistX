import Foundation

enum CatalogError: LocalizedError {
    case invalidResponse

    var errorDescription: String? {
        "Phản hồi dữ liệu không hợp lệ."
    }
}

struct CatalogItem: Codable {
    let id: String
    let type: String
    let name: String
    let year: String
    let rating: String
    let poster: String
    let genres: [String]
    let description: String
}

struct CatalogEpisode: Codable {
    let id: String
    let season: Int
    let episode: Int
    let name: String
    let thumbnail: String
    let released: String
}

struct CatalogDetail: Codable {
    let item: CatalogItem
    let background: String
    let runtime: String
    let cast: [String]
    let episodes: [CatalogEpisode]
}

struct RankedStream: Codable {
    let infoHash: String
    let fileIdx: Int?
    let filename: String
    let title: String
    let quality: String
    let seeders: Int
    let sizeGB: Double
    let sizeLabel: String
    let source: String
    let codec: String
    let hasLikelyEnSub: Bool
    let isM2Optimal: Bool
    let isRecommended: Bool
    let badges: [String]
    let extraTrackers: [String]
}

final class CatalogService {
    static let shared = CatalogService()

    private let session: URLSession
    private static let seedersRegex = try! NSRegularExpression(pattern: #"👤\s*(\d+)"#)
    private static let sizeRegex = try! NSRegularExpression(pattern: #"💾\s*([\d.]+)\s*(GB|MB)"#, options: .caseInsensitive)

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 15.0
        cfg.httpAdditionalHeaders = ["User-Agent": "MovistX/1.4 (macOS AppleSilicon)"]
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Catalog & Search (Cinemeta)

    func fetchCatalog(type: String, completion: @escaping (Result<[CatalogItem], Error>) -> Void) {
        let safeType = (type == "series") ? "series" : "movie"
        let urlStr = "https://v3-cinemeta.strem.io/catalog/\(safeType)/top.json"
        fetchJSONDict(urlStr) { result in
            switch result {
            case .failure(let err):
                DispatchQueue.main.async { completion(.failure(err)) }
            case .success(let dict):
                let metas = dict["metas"] as? [[String: Any]] ?? []
                let items = metas.prefix(48).compactMap { Self.parseCatalogItem($0, fallbackType: safeType) }
                DispatchQueue.main.async { completion(.success(items)) }
            }
        }
    }

    func searchCatalog(query: String, completion: @escaping (Result<[CatalogItem], Error>) -> Void) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            fetchCatalog(type: "movie", completion: completion)
            return
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        let group = DispatchGroup()
        let lock = NSLock()
        var movieItems: [CatalogItem] = []
        var seriesItems: [CatalogItem] = []
        var lastError: Error?

        for mediaType in ["movie", "series"] {
            group.enter()
            let urlStr = "https://v3-cinemeta.strem.io/catalog/\(mediaType)/top/search=\(encoded).json"
            fetchJSONDict(urlStr) { result in
                lock.lock()
                switch result {
                case .success(let dict):
                    let metas = dict["metas"] as? [[String: Any]] ?? []
                    let parsed = metas.prefix(24).compactMap { Self.parseCatalogItem($0, fallbackType: mediaType) }
                    if mediaType == "movie" { movieItems = parsed } else { seriesItems = parsed }
                case .failure(let err):
                    lastError = err
                }
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: .main) {
            var seen = Set<String>()
            var merged: [CatalogItem] = []
            let maxLen = max(movieItems.count, seriesItems.count)
            for i in 0..<maxLen {
                if i < movieItems.count, seen.insert(movieItems[i].id).inserted {
                    merged.append(movieItems[i])
                }
                if i < seriesItems.count, seen.insert(seriesItems[i].id).inserted {
                    merged.append(seriesItems[i])
                }
            }
            if merged.isEmpty, let lastError {
                completion(.failure(lastError))
            } else {
                completion(.success(merged))
            }
        }
    }

    func fetchDetail(type: String, id: String, completion: @escaping (Result<CatalogDetail, Error>) -> Void) {
        let safeType = (type == "series") ? "series" : "movie"
        let urlStr = "https://v3-cinemeta.strem.io/meta/\(safeType)/\(id).json"
        fetchJSONDict(urlStr) { result in
            switch result {
            case .failure(let err):
                DispatchQueue.main.async { completion(.failure(err)) }
            case .success(let dict):
                guard let meta = dict["meta"] as? [String: Any],
                      let item = Self.parseCatalogItem(meta, fallbackType: safeType) else {
                    DispatchQueue.main.async { completion(.failure(CatalogError.invalidResponse)) }
                    return
                }
                let bg = (meta["background"] as? String) ?? item.poster
                let runtime = (meta["runtime"] as? String) ?? ""
                let cast = (meta["cast"] as? [String]) ?? []
                let rawVideos = (meta["videos"] as? [[String: Any]]) ?? []
                let episodes: [CatalogEpisode] = rawVideos.compactMap { v in
                    guard let vid = v["id"] as? String else { return nil }
                    let season = (v["season"] as? Int) ?? 1
                    let ep = (v["episode"] as? Int) ?? (v["number"] as? Int) ?? 1
                    if season <= 0 { return nil }
                    let name = (v["name"] as? String) ?? (v["title"] as? String) ?? "Tập \(ep)"
                    let thumb = (v["thumbnail"] as? String) ?? ""
                    let released = String(((v["released"] as? String) ?? "").prefix(10))
                    return CatalogEpisode(id: vid, season: season, episode: ep, name: name, thumbnail: thumb, released: released)
                }.sorted { ($0.season, $0.episode) < ($1.season, $1.episode) }

                let detail = CatalogDetail(item: item, background: bg, runtime: runtime, cast: Array(cast.prefix(6)), episodes: episodes)
                DispatchQueue.main.async { completion(.success(detail)) }
            }
        }
    }

    // MARK: - Torrentio Streams + Smart Ranking

    func fetchStreams(type: String, videoId: String, completion: @escaping (Result<[RankedStream], Error>) -> Void) {
        let safeType = (type == "series") ? "series" : "movie"
        let encId = videoId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? videoId
        let urlStr = "https://torrentio.strem.fun/sort=seeders%7Cqualityfilter=cam,scr,unknown,480p,3d/stream/\(safeType)/\(encId).json"
        fetchJSONDict(urlStr) { result in
            switch result {
            case .failure(let err):
                DispatchQueue.main.async { completion(.failure(err)) }
            case .success(let dict):
                let rawStreams = dict["streams"] as? [[String: Any]] ?? []
                let ranked = Self.rankTorrentioStreams(rawStreams)
                DispatchQueue.main.async { completion(.success(ranked)) }
            }
        }
    }

    private static func rankTorrentioStreams(_ rawStreams: [[String: Any]]) -> [RankedStream] {
        struct Scored {
            let score: Double
            let stream: RankedStream
        }

        var items: [Scored] = []
        var seenHashIdx = Set<String>()

        for raw in rawStreams {
            guard let hash = (raw["infoHash"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !hash.isEmpty else { continue }
            let fileIdx = raw["fileIdx"] as? Int
            let dedupKey = "\(hash):\(fileIdx ?? -1)"
            if !seenHashIdx.insert(dedupKey).inserted { continue }

            let name = (raw["name"] as? String) ?? ""
            let title = (raw["title"] as? String) ?? ""
            let hints = raw["behaviorHints"] as? [String: Any]
            let filename = (hints?["filename"] as? String) ?? title.components(separatedBy: "\n").first ?? "\(hash).mkv"
            let extraTrackers = raw["sources"] as? [String] ?? []

            let combined = "\(name) \(title) \(filename)"
            let lower = combined.lowercased()

            let seeders = extractSeeders(from: title)
            let sizeGB = extractSizeGB(from: title)
            let sizeLabel = sizeGB >= 1.0 ? String(format: "%.2f GB", sizeGB) : String(format: "%.0f MB", sizeGB * 1024.0)
            let source = extractSource(from: title)

            let is4K = lower.contains("2160p") || lower.contains("4k")
            let isHDR = lower.contains("hdr") || lower.contains("dv") || lower.contains("dolby vision")
            let is1080 = lower.contains("1080p")
            let is720 = lower.contains("720p")
            let quality: String
            if is4K {
                quality = isHDR ? "4K HDR" : "4K"
            } else if is1080 {
                quality = "1080p"
            } else if is720 {
                quality = "720p"
            } else {
                quality = "HD"
            }

            let codec: String
            if lower.contains("av1") {
                codec = "AV1"
            } else if lower.contains("hevc") || lower.contains("x265") || lower.contains("h265") || lower.contains("h.265") {
                codec = "HEVC"
            } else if lower.contains("x264") || lower.contains("h264") || lower.contains("h.264") {
                codec = "H.264"
            } else {
                codec = ""
            }

            let isYTS = lower.contains("yts") || lower.contains("yify")
            let isWeb = lower.contains("web-dl") || lower.contains("webrip")
            let hasExplicitEngFlag = title.contains("🇬🇧") || title.contains("🇺🇸") || lower.contains("multi") || lower.contains("eng")
            let hasLikelyEnSub = hasExplicitEngFlag || ((isWeb || filename.lowercased().hasSuffix(".mkv")) && !isYTS)
            let isM2Optimal = (codec != "AV1") && seeders >= 30 && sizeGB <= 20.0

            var badges: [String] = []
            if hasLikelyEnSub {
                badges.append("Có Sub Anh")
            } else {
                badges.append("Tự nạp Sub Anh")
            }
            if codec == "AV1" {
                badges.append("AV1 (Không tối ưu M2)")
            } else if !codec.isEmpty {
                badges.append("M2 \(codec)")
            }
            if !source.isEmpty {
                badges.append(source)
            }

            var score = log10(Double(max(1, seeders)) + 1.0) * 32.0
            if seeders >= 100 { score += 18 }
            if seeders < 15 { score -= 35 }
            if sizeGB >= 2.0 && sizeGB <= 18.0 { score += 18 }
            if sizeGB > 25.0 { score -= 22 }
            if sizeGB > 45.0 { score -= 30 }
            if hasLikelyEnSub { score += 16 }
            if codec == "HEVC" || codec == "H.264" { score += 10 }
            if is4K && codec == "AV1" { score -= 45 }
            if is4K && sizeGB <= 18.0 && seeders >= 80 { score += 12 }
            if is1080 && seeders >= 150 && sizeGB <= 8.0 { score += 10 }

            let stream = RankedStream(
                infoHash: hash,
                fileIdx: fileIdx,
                filename: filename,
                title: title.components(separatedBy: "\n").first ?? filename,
                quality: quality,
                seeders: seeders,
                sizeGB: sizeGB,
                sizeLabel: sizeLabel,
                source: source,
                codec: codec,
                hasLikelyEnSub: hasLikelyEnSub,
                isM2Optimal: isM2Optimal,
                isRecommended: false,
                badges: badges,
                extraTrackers: extraTrackers
            )
            items.append(Scored(score: score, stream: stream))
        }

        items.sort { $0.score > $1.score }
        let top = Array(items.prefix(18))
        return top.enumerated().map { idx, entry in
            let s = entry.stream
            return RankedStream(
                infoHash: s.infoHash,
                fileIdx: s.fileIdx,
                filename: s.filename,
                title: s.title,
                quality: s.quality,
                seeders: s.seeders,
                sizeGB: s.sizeGB,
                sizeLabel: s.sizeLabel,
                source: s.source,
                codec: s.codec,
                hasLikelyEnSub: s.hasLikelyEnSub,
                isM2Optimal: s.isM2Optimal,
                isRecommended: idx < 2 && s.seeders >= 30 && s.codec != "AV1",
                badges: s.badges,
                extraTrackers: s.extraTrackers
            )
        }
    }

    // MARK: - OpenSubtitles v3 Auto-Fetch

    func fetchBestEnglishSubtitle(
        type: String,
        videoId: String,
        releaseHint: String?,
        completion: @escaping (String?) -> Void
    ) {
        let safeType = (type == "series") ? "series" : "movie"
        let encId = videoId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? videoId
        let urlStr = "https://opensubtitles-v3.strem.io/subtitles/\(safeType)/\(encId).json"

        fetchJSONDict(urlStr) { [weak self] result in
            guard let self else {
                completion(nil)
                return
            }
            guard case .success(let dict) = result,
                  let subs = dict["subtitles"] as? [[String: Any]] else {
                completion(nil)
                return
            }
            let candidates = subs.filter { sub in
                let lang = (sub["lang"] as? String ?? "").lowercased()
                guard lang == "eng" || lang == "en" else { return false }
                let fname = ((sub["subtitleFileName"] as? String) ?? (sub["movieReleaseName"] as? String) ?? "").lowercased()
                return !fname.contains("telesync") && !fname.contains("hdts") && !fname.contains(".cam.") && !fname.contains("camrip")
            }
            guard !candidates.isEmpty else {
                completion(nil)
                return
            }

            let hintLower = (releaseHint ?? "").lowercased()
            let hintTokens = hintLower.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 }

            let best = candidates.max { a, b in
                Self.scoreSubtitle(a, hintTokens: hintTokens) < Self.scoreSubtitle(b, hintTokens: hintTokens)
            }
            guard let subURLStr = best?["url"] as? String, let subURL = URL(string: subURLStr) else {
                completion(nil)
                return
            }

            self.session.dataTask(with: subURL) { data, _, err in
                guard err == nil, let data, !data.isEmpty,
                      let txt = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                      txt.contains("-->") else {
                    completion(nil)
                    return
                }
                let safeName = videoId.replacingOccurrences(of: ":", with: "_")
                let destURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("movistx_opensub_\(safeName).srt")
                do {
                    try txt.write(to: destURL, atomically: true, encoding: .utf8)
                    fputs("[MovistX] auto-fetched OpenSubtitles EN: \(destURL.lastPathComponent)\n", stderr)
                    fflush(stderr)
                    completion(destURL.path)
                } catch {
                    completion(nil)
                }
            }.resume()
        }
    }

    private static func scoreSubtitle(_ sub: [String: Any], hintTokens: [String]) -> Int {
        let name = (((sub["subtitleFileName"] as? String) ?? "") + " " + ((sub["movieReleaseName"] as? String) ?? "")).lowercased()
        var score = 0
        for tok in hintTokens {
            if name.contains(tok) { score += 5 }
        }
        if (sub["SubEncoding"] as? String)?.uppercased() == "UTF-8" { score += 2 }
        if name.contains("web") || name.contains("bluray") { score += 2 }
        return score
    }

    // MARK: - Helpers

    private func fetchJSONDict(_ urlStr: String, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let url = URL(string: urlStr) else {
            completion(.failure(CatalogError.invalidResponse))
            return
        }
        session.dataTask(with: url) { data, _, err in
            if let err {
                completion(.failure(err))
                return
            }
            guard let data,
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(.failure(CatalogError.invalidResponse))
                return
            }
            completion(.success(dict))
        }.resume()
    }

    private static func parseCatalogItem(_ dict: [String: Any], fallbackType: String) -> CatalogItem? {
        guard let id = dict["id"] as? String,
              let name = dict["name"] as? String else { return nil }
        let type = (dict["type"] as? String) ?? fallbackType
        let year = (dict["releaseInfo"] as? String) ?? (dict["year"].map { "\($0)" } ?? "")
        let rating = (dict["imdbRating"] as? String) ?? ""
        let poster = (dict["poster"] as? String) ?? ""
        let genres = (dict["genres"] as? [String]) ?? (dict["genre"] as? [String]) ?? []
        let desc = (dict["description"] as? String) ?? ""
        return CatalogItem(id: id, type: type, name: name, year: year, rating: rating, poster: poster, genres: genres, description: desc)
    }

    private static func extractSeeders(from title: String) -> Int {
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        guard let match = seedersRegex.firstMatch(in: title, options: [], range: range),
              let r = Range(match.range(at: 1), in: title) else { return 0 }
        return Int(title[r]) ?? 0
    }

    private static func extractSizeGB(from title: String) -> Double {
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        guard let match = sizeRegex.firstMatch(in: title, options: [], range: range),
              let valR = Range(match.range(at: 1), in: title),
              let unitR = Range(match.range(at: 2), in: title),
              let val = Double(title[valR]) else { return 0.0 }
        return title[unitR].uppercased() == "MB" ? (val / 1024.0) : val
    }

    private static func extractSource(from title: String) -> String {
        guard let idx = title.range(of: "⚙️") else { return "" }
        let tail = title[idx.upperBound...]
        let firstLine = tail.components(separatedBy: "\n").first ?? String(tail)
        return firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
