import Foundation

struct PreRollAudioBuffer {
    let maximumDuration: TimeInterval
    let sampleRate: Double

    private let capacityBytes: Int
    private var ring: [UInt8]
    private var writeIndex = 0
    private var count = 0

    init(maximumDuration: TimeInterval = 0.8, sampleRate: Double = 16_000) {
        precondition(maximumDuration > 0)
        precondition(sampleRate > 0)
        self.maximumDuration = maximumDuration
        self.sampleRate = sampleRate
        let capacity = Int((maximumDuration * sampleRate).rounded(.down)) * 2
        capacityBytes = capacity
        ring = [UInt8](repeating: 0, count: capacity)
    }

    var duration: TimeInterval {
        Double(count) / (sampleRate * 2)
    }

    var data: Data {
        guard count > 0 else { return Data() }
        var result = Data(count: count)
        let readIndex = (writeIndex - count + capacityBytes) % capacityBytes
        let firstChunk = min(count, capacityBytes - readIndex)
        let secondChunk = count - firstChunk

        ring.withUnsafeBytes { source in
            result.withUnsafeMutableBytes { destination in
                guard let sourceBase = source.baseAddress,
                      let destBase = destination.baseAddress else { return }
                destBase.copyMemory(from: sourceBase.advanced(by: readIndex), byteCount: firstChunk)
                if secondChunk > 0 {
                    destBase.advanced(by: firstChunk).copyMemory(from: sourceBase, byteCount: secondChunk)
                }
            }
        }
        return result
    }

    mutating func append(_ frame: PCM16Frame) {
        precondition(frame.sampleRate == sampleRate)
        guard capacityBytes > 0, !frame.data.isEmpty else { return }

        frame.data.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return }
            let incomingCount = source.count
            ring.withUnsafeMutableBytes { destination in
                guard let destBase = destination.baseAddress else { return }
                if incomingCount >= capacityBytes {
                    let offset = incomingCount - capacityBytes
                    destBase.copyMemory(from: sourceBase.advanced(by: offset), byteCount: capacityBytes)
                    writeIndex = 0
                    count = capacityBytes
                    return
                }

                let firstChunk = min(incomingCount, capacityBytes - writeIndex)
                destBase.advanced(by: writeIndex).copyMemory(from: sourceBase, byteCount: firstChunk)
                let remaining = incomingCount - firstChunk
                if remaining > 0 {
                    destBase.copyMemory(from: sourceBase.advanced(by: firstChunk), byteCount: remaining)
                }
                writeIndex = (writeIndex + incomingCount) % capacityBytes
                count = min(count + incomingCount, capacityBytes)
            }
        }
    }

    mutating func removeAll() {
        writeIndex = 0
        count = 0
    }
}
