import XCTest
@testable import ZhuyinEngine

final class AccuracyRegressionTests: XCTestCase {
    var tempDirectoryURL: URL!
    var tempLexiconURL: URL!

    override func setUp() {
        super.setUp()
        tempDirectoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
        tempLexiconURL = tempDirectoryURL.appendingPathComponent("user_lexicon_accuracy.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectoryURL)
        super.tearDown()
    }

    private func makeCleanProductionEngine() -> ZhuyinEngine {
        return ZhuyinEngine.production(userLexiconURL: tempLexiconURL)
    }

    // MARK: - Reported Example & Full Vocabulary Coverage

    func testDaoDeJingExampleSentence() {
        let engine = makeCleanProductionEngine()
        // 道德經是一部經典名作
        let zhuyin = "ㄉㄠˋ ㄉㄜˊ ㄐㄧㄥ ㄕˋ ㄧ ㄅㄨˋ ㄐㄧㄥ ㄉㄧㄢˇ ㄇㄧㄥˊ ㄗㄨㄛˋ"
        let res = engine.decode(zhuyin: zhuyin, topK: 5)
        XCTAssertEqual(res.bestText, "道德經是一部經典名作")
        XCTAssertNotNil(engine.lexicon.unigramCosts["道德經"], "道德經 must be retained in ZYLX v2 full vocabulary")

        // Also test with natural sandhi tone ㄧˊ for 一部
        let sandhiZhuyin = "ㄉㄠˋ ㄉㄜˊ ㄐㄧㄥ ㄕˋ ㄧˊ ㄅㄨˋ ㄐㄧㄥ ㄉㄧㄢˇ ㄇㄧㄥˊ ㄗㄨㄛˋ"
        let sandhiRes = engine.decode(zhuyin: sandhiZhuyin, topK: 5)
        XCTAssertEqual(sandhiRes.bestText, "道德經是一部經典名作")
    }

    // MARK: - Traditional Chinese Confusion-Set Regression Corpus

    func testConfusionSetRegressionCorpus() {
        let engine = makeCleanProductionEngine()

        let cases: [(category: String, zhuyin: String, expected: String)] = [
            // 在 / 再
            ("在/再", "ㄗㄞˋ ㄖㄣˋ ㄏㄜˊ ㄨㄟˋ ㄓˋ", "在任何位置"),
            ("在/再", "ㄗㄞˋ ㄧ ㄘˋ", "再一次"),
            ("在/再", "ㄗㄞˋ ㄘˋ", "再次"),
            ("在/再", "ㄗㄞˋ ㄐㄧㄢˋ", "再見"),
            ("在/再", "ㄗㄞˋ ㄒㄩㄝˊ ㄒㄧㄠˋ", "在學校"),
            ("在/再", "ㄗㄞˋ ㄐㄧㄚ", "在家"),
            ("在/再", "ㄗㄞˋ ㄙㄨㄛˇ ㄧㄡˇ", "在所有"),

            // 的 / 得
            ("的/得", "ㄐㄩㄝˊ ㄉㄜ˙ ㄏㄣˇ ㄏㄠˇ", "覺得很好"),
            ("的/得", "ㄨㄛˇ ㄉㄜ˙ ㄆㄥˊ ㄧㄡˇ", "我的朋友"),
            ("的/得", "ㄐㄧˋ ㄉㄜ˙", "記得"),
            ("的/得", "ㄅㄧㄢˋ ㄉㄜ˙ ㄏㄣˇ ㄏㄠˇ", "變得很好"),
            ("的/得", "ㄓˊ ㄉㄜ˙", "值得"),

            // 部 / 步 (量詞搭配)
            ("部/步", "ㄕˋ ㄧ ㄅㄨˋ ㄉㄧㄢˋ ㄧㄥˇ", "是一部電影"),
            ("部/步", "ㄕˋ ㄧ ㄅㄨˋ ㄗㄨㄛˋ ㄆㄧㄣˇ", "是一部作品"),
            ("部/步", "ㄕˋ ㄧ ㄅㄨˋ ㄐㄧㄥ ㄉㄧㄢˇ", "是一部經典"),
            ("部/步", "ㄐㄧㄣˋ ㄧ ㄅㄨˋ", "進一步"),
            ("部/步", "ㄉㄧˋ ㄧ ㄅㄨˋ", "第一步"),
            ("部/步", "ㄅㄨˋ ㄈㄣˋ", "部分"),

            // 是 / 事 / 市 / 式
            ("是/事/市/式", "ㄓㄜˋ ㄐㄧㄢˋ ㄕˋ ㄏㄣˇ ㄓㄨㄥˋ ㄧㄠˋ", "這件事很重要"),
            ("是/事/市/式", "ㄕˋ ㄑㄧㄥˊ", "事情"),
            ("是/事/市/式", "ㄕˋ ㄔㄤˇ", "市場"),
            ("是/事/市/式", "ㄈㄤ ㄕˋ", "方式"),
            ("是/事/市/式", "ㄓㄥˋ ㄕˋ", "正式"),
            ("是/事/市/式", "ㄕˋ ㄕˊ", "事實"),

            // 作 / 做
            ("作/做", "ㄍㄨㄥ ㄗㄨㄛˋ", "工作"),
            ("作/做", "ㄗㄨㄛˋ ㄆㄧㄣˇ", "作品"),
            ("作/做", "ㄏㄜˊ ㄗㄨㄛˋ", "合作"),
            ("作/做", "ㄗㄨㄛˋ ㄈㄢˋ", "做飯"),
            ("作/做", "ㄗㄨㄛˋ ㄕˋ", "做事"),
            ("作/做", "ㄗㄨㄛˋ ㄨㄣˊ", "作文"),

            // 哪 / 那
            ("哪/那", "ㄋㄚˇ ㄌㄧˇ", "哪裡"),
            ("哪/那", "ㄋㄚˋ ㄌㄧˇ", "那裡"),
            ("哪/那", "ㄋㄚˋ ㄒㄧㄝ", "那些"),
            ("哪/那", "ㄋㄚˋ ㄇㄜ˙", "那麼"),

            // 因 / 應
            ("因/應", "ㄧㄣ ㄨㄟˋ", "因為"),
            ("因/應", "ㄧㄥ ㄍㄞ", "應該"),
            ("因/應", "ㄩㄢˊ ㄧㄣ", "原因"),
            ("因/應", "ㄧㄥ ㄩㄥˋ", "應用"),

            // 已 / 以
            ("已/以", "ㄧˇ ㄐㄧㄥ", "已經"),
            ("已/以", "ㄎㄜˇ ㄧˇ", "可以"),
            ("已/以", "ㄧˇ ㄑㄧㄢˊ", "以前"),
            ("已/以", "ㄧˇ ㄏㄡˋ", "以後"),
            ("已/以", "ㄧˇ ㄨㄟˊ", "以為"),
            ("已/以", "ㄦˊ ㄧˇ", "而已"),
        ]

        var passedChars = 0
        var totalChars = 0
        var passedSentences = 0
        var failures: [String] = []

        for item in cases {
            let decoded = engine.decode(zhuyin: item.zhuyin, topK: 1).bestText
            let expChars = Array(item.expected)
            let gotChars = Array(decoded)
            totalChars += expChars.count
            for (e, g) in zip(expChars, gotChars) where e == g {
                passedChars += 1
            }
            if decoded == item.expected {
                passedSentences += 1
            } else {
                failures.append("[\(item.category)] \(item.zhuyin): got '\(decoded)', expected '\(item.expected)'")
            }
        }

        let charAcc = Double(passedChars) / Double(max(1, totalChars)) * 100.0
        let sentAcc = Double(passedSentences) / Double(max(1, cases.count)) * 100.0
        print(String(format: "Regression Corpus Accuracy: chars=%.2f%% (%d/%d), sentences=%.2f%% (%d/%d)", charAcc, passedChars, totalChars, sentAcc, passedSentences, cases.count))
        for f in failures {
            print("  MISS: \(f)")
        }

        XCTAssertTrue(failures.isEmpty, "Regression corpus failures:\n" + failures.joined(separator: "\n"))
    }

    // MARK: - P0 Fix Verification: Bigram Cliff & Global Homophone Over-Boost

    func testSingleAccidentalBigramCannotHijackHighFrequencyWord() {
        let engine = makeCleanProductionEngine()
        let shi = Syllable(parsing: "ㄕˋ")!

        // Simulate accidentally selecting "事" after "經" once
        engine.learnHomophoneSelection(syllable: shi, word: "事", prevWord: "經")

        // Verify the bounded discount did NOT create a cliff overturning 是 (even after reload)
        let decodedNow = engine.decode(zhuyin: "ㄐㄧㄥ ㄕˋ ㄧ ㄅㄨˋ ㄐㄧㄥ ㄉㄧㄢˇ", topK: 1).bestText
        XCTAssertEqual(decodedNow, "經是一部經典", "A single accidental (經, 事) selection must not override '是'")

        engine.userLexicon.saveSync()
        let reloaded = ZhuyinEngine.production(userLexiconURL: tempLexiconURL)
        let decodedReloaded = reloaded.decode(zhuyin: "ㄐㄧㄥ ㄕˋ ㄧ ㄅㄨˋ ㄐㄧㄥ ㄉㄧㄢˇ", topK: 1).bestText
        XCTAssertEqual(decodedReloaded, "經是一部經典", "Reloaded single accidental (經, 事) must not override '是'")
    }

    func testSingleGlobalHomophonePickDoesNotHijackUnrelatedSentence() {
        let engine = makeCleanProductionEngine()
        let yue = Syllable(parsing: "ㄩㄝˋ")!

        // Simulate user selecting "越" once in isolation
        engine.learnHomophoneSelection(syllable: yue, word: "越")

        // Single-syllable lookup still honors MRU ("越" is #1)
        XCTAssertEqual(engine.candidates(for: [yue], maxCount: 3).first, "越")
        XCTAssertEqual(engine.decode(syllables: [yue], topK: 1).bestText, "越")

        // Multi-syllable context must NOT be globally hijacked into 越 when 月 clearly wins
        let res = engine.decode(zhuyin: "ㄨˇ ㄩㄝˋ ㄕˊ ㄅㄚ ㄖˋ", topK: 1)
        XCTAssertEqual(res.bestText, "五月十八日")
    }

    func testPolyphonicReadingHasZeroSpuriousSpatialPenalty() {
        let engine = makeCleanProductionEngine()
        let syl = Syllable(parsing: "ㄧˋ")!
        let lattice = engine.latticeBuilder.buildLattice(for: [syl])
        let yiNodes = lattice.allNodes.filter { $0.word == "一" }
        XCTAssertFalse(yiNodes.isEmpty)
        for node in yiNodes {
            XCTAssertEqual(node.spatialPenalty, 0.0, "Exact polyphonic reading must have zero spatialPenalty")
        }
    }

    // MARK: - P2 Verification: Right-Context Learning, Override Penalty, Decay & Top-K Reranking

    func testRightContextHomophoneLearningAndCandidates() {
        let engine = makeCleanProductionEngine()
        let bu = Syllable(parsing: "ㄅㄨˋ")!

        // User chooses "部" before "經典"
        engine.learnHomophoneSelection(syllable: bu, word: "部", nextWord: "經典")

        let rightMatches = engine.userLexicon.rightContextualHomophones(for: bu.raw, nextWord: "經典")
        XCTAssertEqual(rightMatches.first, "部")

        let entries = engine.candidatesWithSpan(for: [bu], startIndex: 0, nextWord: "經典", maxCount: 10)
        XCTAssertEqual(entries.first?.text, "部", "Right-context match should surface at top of candidate window")

        // Unrelated right context should not match
        XCTAssertTrue(engine.userLexicon.rightContextualHomophones(for: bu.raw, nextWord: "電影").isEmpty)
    }

    func testNegativeFeedbackDecaysRejectedTransition() {
        let engine = makeCleanProductionEngine()
        let s1 = Syllable(parsing: "ㄐㄧㄥ")!
        let s2 = Syllable(parsing: "ㄕˋ")!
        let items: [CompositionItem] = [.syllable(s1), .syllable(s2)]

        // First seed a wrong selection (經, 事)
        engine.learnHomophoneSelection(syllable: s2, word: "事", prevWord: "經")
        XCTAssertEqual(engine.userLexicon.data.bigramCounts["經|事"], 1)

        // Now user actively overrides the decoded second syllable to "是"
        // (simulating rejection of "事" if "事" was predicted)
        engine.userLexicon.recordOverridePenalty(prev: "經", rejected: "事")
        XCTAssertNil(engine.userLexicon.data.bigramCounts["經|事"], "Override penalty should decay stale positive count")
        XCTAssertEqual(engine.userLexicon.data.overridePenalties["經|事"], 1)

        engine.reloadUserLexicon()
        XCTAssertGreaterThan(engine.lexicon.overridePenalty(from: "經", to: "事"), 0.0)

        // Verify learnCommittedSentence records trigrams for 3 distinct words involving a user override
        let phraseSyls = Syllable.parseSequence("ㄉㄠˋ ㄉㄜˊ ㄐㄧㄥ ㄕˋ ㄧ ㄅㄨˋ")
        let phraseItems = phraseSyls.map { CompositionItem.syllable($0) }
        engine.learnCommittedSentence(items: phraseItems, committedText: "道德經是一部", userOverrides: [3: "是"])
        XCTAssertEqual(engine.userLexicon.data.trigramCounts["道德經|是|一部"], 1)
    }

    func testTimeDecayFactor() {
        let now = Date()
        let sixtyDaysAgo = now.addingTimeInterval(-60.0 * 86_400.0)
        let oneYearAgo = now.addingTimeInterval(-365.0 * 86_400.0)

        XCTAssertEqual(UserLexicon.decayFactor(lastUsed: now, now: now), 1.0, accuracy: 0.01)
        XCTAssertEqual(UserLexicon.decayFactor(lastUsed: sixtyDaysAgo, now: now, halfLifeDays: 60.0), 0.5, accuracy: 0.01)
        XCTAssertEqual(UserLexicon.decayFactor(lastUsed: oneYearAgo, now: now, halfLifeDays: 60.0), 0.1, accuracy: 0.01)
    }

    func testStaticLanguageModelLoaded() {
        let engine = makeCleanProductionEngine()
        guard let lm = engine.lexicon.staticLM else {
            XCTFail("Production lexicon should load ZYLX v2 StaticLanguageModel")
            return
        }
        XCTAssertGreaterThan(lm.bigramCount, 100_000)
        XCTAssertGreaterThan(lm.trigramCount, 100_000)
        XCTAssertNotNil(lm.bigramCost(from: "是", to: "一部"))
        XCTAssertNotNil(lm.bigramCost(from: "一部", to: "經典"))
        XCTAssertNotNil(lm.backoffWeight(for: "是"))
    }

    // MARK: - Regression: 新市政團隊上任 (Legacy userCost Scale Inversion & Ingestion Pollution)

    func testXinShiZhengTuanDuiShangRenAfterArticleIngestion() {
        let engine = makeCleanProductionEngine()
        let zhuyin = "ㄒㄧㄣ ㄕˋ ㄓㄥˋ ㄊㄨㄢˊ ㄉㄨㄟˋ ㄕㄤˋ ㄖㄣˋ"
        XCTAssertEqual(engine.decode(zhuyin: zhuyin, topK: 1).bestText, "新市政團隊上任")

        let article = """
        籌組新市政團隊，新市政團隊積極規劃市政工作。
        市府團隊與所有同仁共同推動市政，期盼團隊上任後市政持續向前。
        市政團隊上任後，面對各種挑戰，大家對市政與對社會都有信心，並組團交流。
        """
        let batch = engine.ingestArticle(text: article, sourceName: "市政新聞.txt", mode: .autoImport)

        // Bulk article ingestion must not pollute globalHomophones
        XCTAssertTrue(engine.userLexicon.data.globalHomophones.isEmpty)
        XCTAssertTrue(batch.globalHomophoneDeltas.isEmpty)

        // Existing base vocabulary words must stay close to base cost (bounded discount <= 1.2)
        if let baseShiZheng = engine.lexicon.baseUnigramCost(for: "市政"),
           let effShiZheng = engine.lexicon.unigramCosts["市政"] {
            XCTAssertLessThanOrEqual(baseShiZheng - effShiZheng, ModelBlender.maxKnownWordDiscount + 0.001)
        }
        if let baseTuanDui = engine.lexicon.baseUnigramCost(for: "團隊"),
           let effTuanDui = engine.lexicon.unigramCosts["團隊"] {
            XCTAssertLessThanOrEqual(baseTuanDui - effTuanDui, ModelBlender.maxKnownWordDiscount + 0.001)
        }

        let res = engine.decode(zhuyin: zhuyin, topK: 3)
        XCTAssertEqual(res.bestText, "新市政團隊上任", "Article ingestion must not invert scores into 心市政團對上任: \(res.candidates)")
    }

    func testLegacySmashedUserLexiconHealedOnLoad() throws {
        // Reproduce the exact legacy user_lexicon.json conditions that caused 新市政團隊上任 -> 心市政團對上任
        let legacyJSON = """
        {
          "version": 2,
          "isLearningPaused": false,
          "userWords": {
            "市政": { "word": "市政", "syllablesRaw": ["ㄕˋ", "ㄓㄥˋ"], "count": 6, "lastUsed": "2026-12-26T03:28:52Z", "userCost": 1.924 },
            "團隊": { "word": "團隊", "syllablesRaw": ["ㄊㄨㄢˊ", "ㄉㄨㄟˋ"], "count": 6, "lastUsed": "2026-12-26T03:28:52Z", "userCost": 1.924 },
            "上任": { "word": "上任", "syllablesRaw": ["ㄕㄤˋ", "ㄖㄣˋ"], "count": 3, "lastUsed": "2026-12-26T03:28:52Z", "userCost": 2.176 }
          },
          "pendingWords": {},
          "contextualHomophones": {},
          "globalHomophones": {
            "ㄒㄧㄣ": { "新": 16, "心": 2, "欣": 2 },
            "ㄊㄨㄢˊ": { "團": 3 },
            "ㄉㄨㄟˋ": { "對": 9, "隊": 1 }
          },
          "recentHomophones": {},
          "bigramCounts": {
            "新|市政": 3,
            "市政|團隊": 3,
            "團隊|上任": 1,
            "新市政|團隊": 3,
            "市政團隊|上任": 1
          },
          "lastModified": "2026-12-26T03:28:52Z"
        }
        """
        try legacyJSON.data(using: .utf8)!.write(to: tempLexiconURL)

        let engine = makeCleanProductionEngine()
        let res = engine.decode(zhuyin: "ㄒㄧㄣ ㄕˋ ㄓㄥˋ ㄊㄨㄢˊ ㄉㄨㄟˋ ㄕㄤˋ ㄖㄣˋ", topK: 3)
        XCTAssertEqual(res.bestText, "新市政團隊上任", "Legacy smashed userCost must be healed on load: \(res.candidates)")

        // Pseudo-trigram keys whose prev word is not in vocabulary must not be injected as Viterbi bigrams
        XCTAssertNil(engine.lexicon.bigramCosts[BigramKey(prev: "新市政", next: "團隊")])
        XCTAssertNil(engine.lexicon.bigramCosts[BigramKey(prev: "市政團隊", next: "上任")])

        // Boosting an unseen bigram (團隊 -> 上任) must remain strictly cheaper than its own unseen backoff
        let boostedTrans = engine.lexicon.transitionCost(from: "團隊", to: "上任")
        let ownBackoff = (engine.lexicon.unigramCosts["上任"] ?? 0) + engine.lexicon.backoffWeight(for: "團隊")
        XCTAssertLessThan(boostedTrans, ownBackoff)
    }
}
