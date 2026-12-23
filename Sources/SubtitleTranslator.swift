import Foundation

final class SubtitleTranslator {
    static let shared = SubtitleTranslator()

    private let lock = NSLock()
    private var cache: [String: String] = [:]
    private var order: [String] = []
    private var inFlight: [String: [(String?) -> Void]] = [:]
    private let maxCacheSize = 1500
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 8.0
        cfg.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: cfg)
    }

    private static let assTagRegex = try! NSRegularExpression(pattern: #"\{[^}]*\}"#)
    private static let htmlTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let viDiacriticRegex = try! NSRegularExpression(
        pattern: "[àáạảãâầấậẩẫăằắặẳẵèéẹẻẽêềếệểễìíịỉĩòóọỏõôồốộổỗơờớợởỡùúụủũưừứựửữỳýỵỷỹđ]",
        options: .caseInsensitive
    )

    static func cleanSubtitleText(_ raw: String) -> String {
        var s = raw
        // Remove ASS override tags like {\an8}, {\i1}, etc.
        let nsRange1 = NSRange(s.startIndex..<s.endIndex, in: s)
        s = assTagRegex.stringByReplacingMatches(in: s, options: [], range: nsRange1, withTemplate: "")
        // Remove simple HTML formatting tags <i>, <b>, <font ...>
        let nsRange2 = NSRange(s.startIndex..<s.endIndex, in: s)
        s = htmlTagRegex.stringByReplacingMatches(in: s, options: [], range: nsRange2, withTemplate: "")
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func looksVietnamese(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return viDiacriticRegex.firstMatch(in: text, options: [], range: range) != nil
    }

    func cachedTranslation(for rawText: String) -> String? {
        let cleaned = Self.cleanSubtitleText(rawText)
        guard !cleaned.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return cache[cleaned]
    }

    func translateToVietnamese(_ rawText: String, completion: @escaping (String?) -> Void) {
        let cleaned = Self.cleanSubtitleText(rawText)
        guard !cleaned.isEmpty else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        if Self.looksVietnamese(cleaned) {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        lock.lock()
        if let hit = cache[cleaned] {
            lock.unlock()
            DispatchQueue.main.async { completion(hit) }
            return
        }
        if inFlight[cleaned] != nil {
            inFlight[cleaned]?.append(completion)
            lock.unlock()
            return
        }
        inFlight[cleaned] = [completion]
        lock.unlock()

        fetchGoogleClients5(cleaned) { [weak self] result in
            if let result, !result.isEmpty {
                self?.finish(key: cleaned, translation: result)
            } else {
                self?.fetchMyMemory(cleaned) { fallback in
                    self?.finish(key: cleaned, translation: fallback)
                }
            }
        }
    }

    private func finish(key: String, translation: String?) {
        let trimmed = translation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = (trimmed?.isEmpty == false) ? trimmed : nil

        lock.lock()
        if let valid {
            if cache[key] == nil {
                order.append(key)
                if order.count > maxCacheSize, let oldest = order.first {
                    order.removeFirst()
                    cache.removeValue(forKey: oldest)
                }
            }
            cache[key] = valid
        }
        let callbacks = inFlight.removeValue(forKey: key) ?? []
        lock.unlock()

        DispatchQueue.main.async {
            for cb in callbacks {
                cb(valid)
            }
        }
    }

    private func fetchGoogleClients5(_ text: String, completion: @escaping (String?) -> Void) {
        var comps = URLComponents(string: "https://clients5.google.com/translate_a/t")
        comps?.queryItems = [
            URLQueryItem(name: "client", value: "dict-chrome-ex"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: "vi"),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = comps?.url else {
            completion(nil)
            return
        }
        session.dataTask(with: url) { data, resp, err in
            guard err == nil,
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) else {
                completion(nil)
                return
            }
            completion(Self.parseClients5(json))
        }.resume()
    }

    private static func parseClients5(_ json: Any) -> String? {
        if let arr = json as? [String] {
            let joined = arr.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        if let outer = json as? [Any] {
            var parts: [String] = []
            for item in outer {
                if let s = item as? String {
                    parts.append(s)
                } else if let inner = item as? [Any], let first = inner.first as? String {
                    parts.append(first)
                }
            }
            let joined = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private func fetchMyMemory(_ text: String, completion: @escaping (String?) -> Void) {
        var comps = URLComponents(string: "https://api.mymemory.translated.net/get")
        comps?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "en|vi")
        ]
        guard let url = comps?.url else {
            completion(nil)
            return
        }
        session.dataTask(with: url) { data, _, err in
            guard err == nil, let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let respData = root["responseData"] as? [String: Any],
                  let translated = respData["translatedText"] as? String else {
                completion(nil)
                return
            }
            completion(translated)
        }.resume()
    }
}
