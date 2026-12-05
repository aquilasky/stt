import Foundation

enum SmartSegmenter {
    static let softDurationLimit: TimeInterval = 10.0
    static let hardDurationLimit: TimeInterval = 18.0

    static let softLatinWordLimit: Double = 28.0
    static let softCJKCharLimit: Double = 45.0
    static let hardLatinWordLimit: Double = 52.0
    static let hardCJKCharLimit: Double = 76.0

    static let microIntroMaxLatinWords: Double = 4.0
    static let microIntroMaxCJKChars: Double = 8.0
    static let microIntroMergeWindow: TimeInterval = 1.5

    private static let terminalSentencePunctuation: Set<Character> = [
        ".", "?", "!", "。", "？", "！"
    ]
    private static let strongEndPunctuation: Set<Character> = [
        ".", "?", "!", "。", "？", "！", ";", "；"
    ]
    private static let clausePunctuation: Set<Character> = [
        ",", "，", "、", ":", "：", "—"
    ]
    private static let questionOrExclamation: Set<Character> = [
        "?", "!", "？", "！"
    ]
    private static let trailingClosers: Set<Character> = [
        "\"", "”", "’", "'", ")", "）", "]", "】"
    ]
    private static let openingPunctuation: Set<Character> = [
        "“", "‘", "(", "（", "[", "【", "-"
    ]
    private static let abbreviations: Set<String> = [
        "prof.", "dr.", "mr.", "mrs.", "ms.", "sr.", "jr.",
        "fig.", "eq.", "vol.", "no.", "ch.", "sec.",
        "e.g.", "i.e.", "vs.", "etc.", "u.s.", "u.k.", "inc.", "ltd."
    ]

    struct TextMetrics: Equatable, Sendable {
        let latinWordCount: Int
        let cjkCharCount: Int
        let totalVisibleChars: Int
        let endsWithSentencePunctuation: Bool
        let endsWithTerminalPunctuation: Bool
        let containsQuestionOrExclamation: Bool

        var softLengthRatio: Double {
            Double(latinWordCount) / SmartSegmenter.softLatinWordLimit
                + Double(cjkCharCount) / SmartSegmenter.softCJKCharLimit
        }

        var hardLengthRatio: Double {
            Double(latinWordCount) / SmartSegmenter.hardLatinWordLimit
                + Double(cjkCharCount) / SmartSegmenter.hardCJKCharLimit
        }

        var exceedsSoftTextLimit: Bool {
            latinWordCount > Int(SmartSegmenter.softLatinWordLimit)
                || cjkCharCount > Int(SmartSegmenter.softCJKCharLimit)
                || softLengthRatio > 1.0
        }

        var reachesHardTextLimit: Bool {
            latinWordCount >= Int(SmartSegmenter.hardLatinWordLimit)
                || cjkCharCount >= Int(SmartSegmenter.hardCJKCharLimit)
                || hardLengthRatio >= 1.0
        }

        /// Substantial sentence check for stabilized sentence-end auto-commit (Rule A1 / A2):
        /// requires `? ! ？ ！`, `>= 3` Latin words, `>= 5` CJK chars, or proportional mixed >= 1.0.
        var isSubstantialSentenceForAutoCommit: Bool {
            guard totalVisibleChars > 0 else { return false }
            if containsQuestionOrExclamation {
                return true
            }
            if latinWordCount >= 3 || cjkCharCount >= 5 {
                return true
            }
            if latinWordCount > 0 && cjkCharCount > 0 {
                return (Double(latinWordCount) / 3.0 + Double(cjkCharCount) / 5.0) >= 1.0
            }
            return false
        }

        /// Micro-short intro: < 4 Latin words and < 8 CJK chars (proportional < 1.0),
        /// with no terminal sentence punctuation (. ? ! 。 ？ ！) and no question/exclamation marks.
        var isMicroShortIntro: Bool {
            guard totalVisibleChars > 0 else { return false }
            guard !endsWithTerminalPunctuation, !containsQuestionOrExclamation else { return false }
            if cjkCharCount == 0 {
                return latinWordCount < Int(SmartSegmenter.microIntroMaxLatinWords)
            }
            if latinWordCount == 0 {
                return cjkCharCount < Int(SmartSegmenter.microIntroMaxCJKChars)
            }
            let ratio = Double(latinWordCount) / SmartSegmenter.microIntroMaxLatinWords
                + Double(cjkCharCount) / SmartSegmenter.microIntroMaxCJKChars
            return ratio < 1.0
        }
    }

    struct SplitResult: Equatable, Sendable {
        let leadingText: String
        let remainderText: String
        let splitCharacterOffset: Int
    }

    static func isCJKCharacter(_ character: Character) -> Bool {
        for scalar in character.unicodeScalars {
            if isCJKScalar(scalar) {
                return true
            }
        }
        return false
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,   // CJK Unified Ideographs
             0x3400...0x4DBF,   // CJK Extension A
             0x20000...0x2A6DF, // CJK Extension B
             0x3040...0x309F,   // Hiragana
             0x30A0...0x30FF,   // Katakana
             0xAC00...0xD7AF,   // Hangul Syllables
             0xF900...0xFAFF:   // CJK Compatibility Ideographs
            true
        default:
            false
        }
    }

    static func analyzeText(_ text: String) -> TextMetrics {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TextMetrics(
                latinWordCount: 0,
                cjkCharCount: 0,
                totalVisibleChars: 0,
                endsWithSentencePunctuation: false,
                endsWithTerminalPunctuation: false,
                containsQuestionOrExclamation: false
            )
        }

        let chars = Array(trimmed)
        var cjkCount = 0
        var latinWords = 0
        var visibleChars = 0
        var inLatinWord = false
        var hasQOrE = false

        for index in chars.indices {
            let ch = chars[index]
            if !ch.isWhitespace {
                visibleChars += 1
            }
            if questionOrExclamation.contains(ch) {
                hasQOrE = true
            }

            if isCJKCharacter(ch) {
                cjkCount += 1
                if inLatinWord {
                    latinWords += 1
                    inLatinWord = false
                }
            } else if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" {
                inLatinWord = true
            } else if ch == ".",
                      inLatinWord,
                      index > 0,
                      index + 1 < chars.count,
                      isASCIIDigit(chars[index - 1]),
                      isASCIIDigit(chars[index + 1]) {
                // Keep decimal numbers like 3.14 as a single token.
                continue
            } else if inLatinWord {
                latinWords += 1
                inLatinWord = false
            }
        }
        if inLatinWord {
            latinWords += 1
        }

        let (endsStrong, endsTerminal) = trailingSentenceBoundaryStatus(in: chars)
        return TextMetrics(
            latinWordCount: latinWords,
            cjkCharCount: cjkCount,
            totalVisibleChars: visibleChars,
            endsWithSentencePunctuation: endsStrong,
            endsWithTerminalPunctuation: endsTerminal,
            containsQuestionOrExclamation: hasQOrE
        )
    }

    static func endsWithRealSentenceBoundary(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trailingSentenceBoundaryStatus(in: Array(trimmed)).strong
    }

    static func isTrueSentenceEnd(in chars: [Character], at index: Int) -> Bool {
        guard chars.indices.contains(index) else { return false }
        let ch = chars[index]
        guard strongEndPunctuation.contains(ch) else { return false }
        guard ch == "." else { return true }

        // Ignore middle dots of ellipsis ("...").
        if index + 1 < chars.count, chars[index + 1] == "." {
            return false
        }
        // Ignore decimal numbers like 3.14 or 0.85.
        if index > 0, index + 1 < chars.count,
           isASCIIDigit(chars[index - 1]),
           isASCIIDigit(chars[index + 1]) {
            return false
        }
        // Ignore internal periods immediately followed by a letter (e.g. "e.g.", "example.com").
        if index + 1 < chars.count, chars[index + 1].isLetter {
            return false
        }

        // Extract word token ending at `index` (scanning back to whitespace or opening bracket/quote).
        var tokenStart = index
        while tokenStart > 0 {
            let prev = chars[tokenStart - 1]
            if prev.isWhitespace || openingPunctuation.contains(prev) || prev == "\"" || prev == "'" {
                break
            }
            tokenStart -= 1
        }
        let token = String(chars[tokenStart...index])
        let lowerToken = token.lowercased()

        if abbreviations.contains(lowerToken) {
            return false
        }

        // Exclude two-word academic abbreviation "et al.".
        if lowerToken == "al.", let preceding = precedingWord(in: chars, before: tokenStart),
           preceding.lowercased() == "et" {
            return false
        }

        // Exclude single uppercase initials like "J." or "A.".
        if token.count == 2,
           let first = token.first,
           first.isASCII,
           first.isUppercase,
           token.last == "." {
            return false
        }

        return true
    }

    /// Joins two text segments smoothly: inserts a space between Latin words, joins CJK directly.
    static func joinSegmentsSmoothly(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }

        guard let lastA = a.last, let firstB = b.first else {
            return a + b
        }
        let needsSpace = !isCJKCharacter(lastA)
            && !isCJKCharacter(firstB)
            && !openingPunctuation.contains(lastA)
            && !lastA.isWhitespace
        return needsSpace ? "\(a) \(b)" : "\(a)\(b)"
    }

    /// Rule A1: Scans the stabilized unconsumed prefix (`stableText`) for a completed true sentence
    /// boundary followed by real continuation text (`>= 1` visible word/CJK char in `stableText`, or
    /// `>= 2` Latin words / `>= 3` CJK chars in `fullUnconsumedText` after the stabilized boundary).
    static func findCompletedSentenceSplit(
        in stableText: String,
        fullUnconsumedText: String,
        introPrefix: String? = nil
    ) -> SplitResult? {
        let trimmedStable = stableText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStable.isEmpty else { return nil }
        let trimmedFull = fullUnconsumedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableChars = Array(trimmedStable)
        let fullChars = Array(trimmedFull)
        let fullHasStablePrefix = trimmedFull.hasPrefix(trimmedStable)

        for index in stableChars.indices {
            let isTrueEnd: Bool
            if fullHasStablePrefix, index < fullChars.count {
                isTrueEnd = isTrueSentenceEnd(in: fullChars, at: index)
            } else {
                isTrueEnd = isTrueSentenceEnd(in: stableChars, at: index)
            }
            guard isTrueEnd else { continue }

            let offset = advancePastTrailingClosers(in: stableChars, after: index)
            // If a closing quote/bracket immediately follows in speculative stash, wait for it to stabilize.
            if fullHasStablePrefix,
               offset == stableChars.count,
               offset < fullChars.count,
               trailingClosers.contains(fullChars[offset]) {
                continue
            }

            let leading = String(stableChars[..<offset]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !leading.isEmpty else { continue }

            let fullLeading = joinSegmentsSmoothly(introPrefix ?? "", leading)
            guard analyzeText(fullLeading).isSubstantialSentenceForAutoCommit else {
                continue
            }

            let stableRemainder = String(stableChars[offset...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let stableTailMetrics = analyzeText(stableRemainder)
            if stableTailMetrics.latinWordCount >= 1 || stableTailMetrics.cjkCharCount >= 1 {
                return SplitResult(
                    leadingText: leading,
                    remainderText: stableRemainder,
                    splitCharacterOffset: offset
                )
            }

            if fullHasStablePrefix, offset < fullChars.count {
                let fullRemainder = String(fullChars[offset...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let fullTailMetrics = analyzeText(fullRemainder)
                let hasSpeculativeContinuation = fullTailMetrics.latinWordCount >= 2
                    || fullTailMetrics.cjkCharCount >= 3
                    || (fullTailMetrics.latinWordCount > 0
                        && fullTailMetrics.cjkCharCount > 0
                        && (Double(fullTailMetrics.latinWordCount) / 2.0 + Double(fullTailMetrics.cjkCharCount) / 3.0) >= 1.0)
                if hasSpeculativeContinuation {
                    return SplitResult(
                        leadingText: leading,
                        remainderText: stableRemainder,
                        splitCharacterOffset: offset
                    )
                }
            }
        }

        return nil
    }

    /// Finds a natural split point for a text segment that has exceeded soft or hard limits.
    /// - Returns: `nil` if soft-mode finds no natural punctuation/clause boundary or if splitting
    ///   would produce an empty leading part.
    static func findSplit(in text: String, hard: Bool) -> SplitResult? {
        let chars = Array(text)
        let count = chars.count
        guard count >= 2 else { return nil }

        if !hard {
            // Soft split: prefer true sentence-end punctuation (`. ? ! 。 ？ ！ ; ；`),
            // then clause punctuation (`, ， 、 : ： —`) at a readable position.
            if let splitOffset = findSoftPunctuationSplitOffset(in: chars) {
                return buildSplitResult(chars: chars, splitOffset: splitOffset)
            }
            return nil
        }

        // Hard split: target ~65% so both halves remain readable, searching natural boundaries
        // in priority order: true sentence end -> clause punctuation -> whitespace -> CJK char boundary.
        let target = max(1, min(count - 1, Int((Double(count) * 0.65).rounded())))
        let searchStart = max(1, target - max(8, Int(Double(count) * 0.35)))
        let searchEnd = min(count, target + max(12, Int(Double(count) * 0.22)))

        if let offset = findHardBoundaryOffset(in: chars, target: target, searchStart: searchStart, searchEnd: searchEnd) {
            return buildSplitResult(chars: chars, splitOffset: offset)
        }
        // Fallback across full range if the narrow window contained a very long unpunctuated token.
        if let offset = findHardBoundaryOffset(in: chars, target: target, searchStart: 1, searchEnd: count) {
            return buildSplitResult(chars: chars, splitOffset: offset)
        }
        return nil
    }

    /// Maps an already-consumed prefix index from `oldUtterance` onto `newUtterance` using normalized
    /// alphanumeric/CJK characters, tolerating ASR punctuation, capitalization, spacing, and minor edits.
    static func remapConsumedPrefixIndex(
        oldUtterance: String,
        oldConsumed: String.Index,
        newUtterance: String
    ) -> String.Index {
        guard oldConsumed > oldUtterance.startIndex,
              !oldUtterance.isEmpty,
              !newUtterance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return newUtterance.startIndex
        }

        let clampedEnd = min(oldConsumed, oldUtterance.endIndex)
        let oldPrefix = oldUtterance[..<clampedEnd]

        var oldNorm: [Character] = []
        oldNorm.reserveCapacity(oldPrefix.count)
        for ch in oldPrefix {
            if let norm = normalizeSignificantCharacter(ch) {
                oldNorm.append(norm)
            }
        }
        let k = oldNorm.count
        guard k > 0 else { return newUtterance.startIndex }

        var newNorm: [Character] = []
        var rawEndIndexes: [String.Index] = []
        newNorm.reserveCapacity(newUtterance.count)
        rawEndIndexes.reserveCapacity(newUtterance.count)

        var idx = newUtterance.startIndex
        while idx < newUtterance.endIndex {
            let nextIdx = newUtterance.index(after: idx)
            if let norm = normalizeSignificantCharacter(newUtterance[idx]) {
                newNorm.append(norm)
                rawEndIndexes.append(nextIdx)
            }
            idx = nextIdx
        }
        let sigCount = newNorm.count
        guard sigCount > 0 else { return newUtterance.startIndex }

        // 1. Exact normalized prefix match (handles capitalization, added/removed punctuation, spacing).
        if sigCount >= k, newNorm.prefix(k).elementsEqual(oldNorm) {
            return skipTrailingPunctuationAndSpaces(in: newUtterance, from: rawEndIndexes[k - 1])
        }

        // 2. Single-pass Levenshtein DP across 0...maxCand so every candidate length in
        //    minCand...maxCand is scored in O(k * maxCand) with zero prefix slice allocations.
        let deltaAllowance = max(2, k / 4)
        let minCand = max(1, k - deltaAllowance)
        let maxCand = min(sigCount, k + deltaAllowance)
        guard minCand <= maxCand else { return newUtterance.startIndex }

        var prev = Array(0...maxCand)
        var curr = Array(repeating: 0, count: maxCand + 1)
        for i in 1...k {
            curr[0] = i
            let ca = oldNorm[i - 1]
            for j in 1...maxCand {
                let cost = ca == newNorm[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }

        var bestCandLen = -1
        var bestSimilarity = 0.0
        for candLen in minCand...maxCand {
            let maxLen = max(k, candLen)
            let similarity = max(0.0, min(1.0, 1.0 - Double(prev[candLen]) / Double(maxLen)))
            if similarity > bestSimilarity + 1e-6 {
                bestSimilarity = similarity
                bestCandLen = candLen
            }
        }

        let threshold = k <= 3 ? 0.85 : 0.78
        if bestCandLen > 0, bestSimilarity >= threshold {
            return skipTrailingPunctuationAndSpaces(in: newUtterance, from: rawEndIndexes[bestCandLen - 1])
        }

        return newUtterance.startIndex
    }

    // MARK: - Private Helpers

    private static func trailingSentenceBoundaryStatus(in chars: [Character]) -> (strong: Bool, terminal: Bool) {
        var end = chars.count - 1
        while end >= 0, trailingClosers.contains(chars[end]) {
            end -= 1
        }
        guard end >= 0 else { return (false, false) }
        guard isTrueSentenceEnd(in: chars, at: end) else { return (false, false) }
        let ch = chars[end]
        return (true, terminalSentencePunctuation.contains(ch))
    }

    private static func findSoftPunctuationSplitOffset(in chars: [Character]) -> Int? {
        let count = chars.count
        let minLeadingOffset = max(4, Int(Double(count) * 0.25))

        // 1. Prefer the latest true sentence-end punctuation (including end-of-buffer sentence end).
        for index in stride(from: count - 1, through: 0, by: -1) {
            if isTrueSentenceEnd(in: chars, at: index) {
                let offset = advancePastTrailingClosers(in: chars, after: index)
                if offset >= minLeadingOffset {
                    return offset
                }
            }
        }

        // 2. Otherwise split at a clause boundary in [35%, 90%] leaving a readable remainder.
        let minClauseOffset = max(6, Int(Double(count) * 0.35))
        let maxClauseIndex = max(minClauseOffset, Int(Double(count) * 0.90))
        for index in stride(from: min(count - 1, maxClauseIndex), through: minClauseOffset, by: -1) {
            if clausePunctuation.contains(chars[index]) {
                let offset = advancePastTrailingClosers(in: chars, after: index)
                if offset < count {
                    return offset
                }
            }
        }

        return nil
    }

    private static func findHardBoundaryOffset(
        in chars: [Character],
        target: Int,
        searchStart: Int,
        searchEnd: Int
    ) -> Int? {
        let count = chars.count
        let clampedStart = max(1, min(searchStart, count - 1))
        let clampedEnd = max(clampedStart + 1, min(searchEnd, count))

        // 1. True sentence-end punctuation near target.
        for index in stride(from: min(target, clampedEnd - 1), through: clampedStart, by: -1) {
            if isTrueSentenceEnd(in: chars, at: index) {
                return advancePastTrailingClosers(in: chars, after: index)
            }
        }
        for index in min(target + 1, clampedEnd)..<clampedEnd {
            if isTrueSentenceEnd(in: chars, at: index) {
                return advancePastTrailingClosers(in: chars, after: index)
            }
        }

        // 2. Clause punctuation near target (prefer forward slightly, then backward).
        for index in min(target, clampedEnd)..<clampedEnd {
            if clausePunctuation.contains(chars[index]) {
                return advancePastTrailingClosers(in: chars, after: index)
            }
        }
        for index in stride(from: min(target - 1, clampedEnd - 1), through: clampedStart, by: -1) {
            if clausePunctuation.contains(chars[index]) {
                return advancePastTrailingClosers(in: chars, after: index)
            }
        }

        // 3. Whitespace word boundary (never split inside a Latin word or number).
        for index in min(target, clampedEnd)..<clampedEnd {
            if chars[index].isWhitespace {
                return index + 1
            }
        }
        for index in stride(from: min(target - 1, clampedEnd - 1), through: clampedStart, by: -1) {
            if chars[index].isWhitespace {
                return index + 1
            }
        }

        // 4. Safe CJK character boundary (never split inside a Latin alphanumeric run).
        for offset in min(target, clampedEnd)..<clampedEnd {
            if !isInsideLatinToken(chars: chars, splitOffset: offset) {
                return offset
            }
        }
        for offset in stride(from: min(target - 1, clampedEnd - 1), through: clampedStart, by: -1) {
            if !isInsideLatinToken(chars: chars, splitOffset: offset) {
                return offset
            }
        }

        return nil
    }

    private static func isInsideLatinToken(chars: [Character], splitOffset: Int) -> Bool {
        guard splitOffset > 0, splitOffset < chars.count else { return false }
        let left = chars[splitOffset - 1]
        let right = chars[splitOffset]
        return isLatinWordChar(left) && isLatinWordChar(right)
    }

    private static func isLatinWordChar(_ ch: Character) -> Bool {
        guard !isCJKCharacter(ch) else { return false }
        return ch.isLetter || ch.isNumber || ch == "'" || ch == "’" || ch == "."
    }

    private static func advancePastTrailingClosers(in chars: [Character], after punctuationIndex: Int) -> Int {
        var offset = punctuationIndex + 1
        while offset < chars.count, trailingClosers.contains(chars[offset]) {
            offset += 1
        }
        return offset
    }

    private static func buildSplitResult(chars: [Character], splitOffset: Int) -> SplitResult? {
        let clamped = max(1, min(splitOffset, chars.count))
        let leading = String(chars[..<clamped]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = String(chars[clamped...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !leading.isEmpty else { return nil }
        return SplitResult(
            leadingText: leading,
            remainderText: remainder,
            splitCharacterOffset: clamped
        )
    }

    private static func precedingWord(in chars: [Character], before index: Int) -> String? {
        var end = index - 1
        while end >= 0, chars[end].isWhitespace {
            end -= 1
        }
        guard end >= 0 else { return nil }
        var start = end
        while start > 0, !chars[start - 1].isWhitespace, !openingPunctuation.contains(chars[start - 1]) {
            start -= 1
        }
        return String(chars[start...end])
    }

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        guard ch.isASCII, let value = ch.asciiValue else { return false }
        return value >= 48 && value <= 57
    }

    private static func normalizeSignificantCharacter(_ ch: Character) -> Character? {
        let halfWidth: Character
        if ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first {
            switch scalar.value {
            case 0x3000:
                halfWidth = " "
            case 0xFF01...0xFF5E:
                halfWidth = Character(UnicodeScalar(scalar.value - 0xFEE0)!)
            default:
                halfWidth = ch
            }
        } else {
            halfWidth = ch
        }

        if isCJKCharacter(halfWidth) {
            return halfWidth
        }
        if halfWidth.isLetter || halfWidth.isNumber {
            return Character(halfWidth.lowercased())
        }
        return nil
    }

    private static func skipTrailingPunctuationAndSpaces(
        in text: String,
        from rawIndex: String.Index
    ) -> String.Index {
        var cursor = min(max(rawIndex, text.startIndex), text.endIndex)
        let closersAndPunct = strongEndPunctuation
            .union(clausePunctuation)
            .union(["…", ")", "）", "]", "】", "”", "’"])

        while cursor < text.endIndex {
            let c = text[cursor]
            if closersAndPunct.contains(c) {
                cursor = text.index(after: cursor)
            } else if c == "\"" || c == "'" {
                let next = text.index(after: cursor)
                if next >= text.endIndex
                    || text[next].isWhitespace
                    || closersAndPunct.contains(text[next]) {
                    cursor = next
                } else {
                    break
                }
            } else {
                break
            }
        }

        while cursor < text.endIndex {
            let c = text[cursor]
            if c.isWhitespace || clausePunctuation.contains(c) || strongEndPunctuation.contains(c) {
                cursor = text.index(after: cursor)
            } else {
                break
            }
        }

        return cursor
    }
}
