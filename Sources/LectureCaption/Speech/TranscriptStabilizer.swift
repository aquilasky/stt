import Foundation

struct TranscriptStabilizer: Sendable {
    private(set) var segments: [CaptionSegment] = []
    private(set) var stabilizedTextBySegmentID: [UUID: String] = [:]
    private var provisionalIndexes: [String: Int] = [:]
    private var committedProviderIDs: Set<String> = []
    private var nextSequence = 0

    init(segments: [CaptionSegment] = []) {
        self.segments = segments
        nextSequence = (segments.map(\.sequence).max() ?? -1) + 1
    }

    @discardableResult
    mutating func beginProviderTask() -> [CaptionSegment] {
        finalizeProviderTask()
    }

    @discardableResult
    mutating func finalizeProviderTask() -> [CaptionSegment] {
        for index in segments.indices.reversed() where segments[index].state == .provisional {
            if let text = normalized(segments[index].sourceText) {
                segments[index].sourceText = text
                segments[index].endedAt = max(segments[index].startedAt, segments[index].endedAt ?? segments[index].startedAt)
                segments[index].state = .committed
            } else {
                removeSegment(at: index)
            }
        }
        provisionalIndexes.removeAll()
        committedProviderIDs.removeAll()
        stabilizedTextBySegmentID.removeAll()
        return segments
    }

    mutating func apply(_ event: TranscriptEvent) -> [CaptionSegment] {
        switch event {
        case let .partial(providerSentenceID, text, startedAt, stablePrefixText):
            applyPartial(
                id: providerSentenceID,
                text: text,
                startedAt: startedAt,
                stablePrefixText: stablePrefixText
            )
        case let .final(providerSentenceID, text, startedAt, endedAt):
            applyFinal(id: providerSentenceID, text: text, startedAt: startedAt, endedAt: endedAt)
        default:
            break
        }
        return segments
    }

    private mutating func applyPartial(
        id: String,
        text: String,
        startedAt: TimeInterval,
        stablePrefixText: String?
    ) {
        guard !committedProviderIDs.contains(id) else { return }
        guard let normalizedText = normalized(text) else { return }

        let index: Int
        if let existingIndex = provisionalIndexes[id], segments.indices.contains(existingIndex) {
            segments[existingIndex].sourceText = normalizedText
            index = existingIndex
        } else {
            index = segments.endIndex
            segments.append(CaptionSegment(
                sequence: nextSequence,
                sourceText: normalizedText,
                startedAt: startedAt,
                state: .provisional
            ))
            nextSequence += 1
            provisionalIndexes[id] = index
        }

        let segmentID = segments[index].id
        if let stablePrefixText {
            let trimmedStable = stablePrefixText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedStable.isEmpty {
                stabilizedTextBySegmentID.removeValue(forKey: segmentID)
            } else {
                stabilizedTextBySegmentID[segmentID] = trimmedStable
            }
        } else {
            stabilizedTextBySegmentID[segmentID] = normalizedText
        }
    }

    private mutating func applyFinal(
        id: String,
        text: String,
        startedAt: TimeInterval,
        endedAt: TimeInterval
    ) {
        guard !committedProviderIDs.contains(id) else { return }

        let existingIndex = provisionalIndexes.removeValue(forKey: id)
        guard let normalizedText = normalized(text) else {
            if let existingIndex, segments.indices.contains(existingIndex) {
                removeSegment(at: existingIndex)
            }
            committedProviderIDs.insert(id)
            return
        }

        if let existingIndex, segments.indices.contains(existingIndex) {
            let segmentID = segments[existingIndex].id
            stabilizedTextBySegmentID.removeValue(forKey: segmentID)
            segments[existingIndex].sourceText = normalizedText
            segments[existingIndex].endedAt = max(segments[existingIndex].startedAt, endedAt)
            segments[existingIndex].state = .committed
        } else {
            segments.append(CaptionSegment(
                sequence: nextSequence,
                sourceText: normalizedText,
                startedAt: startedAt,
                endedAt: max(startedAt, endedAt),
                state: .committed
            ))
            nextSequence += 1
        }
        committedProviderIDs.insert(id)
    }

    private mutating func removeSegment(at removedIndex: Int) {
        let removedID = segments[removedIndex].id
        stabilizedTextBySegmentID.removeValue(forKey: removedID)
        segments.remove(at: removedIndex)
        for key in Array(provisionalIndexes.keys) {
            guard let currentIndex = provisionalIndexes[key] else { continue }
            if currentIndex == removedIndex {
                provisionalIndexes.removeValue(forKey: key)
            } else if currentIndex > removedIndex {
                provisionalIndexes[key] = currentIndex - 1
            }
        }
    }

    private func normalized(_ text: String) -> String? {
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
