import Foundation

/// Represents a decoded candidate path through the lattice.
public struct CandidatePath: Sendable, CustomStringConvertible {
    public let text: String
    public let words: [String]
    public let totalCost: Double
    public let syllables: [Syllable]
    /// 1-to-1 text per syllable slot (each Chinese character or single-slot English word occupies 1 element).
    public let slotTexts: [String]

    public init(text: String, words: [String], totalCost: Double, syllables: [Syllable] = [], slotTexts: [String] = []) {
        self.text = text
        self.words = words
        self.totalCost = totalCost
        self.syllables = syllables
        self.slotTexts = slotTexts.isEmpty ? Array(text).map(String.init) : slotTexts
    }

    public var description: String {
        return "\"\(text)\" (Cost: \(String(format: "%.2f", totalCost))) [\(words.joined(separator: " | "))]"
    }
}

/// Compact hypothesis node stored in a contiguous pool for zero-allocation path tracking.
private struct Hypothesis: Comparable {
    let cost: Double
    let nodeId: Int
    let prevIndex: Int?

    static func < (lhs: Hypothesis, rhs: Hypothesis) -> Bool {
        return lhs.cost < rhs.cost
    }
}

/// Viterbi dynamic programming decoder with backoff smoothing and K-best path extraction.
public final class ViterbiDecoder: @unchecked Sendable {
    public let lexicon: Lexicon

    /// Structural bonus per additional syllable in an exact multi-syllable compound match.
    /// Kept moderate to avoid double-counting with backoff penalties and corpus-scaled phrase frequencies.
    public var compoundBonusPerExtraSyllable: Double

    public init(lexicon: Lexicon, compoundBonusPerExtraSyllable: Double = 2.6) {
        self.lexicon = lexicon
        self.compoundBonusPerExtraSyllable = compoundBonusPerExtraSyllable
    }

    /// Decodes the lattice and returns the top-K optimal paths.
    public func decode(lattice: Lattice, topK: Int = 3) -> [CandidatePath] {
        guard !lattice.syllables.isEmpty else { return [] }
        let n = lattice.syllables.count
        let beamLimit = max(topK * 8, 30)
        let hasDynamicBigrams = !lexicon.bigramCosts.isEmpty
        let hasStaticLM = (lexicon.staticLM != nil)
        let hasAnyBigrams = hasDynamicBigrams || hasStaticLM

        // Contiguous pool of hypotheses
        var pool = [Hypothesis]()
        pool.reserveCapacity(512)

        // Maps node id to hypothesis indices in `pool`
        var nodeHypotheses = [Int: [Int]]()
        nodeHypotheses.reserveCapacity(lattice.allNodes.count)

        // Start node hypothesis
        pool.append(Hypothesis(cost: 0.0, nodeId: lattice.startNode.id, prevIndex: nil))
        nodeHypotheses[lattice.startNode.id] = [0]

        // Forward DP across boundary positions: 0 to N
        for t in 0...n {
            let incomingNodes = (t == 0) ? [lattice.startNode] : lattice.nodesEndingAt[t]
            let outgoingNodes = (t == n) ? [lattice.endNode] : lattice.nodesStartingAt[t]

            guard !incomingNodes.isEmpty && !outgoingNodes.isEmpty else {
                continue
            }

            // Filter incoming nodes that have valid hypotheses
            let validIncoming = incomingNodes.compactMap { u -> (node: LatticeNode, indices: [Int])? in
                guard let indices = nodeHypotheses[u.id], !indices.isEmpty else { return nil }
                return (u, indices)
            }

            guard !validIncoming.isEmpty else { continue }

            // Compute hypotheses for each outgoing node v
            for v in outgoingNodes {
                var candidateHyps = [Hypothesis]()
                candidateHyps.reserveCapacity(validIncoming.count * beamLimit)

                // Use explicit spatial penalty from LatticeBuilder instead of subtracting min word cost
                // (which previously penalized polyphonic readings such as ㄧˊ and ㄧˋ on exact input).
                let spatialPenalty = v.spatialPenalty
                let spanLength = v.end - v.start
                let isExactMatch: Bool
                if spanLength >= 2 && v.end <= n && v.syllables.count == spanLength {
                    var matched = true
                    for k in 0..<spanLength {
                        if v.syllables[k] != lattice.syllables[v.start + k] {
                            matched = false
                            break
                        }
                    }
                    isExactMatch = matched
                } else {
                    isExactMatch = false
                }
                // Prioritize built-in multi-syllable words over stitched single-character combinations
                let compoundBonus = isExactMatch ? Double(spanLength - 1) * compoundBonusPerExtraSyllable : 0.0
                let vInBaseLexicon = (v.word == Lexicon.sentenceEnd) || (lexicon.unigramCosts[v.word] != nil)
                let vSpecificCost: Double? = (v.word == Lexicon.sentenceEnd) ? nil : v.unigramCost

                for (u, uIndices) in validIncoming {
                    let transCost: Double
                    if !vInBaseLexicon && !(hasAnyBigrams && lexicon.hasBigram(from: u.word, to: v.word)) {
                        // Node with explicit unigramCost not in base lexicon (e.g. recognized English word or OOV node)
                        let bo = (u.word == Lexicon.sentenceStart) ? 0.0 : lexicon.backoffWeight(for: u.word)
                        transCost = v.unigramCost + bo
                    } else {
                        transCost = lexicon.transitionCost(from: u.word, to: v.word, targetUnigramCost: vSpecificCost)
                    }

                    let edgeDelta = transCost + spatialPenalty - compoundBonus
                    for hypIdx in uIndices {
                        let prevCost = pool[hypIdx].cost
                        candidateHyps.append(Hypothesis(cost: prevCost + edgeDelta, nodeId: v.id, prevIndex: hypIdx))
                    }
                }

                if !candidateHyps.isEmpty {
                    candidateHyps.sort()
                    let countToKeep = min(candidateHyps.count, beamLimit)
                    var keptIndices = [Int]()
                    keptIndices.reserveCapacity(countToKeep)

                    for i in 0..<countToKeep {
                        let poolIdx = pool.count
                        pool.append(candidateHyps[i])
                        keptIndices.append(poolIdx)
                    }

                    nodeHypotheses[v.id] = keptIndices
                }
            }
        }

        guard let endIndices = nodeHypotheses[lattice.endNode.id], !endIndices.isEmpty else {
            return []
        }

        // Backtrack and build candidate paths
        var seenTexts = Set<String>()
        var candidates: [CandidatePath] = []

        for endIdx in endIndices {
            let finalHyp = pool[endIdx]

            // Backtrack path
            var words = [String]()
            var syllables = [Syllable]()
            var slotTexts = [String]()
            var current: Int? = finalHyp.prevIndex
            while let idx = current {
                let h = pool[idx]
                let node = lattice.allNodes[h.nodeId]
                if node.id != lattice.startNode.id && node.id != lattice.endNode.id {
                    words.append(node.word)
                    syllables.append(contentsOf: node.syllables.reversed())
                    let span = node.end - node.start
                    if span <= 1 {
                        slotTexts.append(node.word)
                    } else {
                        let chars = Array(node.word).map(String.init)
                        if chars.count == span {
                            slotTexts.append(contentsOf: chars.reversed())
                        } else {
                            slotTexts.append(node.word)
                        }
                    }
                }
                current = h.prevIndex
            }
            words.reverse()
            syllables.reverse()
            slotTexts.reverse()

            // Insert a space between adjacent ASCII English words in `slotTexts` and `text`
            if slotTexts.count >= 2 {
                for k in 0..<(slotTexts.count - 1) {
                    if Self.isASCIIWord(slotTexts[k]) && Self.isASCIIWord(slotTexts[k + 1]) {
                        slotTexts[k] += " "
                    }
                }
            }
            let text = Self.joinWordsWithEnglishSpacing(words)
            if !seenTexts.contains(text) {
                seenTexts.insert(text)
                candidates.append(CandidatePath(
                    text: text,
                    words: words,
                    totalCost: finalHyp.cost,
                    syllables: syllables,
                    slotTexts: slotTexts
                ))
                if candidates.count >= topK {
                    break
                }
            }
        }

        return candidates
    }

    private static func isASCIIWord(_ str: String) -> Bool {
        guard !str.isEmpty else { return false }
        for scalar in str.unicodeScalars {
            let v = scalar.value
            let isLetterOrDigit = (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45
            if !isLetterOrDigit {
                return false
            }
        }
        return true
    }

    private static func joinWordsWithEnglishSpacing(_ words: [String]) -> String {
        guard !words.isEmpty else { return "" }
        var result = words[0]
        for i in 1..<words.count {
            if isASCIIWord(words[i - 1]) && isASCIIWord(words[i]) {
                result += " " + words[i]
            } else {
                result += words[i]
            }
        }
        return result
    }
}
