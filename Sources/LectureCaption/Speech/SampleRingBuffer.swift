import Foundation

/// Fixed-capacity in-memory PCM16 ring buffer (default 45s @ 16 kHz = 1,440,000 bytes).
/// Audio never touches disk; tracks monotonic global sample offsets, committed progress,
/// and silence-based replay floor advancement.
struct SampleRingBuffer: Sendable {
    static let defaultSampleRate = 16_000
    static let defaultDurationSeconds = 45
    static let defaultCapacitySamples = defaultSampleRate * defaultDurationSeconds // 720,000 samples (1,440,000 bytes)
    static let defaultReplayBacktrackSamples: Int64 = 4_800 // 300ms @ 16 kHz

    let sampleRate: Int
    let capacitySamples: Int
    private let capacityBytes: Int
    private var storage: [UInt8]

    private(set) var earliestAvailableSample: Int64 = 0
    private(set) var latestSeenSample: Int64 = 0
    private(set) var committedUpToSample: Int64 = 0
    private(set) var silenceFloorSample: Int64 = 0
    private var continuousSilenceSamples: Int64 = 0
    private var latestFrameEndedAt: TimeInterval?

    init(
        capacitySamples: Int = SampleRingBuffer.defaultCapacitySamples,
        sampleRate: Int = SampleRingBuffer.defaultSampleRate
    ) {
        precondition(capacitySamples > 0)
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
        self.capacitySamples = capacitySamples
        self.capacityBytes = capacitySamples * 2
        self.storage = [UInt8](repeating: 0, count: capacitySamples * 2)
    }

    var availableSampleCount: Int {
        Int(latestSeenSample - earliestAvailableSample)
    }

    var capacityByteCount: Int {
        capacityBytes
    }

    /// Appends PCM16 little-endian audio bytes and returns the starting global sample offset.
    @discardableResult
    mutating func append(pcm16Data: Data, endedAt: TimeInterval? = nil) -> Int64 {
        let usableBytes = (pcm16Data.count / 2) * 2
        let batchStartSample = latestSeenSample
        guard usableBytes > 0 else {
            if let endedAt { latestFrameEndedAt = endedAt }
            return batchStartSample
        }

        let sampleCount = Int64(usableBytes / 2)
        let newLatestSample = batchStartSample + sampleCount
        let capBytes = capacityBytes
        let tailPhysByteOffset = physicalByteIndex(forSample: newLatestSample - Int64(capacitySamples))
        let batchPhysByteOffset = physicalByteIndex(forSample: batchStartSample)

        pcm16Data.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return }
            storage.withUnsafeMutableBytes { destination in
                guard let destBase = destination.baseAddress else { return }
                if usableBytes >= capBytes {
                    let tailSourceOffset = usableBytes - capBytes
                    let firstCopy = capBytes - tailPhysByteOffset
                    destBase.advanced(by: tailPhysByteOffset)
                        .copyMemory(from: sourceBase.advanced(by: tailSourceOffset), byteCount: firstCopy)
                    let secondCopy = capBytes - firstCopy
                    if secondCopy > 0 {
                        destBase.copyMemory(
                            from: sourceBase.advanced(by: tailSourceOffset + firstCopy),
                            byteCount: secondCopy
                        )
                    }
                } else {
                    let firstCopy = min(usableBytes, capBytes - batchPhysByteOffset)
                    destBase.advanced(by: batchPhysByteOffset)
                        .copyMemory(from: sourceBase, byteCount: firstCopy)
                    let secondCopy = usableBytes - firstCopy
                    if secondCopy > 0 {
                        destBase.copyMemory(
                            from: sourceBase.advanced(by: firstCopy),
                            byteCount: secondCopy
                        )
                    }
                }
            }
        }

        latestSeenSample = newLatestSample
        earliestAvailableSample = max(earliestAvailableSample, newLatestSample - Int64(capacitySamples))
        if let endedAt {
            latestFrameEndedAt = endedAt
        }
        return batchStartSample
    }

    /// Records whether recent audio was locally silent.
    /// After continuous silence >= `silenceThresholdSeconds` (default 2s) with no uncommitted provisional,
    /// advances `silenceFloorSample` keeping at most `leadInSeconds` (default 1s) of audio before `latestSeenSample`.
    mutating func updateSilenceProgress(
        sampleCount: Int64,
        isInputActive: Bool,
        hasUncommittedProvisional: Bool,
        silenceThresholdSeconds: Double = 2.0,
        leadInSeconds: Double = 1.0
    ) {
        if isInputActive {
            continuousSilenceSamples = 0
            return
        }
        guard sampleCount > 0 else { return }
        continuousSilenceSamples += sampleCount
        let thresholdSamples = Int64((silenceThresholdSeconds * Double(sampleRate)).rounded())
        let leadInSamples = Int64((leadInSeconds * Double(sampleRate)).rounded())
        if continuousSilenceSamples >= thresholdSamples, !hasUncommittedProvisional {
            let candidateFloor = max(0, latestSeenSample - leadInSamples)
            silenceFloorSample = max(silenceFloorSample, candidateFloor)
        }
    }

    /// Advances the committed watermark up to `sample` (clamped to `latestSeenSample`).
    mutating func markCommitted(upToSample sample: Int64) {
        let clamped = min(sample, latestSeenSample)
        if clamped > committedUpToSample {
            committedUpToSample = clamped
        }
    }

    /// Computes the replay starting sample after a disconnect:
    /// `max(committedUpToSample - backtrackSamples, silenceFloorSample, earliestAvailableSample)`.
    func replayStartSample(backtrackSamples: Int64 = SampleRingBuffer.defaultReplayBacktrackSamples) -> Int64 {
        let fromCommitted = max(0, committedUpToSample - max(0, backtrackSamples))
        let floored = max(fromCommitted, max(silenceFloorSample, earliestAvailableSample))
        return min(latestSeenSample, floored)
    }

    /// Estimates the monotonic audio timestamp corresponding to a global sample offset.
    func audioStartedAt(forSample sample: Int64) -> TimeInterval? {
        guard let latestFrameEndedAt else { return nil }
        let deltaSeconds = Double(latestSeenSample - sample) / Double(sampleRate)
        return latestFrameEndedAt - deltaSeconds
    }

    /// Reads contiguous PCM16 bytes for `[fromSample, toSampleExclusive)`.
    /// Clamps cleanly to `[earliestAvailableSample, latestSeenSample)`.
    func readPCM16(fromSample: Int64, toSampleExclusive: Int64? = nil) -> (actualStartSample: Int64, data: Data) {
        guard latestSeenSample > earliestAvailableSample else {
            return (earliestAvailableSample, Data())
        }
        let actualFrom = max(fromSample, earliestAvailableSample)
        let actualTo = min(toSampleExclusive ?? latestSeenSample, latestSeenSample)
        guard actualTo > actualFrom else {
            return (actualFrom, Data())
        }

        let byteCount = Int(actualTo - actualFrom) * 2
        var result = Data(count: byteCount)
        let physByteOffset = physicalByteIndex(forSample: actualFrom)
        let firstCopy = min(byteCount, capacityBytes - physByteOffset)
        let secondCopy = byteCount - firstCopy

        storage.withUnsafeBytes { source in
            result.withUnsafeMutableBytes { destination in
                guard let sourceBase = source.baseAddress,
                      let destBase = destination.baseAddress else { return }
                destBase.copyMemory(from: sourceBase.advanced(by: physByteOffset), byteCount: firstCopy)
                if secondCopy > 0 {
                    destBase.advanced(by: firstCopy).copyMemory(from: sourceBase, byteCount: secondCopy)
                }
            }
        }
        return (actualFrom, result)
    }

    mutating func clear() {
        earliestAvailableSample = 0
        latestSeenSample = 0
        committedUpToSample = 0
        silenceFloorSample = 0
        continuousSilenceSamples = 0
        latestFrameEndedAt = nil
    }

    private func physicalByteIndex(forSample globalSample: Int64) -> Int {
        let cap = Int64(capacitySamples)
        let mod = Int(globalSample % cap)
        let normalized = mod >= 0 ? mod : mod + capacitySamples
        return normalized * 2
    }
}
