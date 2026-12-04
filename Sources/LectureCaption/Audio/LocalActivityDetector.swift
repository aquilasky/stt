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
    private struct FrameFeatures {
        let levelDBFS: Float
        let speechBandDBFS: Float
        let zeroCrossingRate: Float
    }

    private struct BiquadBandpassFilter {
        private var sampleRate: Double = 0
        private var b0: Float = 0
        private var b1: Float = 0
        private var b2: Float = 0
        private var a1: Float = 0
        private var a2: Float = 0
        private var z1: Float = 0
        private var z2: Float = 0

        mutating func configureIfNeeded(sampleRate: Double) {
            guard sampleRate > 0, sampleRate != self.sampleRate else { return }
            self.sampleRate = sampleRate
            z1 = 0
            z2 = 0

            let lowHz = min(300.0, sampleRate * 0.1)
            let highHz = min(3_400.0, sampleRate * 0.45)
            guard highHz > lowHz else {
                b0 = 1; b1 = 0; b2 = 0; a1 = 0; a2 = 0
                return
            }

            let centerHz = sqrt(lowHz * highHz)
            let q = centerHz / (highHz - lowHz)
            let omega = 2.0 * Double.pi * centerHz / sampleRate
            let alpha = sin(omega) / (2.0 * q)
            let a0 = 1.0 + alpha

            b0 = Float(alpha / a0)
            b1 = 0
            b2 = Float(-alpha / a0)
            a1 = Float((-2.0 * cos(omega)) / a0)
            a2 = Float((1.0 - alpha) / a0)
        }

        mutating func reset() {
            z1 = 0
            z2 = 0
        }

        mutating func filter(
            input: UnsafePointer<Float>,
            output: UnsafeMutablePointer<Float>,
            count: Int
        ) {
            var state1 = z1
            var state2 = z2
            for index in 0..<count {
                let x = input[index]
                let y = b0 * x + state1
                state1 = b1 * x - a1 * y + state2
                state2 = b2 * x - a2 * y
                output[index] = y
            }
            z1 = state1
            z2 = state2
        }
    }

    private struct SlidingMinimumWindow {
        private let windowDuration: TimeInterval
        private let capacity: Int
        private var entries: [(level: Float, duration: TimeInterval)]
        private var head = 0
        private var count = 0
        private var totalDuration: TimeInterval = 0

        init(windowDuration: TimeInterval, analysisWindow: TimeInterval) {
            self.windowDuration = max(windowDuration, 0.02)
            let baseSlots = Int((self.windowDuration / max(analysisWindow, 0.005)).rounded(.up))
            capacity = max(4, baseSlots * 2)
            entries = Array(repeating: (level: -96, duration: 0), count: capacity)
        }

        mutating func append(level: Float, duration: TimeInterval) {
            guard duration > 0 else { return }
            if count == capacity {
                totalDuration -= entries[head].duration
                head = (head + 1) % capacity
                count -= 1
            }
            let tail = (head + count) % capacity
            entries[tail] = (level: level, duration: duration)
            count += 1
            totalDuration += duration

            while count > 1, totalDuration - entries[head].duration >= windowDuration {
                totalDuration -= entries[head].duration
                head = (head + 1) % capacity
                count -= 1
            }
        }

        var rollingMinimumDBFS: Float? {
            guard count > 0, totalDuration >= windowDuration else { return nil }
            var minimum = Float.greatestFiniteMagnitude
            for offset in 0..<count {
                let value = entries[(head + offset) % capacity].level
                if value < minimum {
                    minimum = value
                }
            }
            return minimum
        }

        mutating func reset() {
            head = 0
            count = 0
            totalDuration = 0
        }
    }

    private let configuration: LocalActivityConfiguration
    private let minimumActivationDBFS: Float
    private let floorDBFS: Float
    private var manualThresholdDBFS: Float?

    private(set) var isActive = false
    private(set) var noiseFloorDBFS: Float
    private var activationDuration: TimeInterval = 0
    private var releaseDuration: TimeInterval = 0
    private var levelScratchBuffer: [Float] = []
    private var speechBandScratchBuffer: [Float] = []
    private var speechBandFilter = BiquadBandpassFilter()
    private var minimumWindow: SlidingMinimumWindow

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
        minimumWindow = SlidingMinimumWindow(
            windowDuration: configuration.minimumStatisticsWindow,
            analysisWindow: configuration.analysisWindow
        )
    }

    mutating func process(_ frame: PCM16Frame) -> LocalActivityMeasurement {
        let duration = frame.duration

        if let manualThreshold = manualThresholdDBFS {
            let level = analyzeFrame(frame.data, sampleRate: frame.sampleRate, computeSpeechFeatures: false).levelDBFS
            let releaseThreshold = manualThreshold - 3
            let event = updateManualState(
                level: level,
                duration: duration,
                activationThreshold: manualThreshold,
                releaseThreshold: releaseThreshold
            )
            return LocalActivityMeasurement(
                levelDBFS: level,
                noiseFloorDBFS: noiseFloorDBFS,
                isActive: isActive,
                event: event
            )
        }

        let features = analyzeFrame(frame.data, sampleRate: frame.sampleRate, computeSpeechFeatures: true)
        let level = features.levelDBFS
        let speechBandRatioDB = features.speechBandDBFS - level
        let hasSpeechCharacteristics = speechBandRatioDB >= configuration.minimumSpeechBandRatioDB
            || (features.zeroCrossingRate >= configuration.minimumUnvoicedZCR && level > floorDBFS + 6)

        updateMinimumStatisticsFloor(level: level, duration: duration)

        let snrActivation = noiseFloorDBFS + configuration.activationAboveNoiseFloor
        let activationThreshold: Float
        if hasSpeechCharacteristics {
            let speechFloor = min(
                minimumActivationDBFS,
                minimumActivationDBFS - configuration.quietSpeechActivationRelaxationDB
            )
            activationThreshold = max(snrActivation, speechFloor)
        } else {
            activationThreshold = max(
                snrActivation,
                max(minimumActivationDBFS, configuration.nonSpeechMinimumActivationDBFS)
            )
        }
        let releaseThreshold = noiseFloorDBFS + configuration.releaseAboveNoiseFloor

        var event: LocalActivityEvent = .none

        if isActive {
            if level < releaseThreshold {
                releaseDuration += duration
                if releaseDuration >= configuration.releaseHold {
                    isActive = false
                    releaseDuration = 0
                    event = .stopped
                }
            } else {
                releaseDuration = 0
            }
            // While speech is active, only lower the noise floor on quieter syllable valleys;
            // upward floor drift is gated solely by sliding Minimum Statistics.
            if level < noiseFloorDBFS {
                noiseFloorDBFS = max((noiseFloorDBFS * 0.95) + (level * 0.05), floorDBFS)
            }
        } else if level >= activationThreshold {
            activationDuration += duration
            if activationDuration >= configuration.activationHold {
                isActive = true
                activationDuration = 0
                event = .started
            }
        } else {
            activationDuration = 0
            if level < noiseFloorDBFS || !hasSpeechCharacteristics {
                noiseFloorDBFS = (noiseFloorDBFS * 0.95) + (level * 0.05)
                noiseFloorDBFS = min(max(noiseFloorDBFS, floorDBFS), -20)
            }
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
        speechBandFilter.reset()
        minimumWindow.reset()
    }

    private mutating func updateManualState(
        level: Float,
        duration: TimeInterval,
        activationThreshold: Float,
        releaseThreshold: Float
    ) -> LocalActivityEvent {
        if isActive {
            if level < releaseThreshold {
                releaseDuration += duration
                if releaseDuration >= configuration.releaseHold {
                    isActive = false
                    releaseDuration = 0
                    return .stopped
                }
            } else {
                releaseDuration = 0
            }
        } else if level >= activationThreshold {
            activationDuration += duration
            if activationDuration >= configuration.activationHold {
                isActive = true
                activationDuration = 0
                return .started
            }
        } else {
            activationDuration = 0
        }
        return .none
    }

    private mutating func updateMinimumStatisticsFloor(level: Float, duration: TimeInterval) {
        minimumWindow.append(level: level, duration: duration)
        guard let rollingMin = minimumWindow.rollingMinimumDBFS,
              rollingMin > noiseFloorDBFS + configuration.minimumStatisticsRiseMarginDB else {
            return
        }
        let targetFloor = min(rollingMin - 1.0, configuration.maximumAdaptiveNoiseDBFS)
        guard targetFloor > noiseFloorDBFS else { return }
        let alpha = Float(min(max(1.0 - exp(-duration / 0.25), 0.02), 0.5))
        noiseFloorDBFS = (noiseFloorDBFS * (1 - alpha)) + (targetFloor * alpha)
    }

    private mutating func analyzeFrame(
        _ data: Data,
        sampleRate: Double,
        computeSpeechFeatures: Bool
    ) -> FrameFeatures {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else {
            return FrameFeatures(levelDBFS: floorDBFS, speechBandDBFS: floorDBFS, zeroCrossingRate: 0)
        }

        if levelScratchBuffer.count < sampleCount {
            levelScratchBuffer = [Float](repeating: 0, count: sampleCount)
        }
        if computeSpeechFeatures {
            if speechBandScratchBuffer.count < sampleCount {
                speechBandScratchBuffer = [Float](repeating: 0, count: sampleCount)
            }
            speechBandFilter.configureIfNeeded(sampleRate: sampleRate)
        }

        var meanSquare: Float = 0
        var speechBandMeanSquare: Float = 0
        var zeroCrossings = 0
        var scale = Float(Int16.max)
        let count = vDSP_Length(sampleCount)
        let deadZone = configuration.zeroCrossingDeadZone

        data.withUnsafeBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)
            guard samples.count >= sampleCount, let inputBase = samples.baseAddress else { return }

            if computeSpeechFeatures {
                var previousSign: Int8 = 0
                for index in 0..<sampleCount {
                    let sample = inputBase[index]
                    let sign: Int8
                    if sample > deadZone {
                        sign = 1
                    } else if sample < -deadZone {
                        sign = -1
                    } else {
                        continue
                    }
                    if previousSign != 0, sign != previousSign {
                        zeroCrossings += 1
                    }
                    previousSign = sign
                }
            }

            levelScratchBuffer.withUnsafeMutableBufferPointer { scratch in
                guard let scratchBase = scratch.baseAddress else { return }
                vDSP_vflt16(inputBase, 1, scratchBase, 1, count)
                vDSP_vsdiv(scratchBase, 1, &scale, scratchBase, 1, count)
                vDSP_measqv(scratchBase, 1, &meanSquare, count)

                if computeSpeechFeatures {
                    speechBandScratchBuffer.withUnsafeMutableBufferPointer { band in
                        guard let bandBase = band.baseAddress else { return }
                        speechBandFilter.filter(input: scratchBase, output: bandBase, count: sampleCount)
                        vDSP_measqv(bandBase, 1, &speechBandMeanSquare, count)
                    }
                }
            }
        }

        let levelDBFS = dbfs(fromMeanSquare: meanSquare)
        let speechBandDBFS = computeSpeechFeatures ? dbfs(fromMeanSquare: speechBandMeanSquare) : floorDBFS
        let zcr = computeSpeechFeatures ? Float(zeroCrossings) / Float(sampleCount) : 0
        return FrameFeatures(
            levelDBFS: levelDBFS,
            speechBandDBFS: speechBandDBFS,
            zeroCrossingRate: zcr
        )
    }

    private func dbfs(fromMeanSquare meanSquare: Float) -> Float {
        let rms = sqrt(meanSquare)
        guard rms > 0 else { return floorDBFS }
        return max(20 * log10(rms), floorDBFS)
    }
}
