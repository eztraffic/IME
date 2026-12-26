import Foundation

/// A word candidate in the lexicon.
public struct WordEntry: Sendable, Hashable {
    public let word: String
    public let syllables: [Syllable]
    /// Negative Log-Likelihood cost: -ln(P(w))
    public let unigramCost: Double

    public init(word: String, syllables: [Syllable], unigramCost: Double) {
        self.word = word
        self.syllables = syllables
        self.unigramCost = unigramCost
    }
}

/// Key representing a bigram transition: (prevWord, nextWord).
public struct BigramKey: Hashable, Sendable {
    public let prev: String
    public let next: String

    public init(prev: String, next: String) {
        self.prev = prev
        self.next = next
    }
}

/// Key representing a trigram transition: (prev2Word, prev1Word, nextWord).
public struct TrigramKey: Hashable, Sendable {
    public let prev2: String
    public let prev1: String
    public let next: String

    public init(prev2: String, prev1: String, next: String) {
        self.prev2 = prev2
        self.prev1 = prev1
        self.next = next
    }
}

/// Compact CSR-backed static language model loaded from `ZYLX` v2 binary files.
/// Enables fast cold loading (< 100ms for 100k+ entries and 200k+ bigrams) and zero-allocation binary-search lookups.
public final class StaticLanguageModel: @unchecked Sendable {
    public let wordToID: [String: UInt32]
    public let stringCount: Int

    // CSR Bigrams: row index = prevId, sorted by nextId within each row
    public let bigramRowOffsets: [UInt32]
    public let bigramNextIDs: [UInt32]
    public let bigramCosts: [Float32]

    // Per-prevId backoff penalty alpha(prev) = -ln(lambda(prev)); negative value means absent
    public let backoffWeights: [Float32]

    // CSR Trigrams: row index = binary-searched index in `trigramContextKeys` (packed UInt64: prev2Id << 32 | prev1Id)
    public let trigramContextKeys: [UInt64]
    public let trigramRowOffsets: [UInt32]
    public let trigramNextIDs: [UInt32]
    public let trigramCosts: [Float32]

    public var bigramCount: Int { bigramNextIDs.count }
    public var trigramCount: Int { trigramNextIDs.count }

    public init(
        wordToID: [String: UInt32],
        stringCount: Int,
        bigramRowOffsets: [UInt32],
        bigramNextIDs: [UInt32],
        bigramCosts: [Float32],
        backoffWeights: [Float32],
        trigramContextKeys: [UInt64],
        trigramRowOffsets: [UInt32],
        trigramNextIDs: [UInt32],
        trigramCosts: [Float32]
    ) {
        self.wordToID = wordToID
        self.stringCount = stringCount
        self.bigramRowOffsets = bigramRowOffsets
        self.bigramNextIDs = bigramNextIDs
        self.bigramCosts = bigramCosts
        self.backoffWeights = backoffWeights
        self.trigramContextKeys = trigramContextKeys
        self.trigramRowOffsets = trigramRowOffsets
        self.trigramNextIDs = trigramNextIDs
        self.trigramCosts = trigramCosts
    }

    @inline(__always)
    public func wordID(for word: String) -> UInt32? {
        return wordToID[word]
    }

    @inline(__always)
    public func bigramCost(prevID: UInt32, nextID: UInt32) -> Double? {
        let p = Int(prevID)
        guard p + 1 < bigramRowOffsets.count else { return nil }
        var lo = Int(bigramRowOffsets[p])
        var hi = Int(bigramRowOffsets[p + 1]) - 1
        while lo <= hi {
            let mid = (lo + hi) &>> 1
            let val = bigramNextIDs[mid]
            if val == nextID {
                return Double(bigramCosts[mid])
            } else if val < nextID {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return nil
    }

    @inline(__always)
    public func bigramCost(from prevWord: String, to nextWord: String) -> Double? {
        guard let p = wordToID[prevWord], let n = wordToID[nextWord] else { return nil }
        return bigramCost(prevID: p, nextID: n)
    }

    @inline(__always)
    public func backoffWeight(prevID: UInt32) -> Double? {
        let p = Int(prevID)
        guard p < backoffWeights.count else { return nil }
        let w = backoffWeights[p]
        return w >= 0 ? Double(w) : nil
    }

    @inline(__always)
    public func backoffWeight(for prevWord: String) -> Double? {
        guard let p = wordToID[prevWord] else { return nil }
        return backoffWeight(prevID: p)
    }

    @inline(__always)
    public func trigramCost(prev2ID: UInt32, prev1ID: UInt32, nextID: UInt32) -> Double? {
        guard !trigramContextKeys.isEmpty else { return nil }
        let ctxKey = (UInt64(prev2ID) &<< 32) | UInt64(prev1ID)
        var lo = 0
        var hi = trigramContextKeys.count - 1
        var row = -1
        while lo <= hi {
            let mid = (lo + hi) &>> 1
            let key = trigramContextKeys[mid]
            if key == ctxKey {
                row = mid
                break
            } else if key < ctxKey {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard row >= 0, row + 1 < trigramRowOffsets.count else { return nil }
        var nLo = Int(trigramRowOffsets[row])
        var nHi = Int(trigramRowOffsets[row + 1]) - 1
        while nLo <= nHi {
            let mid = (nLo + nHi) &>> 1
            let val = trigramNextIDs[mid]
            if val == nextID {
                return Double(triCostAt(mid))
            } else if val < nextID {
                nLo = mid + 1
            } else {
                nHi = mid - 1
            }
        }
        return nil
    }

    @inline(__always)
    private func triCostAt(_ idx: Int) -> Float32 {
        return trigramCosts[idx]
    }

    @inline(__always)
    public func trigramCost(prev2: String, prev1: String, next: String) -> Double? {
        guard let p2 = wordToID[prev2], let p1 = wordToID[prev1], let n = wordToID[next] else { return nil }
        return trigramCost(prev2ID: p2, prev1ID: p1, nextID: n)
    }
}

/// Manages vocabulary entries and statistical language model costs.
public final class Lexicon: @unchecked Sendable {
    public static let sentenceStart = "<s>"
    public static let sentenceEnd = "</s>"

    /// All word entries.
    public private(set) var entries: [WordEntry] = []

    /// Unigram cost dictionary for fast lookup.
    public private(set) var unigramCosts: [String: Double] = [:]

    /// Dynamic/mock bigram transition costs: -ln(P(next | prev)). Overrides `staticLM` when present.
    public private(set) var bigramCosts: [BigramKey: Double] = [:]

    /// Dynamic/user trigram transition costs: -ln(P(next | prev2, prev1)). Overrides `staticLM` when present.
    public private(set) var trigramCosts: [TrigramKey: Double] = [:]

    /// Dynamic per-word backoff weights alpha(prev). Overrides `staticLM` when present.
    public private(set) var backoffWeights: [String: Double] = [:]

    /// Mild negative-feedback penalties for user-rejected (prevWord, word) pairs.
    public private(set) var overridePenalties: [BigramKey: Double] = [:]

    /// Optional compact CSR-backed static language model loaded from `ZYLX` v2 binary files.
    public let staticLM: StaticLanguageModel?

    /// Whether unigram/bigram costs are on the unshifted `-ln(P)` scale (true for ZYLX v2 production lexicons).
    public var isUnshiftedLogProbScale: Bool {
        return staticLM != nil
    }

    /// Default penalty added to unigram cost when a bigram transition and per-word backoff weight are missing.
    public var backoffPenalty: Double = 3.5

    /// Cost for unseen single-character out-of-vocabulary fallback.
    public var oovCost: Double = 15.0

    /// Snapshot of initial base lexicon state prior to dynamic user learning adjustments.
    private var baseEntryCount: Int = 0
    private var baseUnigramCosts: [String: Double] = [:]
    private var baseBigramCosts: [BigramKey: Double] = [:]
    private var baseTrigramCosts: [TrigramKey: Double] = [:]
    private var baseBackoffWeights: [String: Double] = [:]
    private var baseOverridePenalties: [BigramKey: Double] = [:]

    public init() {
        self.staticLM = nil
        loadDefaultLexicon()
        captureBaseSnapshot()
    }

    public init(
        entries: [WordEntry],
        bigrams: [BigramKey: Double],
        backoffPenalty: Double = 3.5,
        staticLM: StaticLanguageModel? = nil,
        unigramCostsOverride: [String: Double]? = nil
    ) {
        self.entries = entries
        self.bigramCosts = bigrams
        self.backoffPenalty = backoffPenalty
        self.staticLM = staticLM
        if let prebuilt = unigramCostsOverride {
            self.unigramCosts = prebuilt
        } else {
            self.unigramCosts.reserveCapacity(entries.count)
            for entry in entries {
                if let existing = self.unigramCosts[entry.word] {
                    self.unigramCosts[entry.word] = min(existing, entry.unigramCost)
                } else {
                    self.unigramCosts[entry.word] = entry.unigramCost
                }
            }
        }
        captureBaseSnapshot()
    }

    /// Captures the current lexicon state as the clean baseline snapshot.
    public func captureBaseSnapshot() {
        self.baseEntryCount = self.entries.count
        self.baseUnigramCosts = self.unigramCosts
        self.baseBigramCosts = self.bigramCosts
        self.baseTrigramCosts = self.trigramCosts
        self.baseBackoffWeights = self.backoffWeights
        self.baseOverridePenalties = self.overridePenalties
    }

    /// Restores entries, unigramCosts, bigramCosts, trigramCosts, backoffWeights, and overridePenalties to the initial base snapshot.
    public func resetToBase() {
        if entries.count > baseEntryCount {
            entries.removeSubrange(baseEntryCount..<entries.count)
        }
        unigramCosts = baseUnigramCosts
        bigramCosts = baseBigramCosts
        trigramCosts = baseTrigramCosts
        backoffWeights = baseBackoffWeights
        overridePenalties = baseOverridePenalties
    }

    /// Loads a production lexicon from a binary file at `url`, or automatically finds `lexicon.bin`.
    public static func loadProduction(from url: URL? = nil) throws -> Lexicon {
        let targetURL: URL
        if let url = url {
            targetURL = url
        } else if let foundURL = BinaryLexiconReader.findDefaultBinaryURL() {
            targetURL = foundURL
        } else {
            throw BinaryLexiconReader.LexiconError.fileNotFound
        }

        let data = try Data(contentsOf: targetURL, options: .mappedIfSafe)
        return try BinaryLexiconReader.read(from: data)
    }

    /// Loads a binary lexicon from in-memory Data.
    public static func loadBinary(from data: Data) throws -> Lexicon {
        return try BinaryLexiconReader.read(from: data)
    }

    /// Returns the backoff weight alpha(prev) used when a bigram (prev, next) is unseen.
    @inline(__always)
    public func backoffWeight(for prevWord: String) -> Double {
        if let dynamic = backoffWeights[prevWord] {
            return dynamic
        }
        if let staticW = staticLM?.backoffWeight(for: prevWord) {
            return staticW
        }
        return backoffPenalty
    }

    /// Returns the raw bigram cost if explicitly present in either dynamic `bigramCosts` or `staticLM`.
    @inline(__always)
    public func bigramCost(from prevWord: String, to nextWord: String) -> Double? {
        if !bigramCosts.isEmpty, let dynamic = bigramCosts[BigramKey(prev: prevWord, next: nextWord)] {
            return dynamic
        }
        return staticLM?.bigramCost(from: prevWord, to: nextWord)
    }

    /// Returns whether an explicit bigram transition exists in dynamic overrides or `staticLM`.
    @inline(__always)
    public func hasBigram(from prevWord: String, to nextWord: String) -> Bool {
        return bigramCost(from: prevWord, to: nextWord) != nil
    }

    /// Returns the raw trigram cost if explicitly present in dynamic `trigramCosts` or `staticLM`.
    @inline(__always)
    public func trigramCost(prev2: String, prev1: String, next: String) -> Double? {
        if !trigramCosts.isEmpty, let dynamic = trigramCosts[TrigramKey(prev2: prev2, prev1: prev1, next: next)] {
            return dynamic
        }
        return staticLM?.trigramCost(prev2: prev2, prev1: prev1, next: next)
    }

    /// Returns the mild negative-feedback penalty for a user-rejected (prevWord, nextWord) transition.
    @inline(__always)
    public func overridePenalty(from prevWord: String, to nextWord: String) -> Double {
        guard !overridePenalties.isEmpty else { return 0.0 }
        return overridePenalties[BigramKey(prev: prevWord, next: nextWord)] ?? 0.0
    }

    /// Calculates transition cost from `prevWord` to `nextWord`, optionally using a syllable-specific `targetUnigramCost`.
    public func transitionCost(from prevWord: String, to nextWord: String, targetUnigramCost: Double? = nil) -> Double {
        let penalty = overridePenalty(from: prevWord, to: nextWord)

        if let cost = bigramCost(from: prevWord, to: nextWord) {
            return cost + penalty
        }

        // If nextWord is end of sentence and no explicit bigram exists, return small default
        if nextWord == Self.sentenceEnd {
            return 1.0
        }

        // At buffer start <s> with no explicit bigram, use unigram cost directly (no backoff penalty).
        if prevWord == Self.sentenceStart {
            if let specificCost = targetUnigramCost {
                return specificCost + penalty
            }
            if let unigram = unigramCosts[nextWord] {
                return unigram + penalty
            }
            return oovCost + penalty
        }

        // Backoff: reading-specific or word-level unigram cost + per-word backoff weight
        let alpha = backoffWeight(for: prevWord)
        if let specificCost = targetUnigramCost {
            return specificCost + alpha + penalty
        }
        if let unigram = unigramCosts[nextWord] {
            return unigram + alpha + penalty
        }

        // Unseen word fallback
        return oovCost + alpha + penalty
    }

    /// Adds a word entry to the lexicon.
    public func addEntry(_ entry: WordEntry) {
        entries.append(entry)
        if let existing = unigramCosts[entry.word] {
            unigramCosts[entry.word] = min(existing, entry.unigramCost)
        } else {
            unigramCosts[entry.word] = entry.unigramCost
        }
    }

    /// Dynamically adjusts or overrides the unigram cost for a word.
    public func adjustUnigramCost(word: String, newCost: Double) {
        if let existing = unigramCosts[word] {
            unigramCosts[word] = min(existing, newCost)
        } else {
            unigramCosts[word] = newCost
        }
    }

    /// Boosts a word by reducing its unigram cost (increasing its likelihood).
    public func boostWordCost(word: String, discount: Double = 3.0, floor: Double = 1.0) {
        let current = unigramCosts[word] ?? 5.0
        let updated = max(floor, current - discount)
        unigramCosts[word] = updated
    }

    /// Boosts a word relative to its clean base unigram cost, capping the total discount so rare words
    /// cannot permanently override high-frequency characters across unrelated sentences.
    public func boostWordCostRelative(word: String, discount: Double, maxDiscount: Double = 0.75, floor: Double = 1.8) {
        let baseline = baseUnigramCosts[word] ?? unigramCosts[word] ?? 5.0
        let boundedDiscount = min(max(0.0, discount), maxDiscount)
        let target = max(floor, baseline - boundedDiscount)
        if let current = unigramCosts[word] {
            unigramCosts[word] = min(current, target)
        } else {
            unigramCosts[word] = target
        }
    }

    /// Adds a dynamic bigram transition.
    public func addBigram(prev: String, next: String, cost: Double) {
        bigramCosts[BigramKey(prev: prev, next: next)] = cost
    }

    /// Adds a dynamic trigram transition.
    public func addTrigram(prev2: String, prev1: String, next: String, cost: Double) {
        trigramCosts[TrigramKey(prev2: prev2, prev1: prev1, next: next)] = cost
    }

    /// Records a mild negative-feedback penalty when the user rejects `next` after `prev`.
    public func addOverridePenalty(prev: String, next: String, penalty: Double) {
        guard penalty > 0 else { return }
        let key = BigramKey(prev: prev, next: next)
        overridePenalties[key] = max(overridePenalties[key] ?? 0.0, penalty)
    }

    /// Returns the clean baseline unigram cost for `word` prior to dynamic user learning adjustments, if present.
    @inline(__always)
    public func baseUnigramCost(for word: String) -> Double? {
        return baseUnigramCosts[word]
    }

    /// Computes the clean baseline transition cost before dynamic user boosts (avoiding any hardcoded 4.0 cliff).
    /// When no static bigram exists, uses the current bounded `unigramCosts[next]` so a learned bigram
    /// can never be priced higher than its own unseen backoff transition.
    private func baselineBigramCost(prev: String, next: String) -> Double {
        let key = BigramKey(prev: prev, next: next)
        if let base = baseBigramCosts[key] {
            return base
        }
        if let staticCost = staticLM?.bigramCost(from: prev, to: next) {
            return staticCost
        }
        let unigram = unigramCosts[next] ?? baseUnigramCosts[next] ?? oovCost
        return unigram + backoffWeight(for: prev)
    }

    /// Boosts a bigram transition relative to its true baseline cost (eliminating the hardcoded 4.0 backoff cliff).
    public func boostBigram(prev: String, next: String, discount: Double = 1.5, floor: Double = 0.5) {
        let key = BigramKey(prev: prev, next: next)
        let current = bigramCosts[key] ?? baselineBigramCost(prev: prev, next: next)
        bigramCosts[key] = max(floor, current - discount)
    }

    /// Boosts a bigram transition with a bounded discount relative to its clean baseline cost,
    /// ensuring a single accidental selection cannot hijack high-frequency core vocabulary.
    public func boostBigramRelative(prev: String, next: String, discount: Double, maxDiscount: Double = 1.6, floor: Double = 0.8) {
        let key = BigramKey(prev: prev, next: next)
        let baseline = baselineBigramCost(prev: prev, next: next)
        let boundedDiscount = min(max(0.0, discount), maxDiscount)
        let target = max(floor, baseline - boundedDiscount)
        if let current = bigramCosts[key] {
            bigramCosts[key] = min(current, target)
        } else {
            bigramCosts[key] = target
        }
    }

    /// Boosts a trigram transition relative to its clean baseline cost (falling back to bigram baseline when unseen).
    public func boostTrigramRelative(prev2: String, prev1: String, next: String, discount: Double, maxDiscount: Double = 1.5, floor: Double = 0.6) {
        let key = TrigramKey(prev2: prev2, prev1: prev1, next: next)
        let baseline = baseTrigramCosts[key]
            ?? staticLM?.trigramCost(prev2: prev2, prev1: prev1, next: next)
            ?? baselineBigramCost(prev: prev1, next: next)
        let boundedDiscount = min(max(0.0, discount), maxDiscount)
        let target = max(floor, baseline - boundedDiscount)
        if let current = trigramCosts[key] {
            trigramCosts[key] = min(current, target)
        } else {
            trigramCosts[key] = target
        }
    }

    // MARK: - Built-in High Quality Mock Corpus
    private func loadDefaultLexicon() {
        let rawEntries: [(String, String, Double)] = [
            // High frequency phrases
            ("今天", "ㄐㄧㄣ ㄊㄧㄢ", 3.0),
            ("金天", "ㄐㄧㄣ ㄊㄧㄢ", 9.0),
            ("天氣", "ㄊㄧㄢ ㄑㄧˋ", 3.2),
            ("很好", "ㄏㄣˇ ㄏㄠˇ", 3.0),
            ("學校", "ㄒㄩㄝˊ ㄒㄧㄠˋ", 3.2),
            ("申請", "ㄕㄣ ㄑㄧㄥˇ", 3.4),
            ("再見", "ㄗㄞˋ ㄐㄧㄢˋ", 3.0),
            ("明天", "ㄇㄧㄥˊ ㄊㄧㄢ", 3.3),
            ("昨天", "ㄗㄨㄛˊ ㄊㄧㄢ", 3.5),
            ("大家", "ㄉㄚˋ ㄐㄧㄚ", 3.2),
            ("同學", "ㄊㄨㄥˊ ㄒㄩㄝˊ", 3.4),
            ("老師", "ㄌㄠˇ ㄕ", 3.2),
            ("朋友", "ㄆㄥˊ ㄧㄡˇ", 3.3),
            ("吃飯", "ㄔ ㄈㄢˋ", 3.6),
            ("高興", "ㄍㄠ ㄒㄧㄥˋ", 3.5),
            ("台灣", "ㄊㄞˊ ㄨㄢ", 3.2),
            ("台北", "ㄊㄞˊ ㄅㄟˇ", 3.3),
            ("電腦", "ㄉㄧㄢˋ ㄋㄠˇ", 3.5),
            ("程式", "ㄔㄥˊ ㄕˋ", 3.4),
            ("語言", "ㄩˇ ㄧㄢˊ", 3.5),
            ("開始", "ㄎㄞ ㄕˇ", 3.4),
            ("結束", "ㄐㄧㄝˊ ㄕㄨˋ", 3.6),
            ("可以", "ㄎㄜˇ ㄧˇ", 3.0),
            ("知道", "ㄓ ㄉㄠˋ", 3.1),
            ("現在", "ㄒㄧㄢˋ ㄗㄞˋ", 3.0),
            ("如果", "ㄖㄨˊ ㄍㄨㄛˇ", 3.4),

            // Single characters & function words
            ("我", "ㄨㄛˇ", 1.8),
            ("你", "ㄋㄧˇ", 2.0),
            ("他", "ㄊㄚ", 2.2),
            ("她", "ㄊㄚ", 2.5),
            ("它", "ㄊㄚ", 3.2),
            ("在", "ㄗㄞˋ", 2.0),
            ("再", "ㄗㄞˋ", 2.8),
            ("的", "˙ㄉㄜ", 1.2),
            ("了", "˙ㄌㄜ", 1.6),
            ("是", "ㄕˋ", 1.8),
            ("有", "ㄧㄡˇ", 2.0),
            ("好", "ㄏㄠˇ", 2.4),
            ("很", "ㄏㄣˇ", 2.5),
            ("也", "ㄧㄝˇ", 2.6),
            ("都", "ㄉㄡ", 2.5),
            ("就", "ㄐㄧㄡˋ", 2.4),
            ("去", "ㄑㄩˋ", 2.4),
            ("來", "ㄌㄞˊ", 2.5),
            ("要", "ㄧㄠˋ", 2.3),
            ("看", "ㄎㄢˋ", 2.8),
            ("說", "ㄕㄨㄛ", 2.6),
            ("想", "ㄒㄧㄤˇ", 2.7),
            ("做", "ㄗㄨㄛˋ", 2.7),
            ("作", "ㄗㄨㄛˋ", 3.0),

            // Single character parts of homophones
            ("今", "ㄐㄧㄣ", 4.2),
            ("金", "ㄐㄧㄣ", 4.5),
            ("斤", "ㄐㄧㄣ", 5.0),
            ("天", "ㄊㄧㄢ", 3.5),
            ("氣", "ㄑㄧˋ", 4.0),
            ("見", "ㄐㄧㄢˋ", 3.2),
            ("學", "ㄒㄩㄝˊ", 3.4),
            ("校", "ㄒㄧㄠˋ", 3.8),
            ("申", "ㄕㄣ", 4.5),
            ("身", "ㄕㄣ", 4.0),
            ("深", "ㄕㄣ", 4.3),
            ("請", "ㄑㄧㄥˇ", 3.3),
            ("晴", "ㄑㄧㄥˊ", 4.2),
            ("情", "ㄑㄧㄥˊ", 3.8)
        ]

        for (word, zhuyin, cost) in rawEntries {
            let syllables = Syllable.parseSequence(zhuyin)
            addEntry(WordEntry(word: word, syllables: syllables, unigramCost: cost))
        }

        // Transitions
        let transitions: [(String, String, Double)] = [
            // Sentence starts
            (Self.sentenceStart, "今天", 2.0),
            (Self.sentenceStart, "金天", 9.5),
            (Self.sentenceStart, "我", 1.8),
            (Self.sentenceStart, "你", 2.0),
            (Self.sentenceStart, "大家", 2.4),
            (Self.sentenceStart, "現在", 2.2),
            (Self.sentenceStart, "如果", 2.5),

            // "今天天氣很好"
            ("今天", "天氣", 1.4),
            ("金天", "天氣", 10.0),
            ("天氣", "很好", 1.1),
            ("很好", Self.sentenceEnd, 1.0),

            // "我在學校", "我在申請學校"
            ("我", "在", 1.3),
            ("我", "再", 8.0),
            ("在", "學校", 1.2),
            ("再", "學校", 9.0),
            ("在", "申請", 1.4),
            ("再", "申請", 8.5),
            ("申請", "學校", 1.2),
            ("學校", Self.sentenceEnd, 1.0),

            // "再見"
            ("再", "見", 1.0),
            ("在", "見", 8.5),
            ("再見", Self.sentenceEnd, 1.0),

            // General transitions
            ("在", "這裡", 1.5),
            // 介詞「在」+ 限定詞/處所 vs 副詞「再」+ 次數
            ("在", "任何", 1.0),
            ("再", "任何", 9.5),
            ("在", "所有", 1.2),
            ("再", "所有", 9.0),
            ("在", "每個", 1.2),
            ("再", "每個", 9.0),
            ("在", "哪裡", 1.2),
            ("再", "哪裡", 9.0),
            ("任何", "位置", 1.5),
            ("任何", "地方", 1.5),
            ("再", "一次", 1.0),
            ("在", "一次", 9.5),
            ("再", "次", 1.2),
            ("在", "次", 9.5),
            // 「的」 vs 「得」
            ("覺", "得", 1.0),
            ("覺", "的", 9.5),
            ("覺得", "很好", 1.2),
            ("記", "得", 1.0),
            ("記", "的", 9.5),
            ("變", "得", 1.1),
            ("變", "的", 9.0),
            ("我", "的", 1.1),
            ("我", "得", 8.5),
            ("你", "的", 1.1),
            ("好", "的", 1.2),
            ("真", "的", 1.2),
            ("的", "字", 1.8),
            ("字", "是否", 2.0),
            ("在", "看", 2.0),
            ("在", "做", 2.0),
            ("我", "想", 1.8),
            ("我", "要", 1.7),
            ("很", "好", 1.5),
            ("很", "高興", 1.6),
            ("高興", Self.sentenceEnd, 1.0),
            ("大家", "好", 1.2),
            ("同學", "們", 1.5),
            ("老師", "好", 1.2),
            ("程式", "語言", 1.3),
            ("電腦", "程式", 1.5)
        ]

        for (prev, next, cost) in transitions {
            addBigram(prev: prev, next: next, cost: cost)
        }
    }
}
