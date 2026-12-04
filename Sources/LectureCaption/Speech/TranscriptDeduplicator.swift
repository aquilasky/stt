import Foundation

/// Post-replay boundary deduplicator that aligns the normalized prefix of incoming
/// post-reconnect sentences against the suffix of the last 1–2 committed segments.
struct TranscriptDeduplicator: Sendable {
    static let defaultSimilarityThreshold = 0.85
    static let defaultMaxHistorySentences = 2
    private static let maxReferenceTailUnits = 48

    private static let leadingNoisePunctuation: Set<Character> = [
        ",", "，", ".", "。", ";", "；", ":", "：", "、",
        "?", "？", "!", "！", "-", "—", "…", "\"", "”", "'", "’"
    ]

    struct Result: Equatable, Sendable {
        let cleanedText: String
        let wasTrimmed: Bool
        let isFullyDuplicate: Bool
        let matchedSimilarity: Double
    }

    private struct AlignedUnit {
        let normalized: String
        let rawStart: String.Index
        let rawEnd: String.Index
    }

    private let similarityThreshold: Double
    private let maxHistorySentences: Int
    private var recentCommitted: [String] = []

    init(
        similarityThreshold: Double = TranscriptDeduplicator.defaultSimilarityThreshold,
        maxHistorySentences: Int = TranscriptDeduplicator.defaultMaxHistorySentences
    ) {
        self.similarityThreshold = similarityThreshold
        self.maxHistorySentences = max(1, maxHistorySentences)
    }

    mutating func reset() {
        recentCommitted.removeAll(keepingCapacity: false)
    }

    mutating func recordCommitted(_ sourceText: String) {
        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recentCommitted.append(trimmed)
        if recentCommitted.count > maxHistorySentences {
            recentCommitted.removeFirst(recentCommitted.count - maxHistorySentences)
        }
    }

    func deduplicate(_ incomingRawText: String) -> Result {
        let trimmedIncoming = incomingRawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIncoming.isEmpty, !recentCommitted.isEmpty else {
            return Result(
                cleanedText: trimmedIncoming,
                wasTrimmed: false,
                isFullyDuplicate: false,
                matchedSimilarity: 0
            )
        }

        let combinedHistory = recentCommitted.joined(separator: " ")
        let refUnitsAll = tokenizeWithOffsets(combinedHistory)
        let incUnits = tokenizeWithOffsets(trimmedIncoming)

        guard !refUnitsAll.isEmpty, !incUnits.isEmpty else {
            return Result(
                cleanedText: trimmedIncoming,
                wasTrimmed: false,
                isFullyDuplicate: false,
                matchedSimilarity: 0
            )
        }

        let refUnits: [AlignedUnit] = if refUnitsAll.count > Self.maxReferenceTailUnits {
            Array(refUnitsAll.suffix(Self.maxReferenceTailUnits))
        } else {
            refUnitsAll
        }

        let maxCandidateLen = min(refUnits.count, incUnits.count)
        var simByIncLen = [Double](repeating: 0, count: maxCandidateLen + 1)

        for incLen in 1...maxCandidateLen {
            let incSlice = incUnits[0..<incLen]
            let incNormJoined = joinNormalizedUnits(incSlice)
            guard !incNormJoined.isEmpty else { continue }

            let minRefLen = max(1, incLen - 1)
            let maxRefLen = min(refUnits.count, incLen + 1)
            var bestSimForLen = 0.0

            for refLen in minRefLen...maxRefLen {
                if incLen > refLen {
                    let lastIncNorm = incUnits[incLen - 1].normalized
                    let lastRefNorm = refUnits[refUnits.count - 1].normalized
                    if let lastIncChar = lastIncNorm.last,
                       let lastRefChar = lastRefNorm.last,
                       lastIncChar != lastRefChar,
                       !lastRefNorm.hasSuffix(lastIncNorm) {
                        continue
                    }
                }

                let refSlice = refUnits[(refUnits.count - refLen)..<refUnits.count]
                let refNormJoined = joinNormalizedUnits(refSlice)
                guard !refNormJoined.isEmpty else { continue }

                // Guard against single-character / short-article false positives (e.g. "a", "is", "的").
                if incLen == 1, refLen == 1,
                   let firstChar = incNormJoined.first,
                   incNormJoined.count == 1 || (incNormJoined.count <= 2 && !Self.isCJK(firstChar)) {
                    continue
                }

                let similarity = Self.normalizedEditSimilarity(refNormJoined, incNormJoined)
                if similarity > bestSimForLen {
                    bestSimForLen = similarity
                }
            }
            simByIncLen[incLen] = bestSimForLen
        }

        var bestIncPrefixCount = 0
        var bestSimilarity = 0.0

        for incLen in stride(from: maxCandidateLen, through: 1, by: -1) {
            let sim = simByIncLen[incLen]
            guard sim >= similarityThreshold else { continue }
            let shorterSim = incLen > 1 ? simByIncLen[incLen - 1] : 0.0
            if shorterSim > sim + 1e-6 {
                continue
            }
            bestIncPrefixCount = incLen
            bestSimilarity = sim
            break
        }

        guard bestIncPrefixCount > 0 else {
            return Result(
                cleanedText: trimmedIncoming,
                wasTrimmed: false,
                isFullyDuplicate: false,
                matchedSimilarity: 0
            )
        }

        var remainderStart = incUnits[bestIncPrefixCount - 1].rawEnd
        while remainderStart < trimmedIncoming.endIndex {
            let ch = trimmedIncoming[remainderStart]
            if ch.isWhitespace || Self.leadingNoisePunctuation.contains(ch) {
                remainderStart = trimmedIncoming.index(after: remainderStart)
            } else {
                break
            }
        }

        let cleaned = remainderStart >= trimmedIncoming.endIndex
            ? ""
            : String(trimmedIncoming[remainderStart...]).trimmingCharacters(in: .whitespacesAndNewlines)

        return Result(
            cleanedText: cleaned,
            wasTrimmed: true,
            isFullyDuplicate: cleaned.isEmpty,
            matchedSimilarity: bestSimilarity
        )
    }

    static func normalizedEditSimilarity(_ lhs: String, _ rhs: String) -> Double {
        if lhs == rhs { return 1.0 }
        let a = Array(lhs)
        let b = Array(rhs)
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 1.0 }
        let dist = levenshteinDistance(a, b)
        return max(0.0, min(1.0, 1.0 - Double(dist) / Double(maxLen)))
    }

    private static func levenshteinDistance(_ a: [Character], _ b: [Character]) -> Int {
        let n = a.count
        let m = b.count
        if n == 0 { return m }
        if m == 0 { return n }

        var prev = Array(0...m)
        var curr = [Int](repeating: 0, count: m + 1)

        for i in 1...n {
            curr[0] = i
            let ca = a[i - 1]
            for j in 1...m {
                let cost = ca == b[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    min(curr[j - 1] + 1, prev[j - 1] + cost)
                )
            }
            swap(&prev, &curr)
        }
        return prev[m]
    }

    private func tokenizeWithOffsets(_ raw: String) -> [AlignedUnit] {
        var units: [AlignedUnit] = []
        var index = raw.startIndex

        while index < raw.endIndex {
            let ch = Self.normalizeFullWidth(raw[index])
            if Self.isCJK(ch) {
                let nextIndex = raw.index(after: index)
                units.append(AlignedUnit(normalized: String(ch), rawStart: index, rawEnd: nextIndex))
                index = nextIndex
            } else if ch.isLetter || ch.isNumber {
                let wordStart = index
                var normalized = ""
                while index < raw.endIndex {
                    let current = Self.normalizeFullWidth(raw[index])
                    if (current.isLetter || current.isNumber) && !Self.isCJK(current) {
                        normalized.append(current.lowercased())
                        index = raw.index(after: index)
                    } else if (current == "'" || current == "’"),
                              case let next = raw.index(after: index),
                              next < raw.endIndex,
                              let nextNormalized = Optional(Self.normalizeFullWidth(raw[next])),
                              nextNormalized.isLetter || nextNormalized.isNumber {
                        index = next
                    } else {
                        break
                    }
                }
                if !normalized.isEmpty {
                    units.append(AlignedUnit(normalized: normalized, rawStart: wordStart, rawEnd: index))
                }
            } else {
                index = raw.index(after: index)
            }
        }
        return units
    }

    private func joinNormalizedUnits(_ units: ArraySlice<AlignedUnit>) -> String {
        guard !units.isEmpty else { return "" }
        var output = ""
        var previous: String?
        for unit in units {
            let current = unit.normalized
            if let prev = previous,
               let prevLast = prev.last,
               let currFirst = current.first,
               !Self.isCJK(prevLast),
               !Self.isCJK(currFirst) {
                output.append(" ")
            }
            output.append(current)
            previous = current
        }
        return output
    }

    private static func normalizeFullWidth(_ ch: Character) -> Character {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return ch
        }
        let value = scalar.value
        if value == 0x3000 {
            return " "
        }
        if (0xFF01...0xFF5E).contains(value), let ascii = UnicodeScalar(value - 0xFEE0) {
            return Character(ascii)
        }
        return ch
    }

    private static func isCJK(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7AF, // Hangul Syllables
             0xF900...0xFAFF: // CJK Compatibility Ideographs
            return true
        default:
            return false
        }
    }
}
