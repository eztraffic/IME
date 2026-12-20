import Foundation

/// Lightweight second-pass reranker operating on Viterbi Top-K candidate paths.
/// Refines ranking using interpolated Trigram LM probabilities, user right-context preferences,
/// and mild curated collocation tie-breakers while keeping total latency well under 1 ms.
public final class TopKReranker: @unchecked Sendable {
    public let lexicon: Lexicon

    /// Interpolation weight applied to `(trigramCost - bigramCost)` deltas.
    public var trigramWeight: Double

    /// Maximum absolute trigram adjustment per token position to prevent rare trigrams from dominating.
    public var maxTrigramDeltaPerToken: Double

    /// Mild tie-breaker bonus when a word pair matches `CollocationTable`.
    public var collocationBonus: Double

    public init(
        lexicon: Lexicon,
        trigramWeight: Double = 0.65,
        maxTrigramDeltaPerToken: Double = 1.8,
        collocationBonus: Double = 0.25
    ) {
        self.lexicon = lexicon
        self.trigramWeight = trigramWeight
        self.maxTrigramDeltaPerToken = maxTrigramDeltaPerToken
        self.collocationBonus = collocationBonus
    }

    /// Reranks Viterbi Top-K candidate paths and returns the top `topK` results sorted by ascending rescored cost.
    public func rerank(
        candidates: [CandidatePath],
        userLexicon: UserLexicon? = nil,
        topK: Int = 3
    ) -> [CandidatePath] {
        guard candidates.count > 1 else {
            return Array(candidates.prefix(topK))
        }

        let hasTrigrams = (lexicon.staticLM?.trigramCount ?? 0) > 0 || !lexicon.trigramCosts.isEmpty
        let hasRightCtx = !(userLexicon?.data.rightContextualHomophones.isEmpty ?? true)

        var rescored = [(path: CandidatePath, score: Double)]()
        rescored.reserveCapacity(candidates.count)

        for cand in candidates {
            let words = cand.words
            var score = cand.totalCost

            if !words.isEmpty {
                let syls = cand.syllables
                var sylOffset = 0

                for i in 0..<words.count {
                    let next = words[i]
                    let prev1 = (i >= 1) ? words[i - 1] : Lexicon.sentenceStart
                    let prev2 = (i >= 2) ? words[i - 2] : Lexicon.sentenceStart

                    // 1. Trigram LM refinement (interpolated delta against bigram transition cost)
                    if hasTrigrams, let triCost = lexicon.trigramCost(prev2: prev2, prev1: prev1, next: next) {
                        let biCost = lexicon.transitionCost(from: prev1, to: next)
                        let rawDelta = trigramWeight * (triCost - biCost)
                        let clamped = max(-maxTrigramDeltaPerToken, min(maxTrigramDeltaPerToken, rawDelta))
                        score += clamped
                    }

                    // 2. Mild curated CollocationTable tie-breaker
                    if collocationBonus > 0 && i >= 1 {
                        if let colList = CollocationTable.wordCollocations[prev1], colList.contains(next) {
                            score -= collocationBonus
                        } else if i >= 2 {
                            let ctx = prev2 + prev1
                            if let mList = CollocationTable.multiWordContexts[ctx], mList.contains(next) {
                                score -= collocationBonus * 1.4
                            }
                        }
                    }

                    // 3. User right-context homophone preference (e.g. choosing 部 before 經典)
                    let span = (next.count == 1 && sylOffset < syls.count) ? 1 : min(next.count, max(0, syls.count - sylOffset))
                    if hasRightCtx, let uLex = userLexicon, i + 1 < words.count {
                        let rightWord = words[i + 1]
                        if next.count == 1 && sylOffset < syls.count {
                            let count = uLex.rightContextualCount(syllableRaw: syls[sylOffset].raw, word: next, nextWord: rightWord)
                            if count > 0 {
                                score -= min(0.95, 0.38 * log(Double(count + 1)))
                            }
                        }
                    }
                    sylOffset += span
                }
            }

            let updated = CandidatePath(
                text: cand.text,
                words: cand.words,
                totalCost: score,
                syllables: cand.syllables,
                slotTexts: cand.slotTexts
            )
            rescored.append((updated, score))
        }

        rescored.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.path.totalCost < $1.path.totalCost
        }

        return Array(rescored.prefix(topK).map { $0.path })
    }
}
