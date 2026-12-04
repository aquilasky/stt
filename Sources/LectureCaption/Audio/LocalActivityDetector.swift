import Accelerate
import Foundation

enum LocalActivityEvent: Equatable, Sendable {
    case none
    case started
    case stopped
}

struct LocalActivityMeasurement: Equatable, Sendable {
    let levelDBFS: Float
    let noiseFloorDBFS: Float
    let isActive: Bool
    let event: LocalActivityEvent
}

struct LocalActivityDetector {
    private let configuration: LocalActivityConfiguration
    private let minimumActivationDBFS: Float
    private let floorDBFS: Float
    private var manualThresholdDBFS: Float?

    private(set) var isActive = false
    private(set) var noiseFloorDBFS: Float
    private var activationDuration: TimeInterval = 0
    private var releaseDuration: TimeInterval = 0
    private var stableActiveDuration: TimeInterval = 0
    private var activeLevelEstimate: Float?
    private var levelScratchBuffer: [Float] = []

    init(
        configuration: LocalActivityConfiguration = .init(),
        initialNoiseFloorDBFS: Float = -60,
        minimumActivationDBFS: Float = -45,
        floorDBFS: Float = -96,
        manualThresholdDBFS: Float? = nil
    ) {
        self.configuration = configuration
        self.minimumActivationDBFS = minimumActivationDBFS
        self.floorDBFS = floorDBFS
        self.manualThresholdDBFS = manualThresholdDBFS
        noiseFloorDBFS = initialNoiseFloorDBFS
    }

    mutating func process(_ frame: PCM16Frame) -> LocalActivityMeasurement {
        let level = calculateLevelDBFS(frame.data)
        let duration = frame.duration
        let activationThreshold = manualThresholdDBFS ?? max(noiseFloorDBFS + configuration.activationAboveNoiseFloor, minimumActivationDBFS)
        let releaseThreshold = manualThresholdDBFS.map { $0 - 3 } ?? (noiseFloorDBFS + configuration.releaseAboveNoiseFloor)

        var event: LocalActivityEvent = .none

        if isActive {
            if level < releaseThreshold {
                releaseDuration += duration
                if releaseDuration >= configuration.releaseHold {
                    isActive = false
                    releaseDuration = 0
                    stableActiveDuration = 0
                    activeLevelEstimate = nil
                    event = .stopped
                }
            } else {
                releaseDuration = 0
                updateStableNoiseFloor(level: level, duration: duration)
            }
        } else if level >= activationThreshold {
            activationDuration += duration
            if activationDuration >= configuration.activationHold {
                isActive = true
                activationDuration = 0
                stableActiveDuration = 0
                activeLevelEstimate = level
                event = .started
            }
        } else {
            activationDuration = 0
            // The detector learns the acoustic floor only while inactive.
            noiseFloorDBFS = (noiseFloorDBFS * 0.95) + (level * 0.05)
            noiseFloorDBFS = min(max(noiseFloorDBFS, floorDBFS), -20)
        }

        return LocalActivityMeasurement(
            levelDBFS: level,
            noiseFloorDBFS: noiseFloorDBFS,
            isActive: isActive,
            event: event
        )
    }

    mutating func setManualThreshold(_ threshold: Float?) {
        manualThresholdDBFS = threshold
        activationDuration = 0
        releaseDuration = 0
    }

    private mutating func updateStableNoiseFloor(level: Float, duration: TimeInterval) {
        guard level <= configuration.maximumAdaptiveNoiseDBFS else {
            stableActiveDuration = 0
            activeLevelEstimate = level
            return
        }

        let estimate = activeLevelEstimate ?? level
        if abs(level - estimate) <= configuration.stableNoiseToleranceDB {
            stableActiveDuration += duration
        } else {
            stableActiveDuration = 0
        }
        activeLevelEstimate = (estimate * 0.9) + (level * 0.1)

        guard stableActiveDuration >= configuration.stableNoiseHold else { return }
        noiseFloorDBFS = (noiseFloorDBFS * 0.98) + (level * 0.02)
        noiseFloorDBFS = min(max(noiseFloorDBFS, floorDBFS), configuration.maximumAdaptiveNoiseDBFS)
    }

    private mutating func calculateLevelDBFS(_ data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return floorDBFS }

        if levelScratchBuffer.count < sampleCount {
            levelScratchBuffer = [Float](repeating: 0, count: sampleCount)
        }

        var meanSquare: Float = 0
        var scale = Float(Int16.max)
        let count = vDSP_Length(sampleCount)

        data.withUnsafeBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)
            guard samples.count >= sampleCount, let inputBase = samples.baseAddress else { return }
            levelScratchBuffer.withUnsafeMutableBufferPointer { scratch in
                guard let scratchBase = scratch.baseAddress else { return }
                vDSP_vflt16(inputBase, 1, scratchBase, 1, count)
                vDSP_vsdiv(scratchBase, 1, &scale, scratchBase, 1, count)
                vDSP_measqv(scratchBase, 1, &meanSquare, count)
            }
        }

        let rms = sqrt(meanSquare)
        guard rms > 0 else { return floorDBFS }
        return max(20 * log10(rms), floorDBFS)
    }
}
