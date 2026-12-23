import Foundation

enum BilingualSubMode: String, CaseIterable {
    case bilingual = "bilingual"
    case origOnly = "orig"
    case transOnly = "trans"

    static let prefsKey = "MovistXBilingualMode"

    var displayTitle: String {
        switch self {
        case .bilingual: return "EN + VI"
        case .origOnly: return "Chỉ Tiếng Anh"
        case .transOnly: return "Chỉ Tiếng Việt"
        }
    }

    private static var cachedCurrent: BilingualSubMode = {
        let raw = UserDefaults.standard.string(forKey: prefsKey) ?? "bilingual"
        return BilingualSubMode(rawValue: raw) ?? .bilingual
    }()

    static var current: BilingualSubMode {
        get { cachedCurrent }
        set {
            cachedCurrent = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: prefsKey)
        }
    }
}

struct SubtitleCue {
    var start: Double
    var end: Double
    var orig: String
    var trans: String
    var groupIndex: Int = -1
    var firstSeenAt: CFAbsoluteTime = 0
    var translationArrivedAt: CFAbsoluteTime = 0
    var didLogSync: Bool = false
}

struct LogicalSentenceGroup {
    var start: Double
    var end: Double
    var cueIndices: [Int]
    var orig: String
    var trans: String = ""
    var isTranslating: Bool = false
}

struct BilingualDisplayMatch {
    let orig: String
    let trans: String
    let key: String
    let lagMs: Int
    let isNewDisplay: Bool
}

final class BilingualSubEngine {
    static let syncOffsetKey = "MovistXBilingualSyncOffset"
    static let defaultSyncOffset: Double = 0.3

    private static var cachedSyncOffset: Double = {
        if UserDefaults.standard.object(forKey: syncOffsetKey) != nil {
            return UserDefaults.standard.double(forKey: syncOffsetKey)
        }
        return defaultSyncOffset
    }()

    static var syncOffsetSec: Double {
        get { cachedSyncOffset }
        set {
            let clamped = max(-2.0, min(2.0, (newValue * 10.0).rounded() / 10.0))
            cachedSyncOffset = clamped
            UserDefaults.standard.set(clamped, forKey: syncOffsetKey)
        }
    }

    var onTranslationReady: (() -> Void)?

    private let lock = NSLock()
    private var externalCues: [SubtitleCue] = []
    private var externalGroups: [LogicalSentenceGroup] = []
    private var embeddedCues: [SubtitleCue] = []
    private var mpvUsesDelayedSubStart: Bool? = nil
    private var lastPrefetchedGroupIdx: Int = -1
    private var lastActiveCueKey: String = ""

    var hasExternalCues: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !externalCues.isEmpty
    }

    func clearAll() {
        lock.lock()
        externalCues.removeAll()
        externalGroups.removeAll()
        embeddedCues.removeAll()
        mpvUsesDelayedSubStart = nil
        lastPrefetchedGroupIdx = -1
        lastActiveCueKey = ""
        lock.unlock()
    }

    func clearEmbeddedQueue() {
        lock.lock()
        embeddedCues.removeAll()
        lastActiveCueKey = ""
        lock.unlock()
    }

    // MARK: - Embedded MKV Lookahead Queue

    func ingestLookaheadCue(
        rawText: String,
        rawStart: Double,
        rawEnd: Double,
        currentTimePos: Double,
        lookaheadSec: Double
    ) {
        let cleaned = Self.flattenWhitespace(SubtitleTranslator.cleanSubtitleText(rawText))
        guard !cleaned.isEmpty, !SubtitleTranslator.looksVietnamese(cleaned) else { return }

        let now = CFAbsoluteTimeGetCurrent()
        var displayStart: Double
        var displayEnd: Double

        lock.lock()
        if lookaheadSec > 0.25 && rawStart > 0 {
            if mpvUsesDelayedSubStart == nil {
                let delta = rawStart - currentTimePos
                if abs(delta) < lookaheadSec * 0.48 {
                    mpvUsesDelayedSubStart = true
                } else if abs(delta - lookaheadSec) < lookaheadSec * 0.6 {
                    mpvUsesDelayedSubStart = false
                }
            }
            if mpvUsesDelayedSubStart == true {
                displayStart = rawStart + lookaheadSec
                displayEnd = (rawEnd > rawStart ? rawEnd + lookaheadSec : displayStart + Self.estimateDuration(for: cleaned))
            } else {
                displayStart = rawStart
                displayEnd = (rawEnd > rawStart ? rawEnd : displayStart + Self.estimateDuration(for: cleaned))
            }
        } else if rawStart > 0 {
            displayStart = rawStart
            displayEnd = (rawEnd > rawStart ? rawEnd : displayStart + Self.estimateDuration(for: cleaned))
        } else {
            displayStart = currentTimePos + lookaheadSec
            displayEnd = displayStart + Self.estimateDuration(for: cleaned)
        }

        if let existingIdx = embeddedCues.firstIndex(where: {
            $0.orig == cleaned && abs($0.start - displayStart) < 0.8
        }) {
            if displayEnd > embeddedCues[existingIdx].end {
                embeddedCues[existingIdx].end = displayEnd
            }
            lock.unlock()
            return
        }

        // Trim preceding cue only if timestamps genuinely advance and overlap cleanly
        if var last = embeddedCues.last, displayStart > last.start + 0.05, last.end > displayStart {
            last.end = max(last.start + 0.2, displayStart - 0.02)
            embeddedCues[embeddedCues.count - 1] = last
        }

        let cached = SubtitleTranslator.shared.cachedTranslation(for: cleaned) ?? ""
        var cue = SubtitleCue(
            start: displayStart,
            end: max(displayStart + 0.5, displayEnd),
            orig: cleaned,
            trans: cached
        )
        if !cached.isEmpty {
            cue.translationArrivedAt = now
        }
        embeddedCues.append(cue)
        if embeddedCues.count > 120 {
            embeddedCues.removeFirst(embeddedCues.count - 120)
        }
        lock.unlock()

        if cached.isEmpty {
            SubtitleTranslator.shared.translateToVietnamese(cleaned) { [weak self] translated in
                guard let self, let vi = translated, !vi.isEmpty else { return }
                let doneAt = CFAbsoluteTimeGetCurrent()
                self.lock.lock()
                for idx in self.embeddedCues.indices {
                    if self.embeddedCues[idx].orig == cleaned && self.embeddedCues[idx].trans.isEmpty {
                        self.embeddedCues[idx].trans = vi
                        self.embeddedCues[idx].translationArrivedAt = doneAt
                    }
                }
                self.lock.unlock()
                self.onTranslationReady?()
            }
        }
    }

    // MARK: - External Subtitle File + Safari Logical Grouping

    @discardableResult
    func loadExternalSubtitleFile(_ path: String, completion: ((Bool) -> Void)? = nil) -> Bool {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let rawData = FileManager.default.contents(atPath: path),
                  let content = String(data: rawData, encoding: .utf8) ?? String(data: rawData, encoding: .isoLatin1) else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            let parsed: [SubtitleCue]
            if ext == "ass" || ext == "ssa" {
                parsed = Self.parseASS(content)
            } else {
                parsed = Self.parseSRTorVTT(content)
            }
            guard !parsed.isEmpty else {
                DispatchQueue.main.async { completion?(false) }
                return
            }

            let (expanded, groups) = Self.buildLogicalGroups(from: parsed)

            self.lock.lock()
            self.externalCues = expanded
            self.externalGroups = groups
            self.lastPrefetchedGroupIdx = -1
            self.lastActiveCueKey = ""
            self.lock.unlock()

            self.prefetchUpcoming(at: 0)
            DispatchQueue.main.async { completion?(true) }
        }
        return true
    }

    func prefetchUpcoming(at timeSec: Double) {
        let adj = timeSec + Self.syncOffsetSec
        lock.lock()
        guard !externalGroups.isEmpty else {
            lock.unlock()
            return
        }
        let curG = externalGroups.firstIndex(where: { adj >= $0.start && adj <= $0.end })
            ?? externalGroups.firstIndex(where: { $0.start >= adj })
            ?? 0
        if curG == lastPrefetchedGroupIdx && adj > 0.5 {
            // Still ensure next 12 groups aren't missed
        }
        lastPrefetchedGroupIdx = curG
        let upper = min(externalGroups.count, curG + 12)
        var toFetch: [(Int, String)] = []
        for gi in curG..<upper {
            if !externalGroups[gi].orig.isEmpty && externalGroups[gi].trans.isEmpty && !externalGroups[gi].isTranslating {
                externalGroups[gi].isTranslating = true
                toFetch.append((gi, externalGroups[gi].orig))
            }
        }
        lock.unlock()

        for (gi, orig) in toFetch {
            translateExternalGroup(index: gi, origText: orig)
        }
    }

    private func translateExternalGroup(index gi: Int, origText: String) {
        SubtitleTranslator.shared.translateToVietnamese(origText) { [weak self] translated in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let vi = translated?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.lock.lock()
            guard gi < self.externalGroups.count, self.externalGroups[gi].orig == origText else {
                self.lock.unlock()
                return
            }
            self.externalGroups[gi].isTranslating = false
            if !vi.isEmpty {
                self.externalGroups[gi].trans = vi
                let indices = self.externalGroups[gi].cueIndices
                let perCue = Self.splitGroupTranslation(vi, into: indices.map { self.externalCues[$0].orig })
                for (offset, cueIdx) in indices.enumerated() where cueIdx < self.externalCues.count {
                    self.externalCues[cueIdx].trans = perCue[offset]
                    self.externalCues[cueIdx].translationArrivedAt = now
                }
            }
            self.lock.unlock()
            if !vi.isEmpty {
                self.onTranslationReady?()
            }
        }
    }

    // MARK: - Unified 20Hz Active Display Lookup

    func activeDisplay(at timeSec: Double, userDelay: Double, mode: BilingualSubMode = BilingualSubMode.current) -> BilingualDisplayMatch? {
        let adj = timeSec - userDelay + Self.syncOffsetSec
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        defer { lock.unlock() }

        if !externalCues.isEmpty {
            return lookupActiveCue(in: &externalCues, isExternal: true, adjTime: adj, now: now, mode: mode)
        }
        if !embeddedCues.isEmpty {
            return lookupActiveCue(in: &embeddedCues, isExternal: false, adjTime: adj, now: now, mode: mode)
        }
        lastActiveCueKey = ""
        return nil
    }

    private func lookupActiveCue(
        in cues: inout [SubtitleCue],
        isExternal: Bool,
        adjTime: Double,
        now: CFAbsoluteTime,
        mode: BilingualSubMode
    ) -> BilingualDisplayMatch? {
        // Binary/reverse scan for active cue
        guard let idx = cues.lastIndex(where: { adjTime >= $0.start && adjTime <= $0.end }) else {
            lastActiveCueKey = ""
            return nil
        }

        if cues[idx].firstSeenAt == 0 {
            cues[idx].firstSeenAt = now
        }
        let elapsedSinceShown = now - cues[idx].firstSeenAt
        let orig = cues[idx].orig
        var trans = cues[idx].trans

        if trans.isEmpty, let cached = SubtitleTranslator.shared.cachedTranslation(for: orig) {
            trans = cached
            cues[idx].trans = cached
            cues[idx].translationArrivedAt = cues[idx].translationArrivedAt > 0 ? cues[idx].translationArrivedAt : now
        }

        // Atomic hold guard: wait up to 0.45s for an in-flight translation so EN + VI appear together
        if trans.isEmpty && mode != .origOnly && elapsedSinceShown < 0.45 {
            if isExternal, cues[idx].groupIndex >= 0, cues[idx].groupIndex < externalGroups.count {
                let gi = cues[idx].groupIndex
                if !externalGroups[gi].isTranslating && externalGroups[gi].trans.isEmpty {
                    externalGroups[gi].isTranslating = true
                    let groupOrig = externalGroups[gi].orig
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.translateExternalGroup(index: gi, origText: groupOrig)
                    }
                }
            } else if !isExternal {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    SubtitleTranslator.shared.translateToVietnamese(orig) { translated in
                        guard let self, let vi = translated, !vi.isEmpty else { return }
                        let doneAt = CFAbsoluteTimeGetCurrent()
                        self.lock.lock()
                        for i in self.embeddedCues.indices where self.embeddedCues[i].orig == orig && self.embeddedCues[i].trans.isEmpty {
                            self.embeddedCues[i].trans = vi
                            self.embeddedCues[i].translationArrivedAt = doneAt
                        }
                        self.lock.unlock()
                        self.onTranslationReady?()
                    }
                }
            }
            return nil
        }

        let shownTrans = trans.isEmpty ? (mode == .bilingual || mode == .transOnly ? "…" : "") : trans
        let key = "\(idx)|\(orig)|\(shownTrans)|\(mode.rawValue)"
        let isNew = (key != lastActiveCueKey)
        lastActiveCueKey = key

        var lagMs = -1
        if !trans.isEmpty && !cues[idx].didLogSync {
            if cues[idx].translationArrivedAt > 0 && cues[idx].translationArrivedAt <= cues[idx].firstSeenAt + 0.015 {
                lagMs = 0
            } else if cues[idx].translationArrivedAt > cues[idx].firstSeenAt {
                lagMs = Int(((cues[idx].translationArrivedAt - cues[idx].firstSeenAt) * 1000.0).rounded())
            } else {
                lagMs = 0
            }
            cues[idx].didLogSync = true
        }

        return BilingualDisplayMatch(orig: orig, trans: shownTrans, key: key, lagMs: lagMs, isNewDisplay: isNew)
    }

    // MARK: - Safari-Ported Sentence Grouping & Subtitle Parsers

    private static let sentAbbrevs: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc",
        "e.g", "i.e", "eg", "ie", "no", "vol", "fig", "pp", "al", "inc", "ltd",
        "u.s", "u.k", "a.m", "p.m", "tp", "ts", "ths", "pgs", "gs", "bs"
    ]

    static func flattenWhitespace(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.!?;:…%])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func estimateDuration(for text: String) -> Double {
        max(2.0, min(6.5, Double(text.count) / 14.0))
    }

    private static func isRealSentenceEndWord(_ word: String, nextWord: String?) -> Bool {
        let w = word.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return false }
        if w.hasSuffix("...") || w.hasSuffix("…") { return false }
        let strippedRight = w.replacingOccurrences(of: #"["'”’)\]]+$"#, with: "", options: .regularExpression)
        guard let lastCh = strippedRight.last, lastCh == "." || lastCh == "!" || lastCh == "?" else { return false }
        let core = strippedRight
            .replacingOccurrences(of: #"^["'“‘(\[]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[.!?…]+$"#, with: "", options: .regularExpression)
        guard !core.isEmpty else { return false }
        let lower = core.lowercased()
        if w.contains(".") {
            if sentAbbrevs.contains(lower) { return false }
            if core.count == 1, let first = core.first, first.isLetter { return false }
            if core.range(of: #"^([a-zA-Z]\.)+[a-zA-Z]$"#, options: .regularExpression) != nil { return false }
        }
        if let nw = nextWord {
            let trimmed = nw.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"^["'“‘(\[]+"#, with: "", options: .regularExpression)
            guard let ch = trimmed.first else { return false }
            if ch.isLowercase { return false }
        }
        return true
    }

    private static func cueEndsSentence(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let last = words.last else { return false }
        return isRealSentenceEndWord(last, nextWord: nil)
    }

    private static func cueStartsContinuation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"^["'“‘(\[]+"#, with: "", options: .regularExpression)
        guard let ch = trimmed.first else { return false }
        return ch.isLowercase
    }

    private static func expandCuesAtSentences(_ cues: [SubtitleCue]) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        for c in cues {
            let ws = c.orig.split(whereSeparator: \.isWhitespace).map(String.init)
            if ws.count < 2 {
                out.append(c)
                continue
            }
            var splitEnds: [Int] = []
            for wi in 0..<(ws.count - 1) {
                if isRealSentenceEndWord(ws[wi], nextWord: ws[wi + 1]) {
                    splitEnds.append(wi + 1)
                }
            }
            if splitEnds.isEmpty {
                out.append(c)
                continue
            }
            splitEnds.append(ws.count)
            let span = max(0.0, c.end - c.start)
            let totalChars = max(1, ws.reduce(0) { $0 + $1.count + 1 })
            var wStart = 0
            var charAcc = 0
            for wEnd in splitEnds {
                let slice = Array(ws[wStart..<wEnd])
                let sliceChars = slice.reduce(0) { $0 + $1.count + 1 }
                let segStart = c.start + span * (Double(charAcc) / Double(totalChars))
                charAcc += sliceChars
                let segEnd = c.start + span * (Double(charAcc) / Double(totalChars))
                out.append(SubtitleCue(
                    start: segStart,
                    end: max(segStart + 0.15, segEnd),
                    orig: slice.joined(separator: " "),
                    trans: ""
                ))
                wStart = wEnd
            }
        }
        return out
    }

    static func buildLogicalGroups(from rawCues: [SubtitleCue]) -> ([SubtitleCue], [LogicalSentenceGroup]) {
        var expanded = expandCuesAtSentences(rawCues)
        var groups: [LogicalSentenceGroup] = []
        var curIndices: [Int] = []
        var curStart: Double = 0
        var curEnd: Double = 0

        func flush() {
            guard !curIndices.isEmpty else { return }
            let joined = flattenWhitespace(curIndices.map { expanded[$0].orig }.joined(separator: " "))
            let gi = groups.count
            for idx in curIndices {
                expanded[idx].groupIndex = gi
            }
            groups.append(LogicalSentenceGroup(start: curStart, end: curEnd, cueIndices: curIndices, orig: joined))
            curIndices.removeAll()
        }

        for i in expanded.indices {
            let c = expanded[i]
            if curIndices.isEmpty {
                curIndices = [i]
                curStart = c.start
                curEnd = c.end
                continue
            }
            let prev = expanded[curIndices.last!]
            let gap = c.start - prev.end
            let mergedLen = curIndices.reduce(0) { $0 + expanded[$1].orig.count + 1 } + c.orig.count
            let prevEnds = cueEndsSentence(prev.orig) && !cueStartsContinuation(c.orig)
            if prevEnds || gap > 1.5 || (c.end - curStart) > 18.0 || mergedLen > 280 {
                flush()
                curIndices = [i]
                curStart = c.start
                curEnd = c.end
            } else {
                curIndices.append(i)
                curEnd = max(curEnd, c.end)
            }
        }
        flush()
        return (expanded, groups)
    }

    static func splitGroupTranslation(_ translated: String, into cueOrigs: [String]) -> [String] {
        let words = translated.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !cueOrigs.isEmpty else { return [] }
        if cueOrigs.count == 1 || words.isEmpty {
            return Array(repeating: "", count: cueOrigs.count - 1) + [words.joined(separator: " ")]
        }
        let weights = cueOrigs.map { max(1, $0.split(whereSeparator: \.isWhitespace).count) }
        let totalW = max(1, weights.reduce(0, +))
        var out: [String] = []
        var pos = 0
        for i in cueOrigs.indices {
            let take: Int
            if i == cueOrigs.count - 1 {
                take = max(0, words.count - pos)
            } else {
                let rawTake = Int((Double(words.count * weights[i]) / Double(totalW)).rounded())
                take = max(0, min(words.count - pos, rawTake))
            }
            out.append(words[pos..<(pos + take)].joined(separator: " "))
            pos += take
        }
        return out
    }

    static func parseSRTorVTT(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        for block in blocks {
            let lines = block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[arrowIdx].components(separatedBy: "-->")
            guard timeParts.count >= 2,
                  let start = parseTimestamp(timeParts[0]),
                  let end = parseTimestamp(timeParts[1]) else { continue }
            let body = lines[(arrowIdx + 1)...].joined(separator: " ")
            let cleaned = flattenWhitespace(SubtitleTranslator.cleanSubtitleText(body))
            guard !cleaned.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: max(start + 0.2, end), orig: cleaned, trans: ""))
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func parseASS(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        for line in normalized.components(separatedBy: "\n") {
            guard line.hasPrefix("Dialogue:") else { continue }
            let payload = String(line.dropFirst("Dialogue:".count))
            let fields = payload.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 10,
                  let start = parseTimestamp(fields[1]),
                  let end = parseTimestamp(fields[2]) else { continue }
            let rawBody = fields[9].replacingOccurrences(of: "\\N", with: " ").replacingOccurrences(of: "\\n", with: " ")
            let cleaned = flattenWhitespace(SubtitleTranslator.cleanSubtitleText(rawBody))
            guard !cleaned.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: max(start + 0.2, end), orig: cleaned, trans: ""))
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let token = raw.trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let commaFixed = token.replacingOccurrences(of: ",", with: ".")
        let comps = commaFixed.components(separatedBy: ":")
        if comps.count == 3, let h = Double(comps[0]), let m = Double(comps[1]), let s = Double(comps[2]) {
            return h * 3600.0 + m * 60.0 + s
        }
        if comps.count == 2, let m = Double(comps[0]), let s = Double(comps[1]) {
            return m * 60.0 + s
        }
        return nil
    }
}
