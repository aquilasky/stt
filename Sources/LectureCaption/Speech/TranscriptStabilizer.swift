import Foundation

struct TranscriptStabilizer: Sendable {
    private(set) var segments: [CaptionSegment] = []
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
                segments.remove(at: index)
            }
        }
        provisionalIndexes.removeAll()
        committedProviderIDs.removeAll()
        return segments
    }

    mutating func apply(_ event: TranscriptEvent) -> [CaptionSegment] {
        switch event {
        case let .partial(providerSentenceID, text, startedAt):
            applyPartial(id: providerSentenceID, text: text, startedAt: startedAt)
        case let .final(providerSentenceID, text, startedAt, endedAt):
            applyFinal(id: providerSentenceID, text: text, startedAt: startedAt, endedAt: endedAt)
        default:
            break
        }
        return segments
    }

    private mutating func applyPartial(id: String, text: String, startedAt: TimeInterval) {
        guard let text = normalized(text) else { return }
        if let index = provisionalIndexes[id], segments.indices.contains(index) {
            segments[index].sourceText = text
            return
        }

        guard !committedProviderIDs.contains(id) else { return }
        provisionalIndexes[id] = segments.endIndex
        segments.append(CaptionSegment(
            sequence: nextSequence,
            sourceText: text,
            startedAt: startedAt,
            state: .provisional
        ))
        nextSequence += 1
    }

    private mutating func applyFinal(id: String, text: String, startedAt: TimeInterval, endedAt: TimeInterval) {
        guard !committedProviderIDs.contains(id) else { return }
        guard let text = normalized(text) else {
            if let index = provisionalIndexes.removeValue(forKey: id), segments.indices.contains(index) {
                removeSegment(at: index)
            }
            committedProviderIDs.insert(id)
            return
        }
        if let index = provisionalIndexes.removeValue(forKey: id), segments.indices.contains(index) {
            segments[index].sourceText = text
            segments[index].endedAt = max(segments[index].startedAt, endedAt)
            segments[index].state = .committed
        } else {
            segments.append(CaptionSegment(
                sequence: nextSequence,
                sourceText: text,
                startedAt: startedAt,
                endedAt: max(startedAt, endedAt),
                state: .committed
            ))
            nextSequence += 1
        }
        committedProviderIDs.insert(id)
    }

    private mutating func removeSegment(at removedIndex: Int) {
        segments.remove(at: removedIndex)
        for (key, index) in provisionalIndexes where index > removedIndex {
            provisionalIndexes[key] = index - 1
        }
    }

    private func normalized(_ text: String) -> String? {
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
