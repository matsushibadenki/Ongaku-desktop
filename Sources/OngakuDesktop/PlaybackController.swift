@preconcurrency import AVFoundation
import Accelerate
import AppKit
import Combine
import Foundation
import OSLog
#if canImport(OngakuAudioDSP)
import OngakuAudioDSP
#endif

struct StereoLevels: Equatable, Sendable {
    var left: Double
    var right: Double

    static let silent = StereoLevels(left: 0, right: 0)
}

struct StereoSpectrum: Equatable, Sendable {
    static let bandCount = 48

    var left: [Double]
    var right: [Double]

    static let silent = StereoSpectrum(
        left: Array(repeating: 0, count: bandCount),
        right: Array(repeating: 0, count: bandCount)
    )
}

struct AudioVisualizationSnapshot: Equatable, Sendable {
    let levels: StereoLevels
    let spectrum: StereoSpectrum
}

enum PlaybackMode: String, CaseIterable, Identifiable, Sendable {
    case sequential
    case repeatOne
    case repeatAll
    case repeatAlbum
    case shuffle

    var id: String { rawValue }
    var localizationKey: String { "player.mode.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .sequential: "arrow.right"
        case .repeatOne: "repeat.1"
        case .repeatAll: "repeat"
        case .repeatAlbum: "square.stack.3d.up"
        case .shuffle: "shuffle"
        }
    }
}

enum PlaybackQueueNavigator {
    nonisolated static func nextTrack(
        after current: Track,
        in queue: [Track],
        mode: PlaybackMode,
        randomIndex: (Int) -> Int = { Int.random(in: 0..<$0) }
    ) -> Track? {
        let queue = queue.filter {
            !$0.isExcludedFromPlayback || $0.id == current.id
        }
        switch mode {
        case .sequential:
            guard let index = queue.firstIndex(where: { $0.id == current.id }) else {
                return queue.first
            }
            let nextIndex = queue.index(after: index)
            return nextIndex < queue.endIndex ? queue[nextIndex] : nil

        case .repeatOne:
            return current

        case .repeatAll:
            guard !queue.isEmpty else { return nil }
            guard let index = queue.firstIndex(where: { $0.id == current.id }) else {
                return queue.first
            }
            let nextIndex = queue.index(after: index)
            return nextIndex < queue.endIndex ? queue[nextIndex] : queue.first

        case .repeatAlbum:
            let albumTracks = queue.filter {
                $0.albumID == current.albumID
            }
            guard !albumTracks.isEmpty else { return current }
            guard let index = albumTracks.firstIndex(where: { $0.id == current.id }) else {
                return albumTracks.first
            }
            let nextIndex = albumTracks.index(after: index)
            return nextIndex < albumTracks.endIndex ? albumTracks[nextIndex] : albumTracks.first

        case .shuffle:
            let candidates = queue.filter { $0.id != current.id }
            guard !candidates.isEmpty else { return queue.first ?? current }
            let index = min(max(randomIndex(candidates.count), 0), candidates.count - 1)
            return candidates[index]
        }
    }

    nonisolated static func previousTrack(
        before current: Track,
        in queue: [Track],
        mode: PlaybackMode,
        randomIndex: (Int) -> Int = { Int.random(in: 0..<$0) }
    ) -> Track? {
        let queue = queue.filter {
            !$0.isExcludedFromPlayback || $0.id == current.id
        }
        switch mode {
        case .sequential, .repeatOne:
            guard let index = queue.firstIndex(where: { $0.id == current.id }),
                  index > queue.startIndex else { return nil }
            return queue[queue.index(before: index)]

        case .repeatAll:
            guard !queue.isEmpty else { return nil }
            guard let index = queue.firstIndex(where: { $0.id == current.id }) else {
                return queue.last
            }
            return index > queue.startIndex ? queue[queue.index(before: index)] : queue.last

        case .repeatAlbum:
            let albumTracks = queue.filter { $0.albumID == current.albumID }
            guard !albumTracks.isEmpty else { return current }
            guard let index = albumTracks.firstIndex(where: { $0.id == current.id }) else {
                return albumTracks.last
            }
            return index > albumTracks.startIndex
                ? albumTracks[albumTracks.index(before: index)] : albumTracks.last

        case .shuffle:
            let candidates = queue.filter { $0.id != current.id }
            guard !candidates.isEmpty else { return queue.first ?? current }
            let index = min(max(randomIndex(candidates.count), 0), candidates.count - 1)
            return candidates[index]
        }
    }
}

struct PlaybackSessionTracker: Sendable {
    private(set) var sessionID: UUID?

    mutating func begin(
        trackID: Track.ID,
        position: TimeInterval,
        occurredAt: Date = .now
    ) -> PlaybackEvent? {
        guard sessionID == nil else { return nil }
        let id = UUID()
        sessionID = id
        return PlaybackEvent(
            trackID: trackID,
            kind: .started,
            occurredAt: occurredAt,
            position: position,
            playbackSessionID: id
        )
    }

    mutating func finish(
        trackID: Track.ID,
        kind: PlaybackEvent.Kind,
        position: TimeInterval,
        occurredAt: Date = .now
    ) -> PlaybackEvent? {
        guard let id = sessionID else { return nil }
        sessionID = nil
        return PlaybackEvent(
            trackID: trackID,
            kind: kind,
            occurredAt: occurredAt,
            position: position,
            playbackSessionID: id
        )
    }
}

enum StereoLevelMath {
    private static let floorDecibels = -60.0

    nonisolated static func normalizedRMS(_ samples: [Float]) -> Double {
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return 0 }
            return normalizedRMS(baseAddress, count: buffer.count, stride: 1)
        }
    }

    nonisolated static func normalizedRMS(
        _ samples: UnsafePointer<Float>,
        count: Int,
        stride: Int
    ) -> Double {
        guard count > 0 else { return 0 }
        var squareSum = 0.0
        var index = 0
        for _ in 0..<count {
            let sample = Double(samples[index])
            squareSum += sample * sample
            index += stride
        }
        let rms = sqrt(squareSum / Double(count))
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(max((decibels - floorDecibels) / -floorDecibels, 0), 1)
    }

    nonisolated static func measure(_ buffer: AVAudioPCMBuffer) -> StereoLevels {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channels = buffer.floatChannelData else { return .silent }

        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return .silent }
        if buffer.format.isInterleaved {
            let left = normalizedRMS(channels[0], count: frameCount, stride: channelCount)
            let right = channelCount > 1
                ? normalizedRMS(channels[0] + 1, count: frameCount, stride: channelCount)
                : left
            return StereoLevels(left: left, right: right)
        }

        let left = normalizedRMS(channels[0], count: frameCount, stride: 1)
        let right = channelCount > 1
            ? normalizedRMS(channels[1], count: frameCount, stride: 1)
            : left
        return StereoLevels(left: left, right: right)
    }
}

enum SpectrumMath {
    private static let floorDecibels = -72.0

    nonisolated static func normalizedBands(
        samples: [Float],
        sampleRate: Double,
        bandCount: Int = StereoSpectrum.bandCount
    ) -> [Double] {
        guard samples.count >= 64, sampleRate > 0, bandCount > 0 else {
            return Array(repeating: 0, count: max(bandCount, 0))
        }
        let transformSize = 1 << Int(floor(log2(Double(min(samples.count, 4_096)))))
        let halfSize = transformSize / 2
        let log2Size = vDSP_Length(log2(Double(transformSize)))
        guard let setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else {
            return Array(repeating: 0, count: bandCount)
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: transformSize)
        var windowed = [Float](repeating: 0, count: transformSize)
        var real = [Float](repeating: 0, count: halfSize)
        var imaginary = [Float](repeating: 0, count: halfSize)
        var magnitudes = [Float](repeating: 0, count: halfSize)
        let input = Array(samples.suffix(transformSize))
        vDSP_hann_window(&window, vDSP_Length(transformSize), Int32(vDSP_HANN_NORM))
        vDSP_vmul(input, 1, window, 1, &windowed, 1, vDSP_Length(transformSize))

        windowed.withUnsafeBufferPointer { inputPointer in
            real.withUnsafeMutableBufferPointer { realPointer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                    guard let inputBase = inputPointer.baseAddress,
                          let realBase = realPointer.baseAddress,
                          let imaginaryBase = imaginaryPointer.baseAddress else { return }
                    inputBase.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) {
                        complexPointer in
                        var split = DSPSplitComplex(
                            realp: realBase,
                            imagp: imaginaryBase
                        )
                        vDSP_ctoz(
                            complexPointer,
                            2,
                            &split,
                            1,
                            vDSP_Length(halfSize)
                        )
                        vDSP_fft_zrip(
                            setup,
                            &split,
                            1,
                            log2Size,
                            FFTDirection(kFFTDirection_Forward)
                        )
                        vDSP_zvmags(
                            &split,
                            1,
                            &magnitudes,
                            1,
                            vDSP_Length(halfSize)
                        )
                    }
                }
            }
        }

        let lowestFrequency = 50.0
        let highestFrequency = min(18_000, sampleRate * 0.46)
        guard highestFrequency > lowestFrequency else {
            return Array(repeating: 0, count: bandCount)
        }
        let frequencyRatio = bandCount > 1
            ? pow(highestFrequency / lowestFrequency, 1 / Double(bandCount - 1))
            : 1
        let frequencyResolution = sampleRate / Double(transformSize)
        let scale = 2 / Double(transformSize)

        return (0..<bandCount).map { band in
            let center = lowestFrequency * pow(frequencyRatio, Double(band))
            let edgeRatio = sqrt(frequencyRatio)
            let lowerIndex = max(Int(floor(center / edgeRatio / frequencyResolution)), 1)
            let upperIndex = min(
                Int(ceil(center * edgeRatio / frequencyResolution)),
                halfSize - 1
            )
            let peakPower = lowerIndex <= upperIndex
                ? magnitudes[lowerIndex...upperIndex].max() ?? 0
                : 0
            let magnitude = max(sqrt(Double(peakPower)) * scale, 0.000_000_1)
            let decibels = 20 * log10(magnitude)
            return min(max((decibels - floorDecibels) / -floorDecibels, 0), 1)
        }
    }

    nonisolated static func measure(_ buffer: AVAudioPCMBuffer) -> StereoSpectrum {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 1, channelCount > 0,
              let channels = buffer.floatChannelData else { return .silent }

        let left = samples(
            channels: channels,
            frameCount: frameCount,
            channelCount: channelCount,
            channel: 0,
            isInterleaved: buffer.format.isInterleaved
        )
        let right = channelCount > 1
            ? samples(
                channels: channels,
                frameCount: frameCount,
                channelCount: channelCount,
                channel: 1,
                isInterleaved: buffer.format.isInterleaved
            )
            : left
        return StereoSpectrum(
            left: normalizedBands(samples: left, sampleRate: buffer.format.sampleRate),
            right: normalizedBands(samples: right, sampleRate: buffer.format.sampleRate)
        )
    }

    nonisolated static func smoothed(
        current: [Double],
        target: [Double]
    ) -> [Double] {
        target.enumerated().map { index, value in
            let existing = current.indices.contains(index) ? current[index] : 0
            let response = value > existing ? 0.72 : 0.20
            return existing + ((value - existing) * response)
        }
    }

    private nonisolated static func samples(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        frameCount: Int,
        channelCount: Int,
        channel: Int,
        isInterleaved: Bool
    ) -> [Float] {
        if isInterleaved {
            return (0..<frameCount).map { channels[0][$0 * channelCount + channel] }
        }
        return Array(UnsafeBufferPointer(start: channels[channel], count: frameCount))
    }
}

enum AudioVisualizationConfiguration {
    static let tapBufferSize: AVAudioFrameCount = 1_024
    static let maximumRefreshRate = 60.0
}

enum VUMeterBallistics {
    // A real VU needle rises decisively and settles more slowly. Using time
    // constants keeps that character stable when the audio callback cadence varies.
    private static let attackTime: TimeInterval = 0.065
    private static let releaseTime: TimeInterval = 0.22

    nonisolated static func smoothed(
        current: Double,
        target: Double,
        elapsed: TimeInterval
    ) -> Double {
        let clampedCurrent = min(max(current, 0), 1)
        let clampedTarget = min(max(target, 0), 1)
        let interval = min(max(elapsed, 1.0 / 240.0), 0.1)
        let timeConstant = clampedTarget > clampedCurrent ? attackTime : releaseTime
        let response = 1 - exp(-interval / timeConstant)
        return clampedCurrent + ((clampedTarget - clampedCurrent) * response)
    }
}

final class StereoMeterThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastEmission: TimeInterval = 0

    init(maximumRefreshRate: Double = AudioVisualizationConfiguration.maximumRefreshRate) {
        minimumInterval = 1 / max(maximumRefreshRate, 1)
    }

    func shouldEmit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard now - lastEmission >= minimumInterval else { return false }
        lastEmission = now
        return true
    }
}

struct PlaybackRecoveryRequest: Equatable, Sendable {
    let position: TimeInterval
    let shouldResume: Bool
}

struct PlaybackRecoveryState: Equatable, Sendable {
    private(set) var isSleeping = false
    private var positionBeforeSleep: TimeInterval = 0
    private var wasPlayingBeforeSleep = false

    mutating func prepareForSleep(position: TimeInterval, isPlaying: Bool) {
        isSleeping = true
        positionBeforeSleep = max(position, 0)
        wasPlayingBeforeSleep = isPlaying
    }

    mutating func requestAfterWake() -> PlaybackRecoveryRequest? {
        guard isSleeping else { return nil }
        isSleeping = false
        defer {
            positionBeforeSleep = 0
            wasPlayingBeforeSleep = false
        }
        return PlaybackRecoveryRequest(
            position: positionBeforeSleep,
            shouldResume: wasPlayingBeforeSleep
        )
    }
}

struct GaplessAudioFormat: Equatable, Sendable {
    let sampleRate: Double
    let channelCount: UInt32
    let commonFormat: UInt
    let isInterleaved: Bool

    init(_ format: AVAudioFormat) {
        sampleRate = format.sampleRate
        channelCount = format.channelCount
        commonFormat = UInt(format.commonFormat.rawValue)
        isInterleaved = format.isInterleaved
    }

    init(
        sampleRate: Double,
        channelCount: UInt32,
        commonFormat: UInt,
        isInterleaved: Bool
    ) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.commonFormat = commonFormat
        self.isInterleaved = isInterleaved
    }

    func canSharePlayerNode(with other: Self) -> Bool {
        abs(sampleRate - other.sampleRate) < 0.5
            && channelCount == other.channelCount
            && commonFormat == other.commonFormat
            && isInterleaved == other.isInterleaved
    }
}

enum GaplessPrerollPolicy {
    static let leadTime: TimeInterval = 5

    static func shouldPrepare(
        remaining: TimeInterval,
        alreadyPrepared: Bool,
        leadTime: TimeInterval = leadTime
    ) -> Bool {
        !alreadyPrepared && remaining > 0 && remaining <= leadTime
    }
}

enum CrossfadePolicy {
    static let maximumDuration: TimeInterval = 12

    static func effectiveDuration(
        requestedDuration: TimeInterval,
        currentRemaining: TimeInterval,
        nextDuration: TimeInterval,
        isSameAlbum: Bool,
        disablesWithinAlbum: Bool,
        formatsAreCompatible: Bool
    ) -> TimeInterval {
        guard formatsAreCompatible,
              requestedDuration > 0,
              !(disablesWithinAlbum && isSameAlbum) else {
            return 0
        }
        return min(
            max(requestedDuration, 0),
            maximumDuration,
            max(currentRemaining - 0.05, 0),
            max(nextDuration - 0.05, 0)
        )
    }

    static func gains(progress: Double) -> (outgoing: Float, incoming: Float) {
        let clamped = min(max(progress, 0), 1)
        return (
            outgoing: Float(cos(clamped * .pi / 2)),
            incoming: Float(sin(clamped * .pi / 2))
        )
    }

    static func clippingProtectedGains(
        progress: Double,
        outgoingNormalization: Float,
        incomingNormalization: Float,
        preventsClipping: Bool
    ) -> (outgoing: Float, incoming: Float) {
        let transition = gains(progress: progress)
        let outgoing = transition.outgoing * max(outgoingNormalization, 0)
        let incoming = transition.incoming * max(incomingNormalization, 0)
        guard preventsClipping else { return (outgoing, incoming) }
        let summedAmplitude = outgoing + incoming
        let headroom = summedAmplitude > 1 ? 1 / summedAmplitude : 1
        return (outgoing * headroom, incoming * headroom)
    }
}

enum LoudnessNormalizationMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case track
    case album

    var id: String { rawValue }
    var localizationKey: String { "settings.playback.normalization.mode.\(rawValue)" }
}

struct LoudnessNormalizationResult: Equatable, Sendable {
    let gainDB: Double
    let linearGain: Float
    let isLimitedByPeak: Bool

    static let unity = LoudnessNormalizationResult(
        gainDB: 0,
        linearGain: 1,
        isLimitedByPeak: false
    )
}

nonisolated struct AlbumLoudnessMeasurement: Sendable {
    let integratedLUFS: Double
    let samplePeakDBFS: Double?

    // Called on the analysis worker, never on the playback/control thread.
    static func measure(_ analyses: [AudioFeatureAnalysis]) -> Self? {
        guard !Task.isCancelled, !analyses.isEmpty,
              analyses.allSatisfy({ $0.algorithmVersion == AudioFeatureAnalysis.currentAlgorithmVersion
                  && $0.integratedLoudnessLUFS != nil && $0.loudnessBlockEnergies != nil }),
              let value = IntegratedLoudnessMeter.integratedLUFS(
                  blockEnergies: analyses.flatMap { $0.loudnessBlockEnergies ?? [] }) else { return nil }
        let peaks = analyses.compactMap(\.peakDBFS).filter(\.isFinite)
        return Self(integratedLUFS: value,
                    samplePeakDBFS: peaks.count == analyses.count ? peaks.max() : nil)
    }
}

enum LoudnessNormalizationPolicy {
    static let defaultTargetLUFS = -16.0
    static let targetRange = -24.0 ... -10.0
    static let peakCeilingDBFS = -1.0
    static let maximumBoostDB = 12.0
    static let maximumAttenuationDB = -24.0

    nonisolated static func result(
        mode: LoudnessNormalizationMode,
        trackAnalysis: AudioFeatureAnalysis?,
        albumMeasurement: AlbumLoudnessMeasurement? = nil,
        targetLUFS: Double,
        preventsClipping: Bool
    ) -> LoudnessNormalizationResult {
        guard mode != .off, let trackAnalysis,
              trackAnalysis.algorithmVersion == AudioFeatureAnalysis.currentAlgorithmVersion,
              let trackLUFS = trackAnalysis.integratedLoudnessLUFS,
              trackLUFS.isFinite, trackLUFS > -70 else { return .unity }
        let referenceLoudness: Double
        var peakDBFS = trackAnalysis.peakDBFS
        switch mode {
        case .off: return .unity
        case .track: referenceLoudness = trackLUFS
        case .album:
            guard let albumMeasurement else { return .unity }
            referenceLoudness = albumMeasurement.integratedLUFS
            peakDBFS = albumMeasurement.samplePeakDBFS
        }

        let target = min(max(targetLUFS, targetRange.lowerBound), targetRange.upperBound)
        var gainDB = min(
            max(target - referenceLoudness, maximumAttenuationDB),
            maximumBoostDB
        )
        var isLimitedByPeak = false
        if preventsClipping {
            let permittedBoost = peakDBFS.flatMap { $0.isFinite ? peakCeilingDBFS - $0 : nil } ?? 0
            if gainDB > permittedBoost {
                gainDB = permittedBoost
                isLimitedByPeak = true
            }
        }
        return LoudnessNormalizationResult(
            gainDB: gainDB,
            linearGain: Float(pow(10, gainDB / 20)),
            isLimitedByPeak: isLimitedByPeak
        )
    }
}

struct OngakuMixTransitionPlan: Equatable, Sendable {
    let crossfadeDuration: TimeInterval
    let outgoingEndPosition: TimeInterval
    let incomingStartPosition: TimeInterval
    let usesBeatAlignment: Bool
    let harmonicCompatibility: Double
}

enum OngakuMixTransitionPolicy {
    private static let transitionBeatCount = 4.0
    private static let minimumTempoConfidence = 0.4
    private static let maximumTempoDifferenceRatio = 0.08

    nonisolated static func plan(
        baseCrossfadeDuration: TimeInterval,
        currentElapsed: TimeInterval,
        currentAudibleEnd: TimeInterval,
        nextAudibleStart: TimeInterval,
        nextAudibleEnd: TimeInterval,
        currentAnalysis: AudioFeatureAnalysis?,
        nextAnalysis: AudioFeatureAnalysis?
    ) -> OngakuMixTransitionPlan {
        let harmonicCompatibility = OngakuMixHarmonicCompatibility.score(
            firstPitchClass: currentAnalysis?.estimatedKeyPitchClass,
            firstMode: currentAnalysis?.estimatedMode,
            secondPitchClass: nextAnalysis?.estimatedKeyPitchClass,
            secondMode: nextAnalysis?.estimatedMode
        )
        let fallback = OngakuMixTransitionPlan(
            crossfadeDuration: baseCrossfadeDuration,
            outgoingEndPosition: currentAudibleEnd,
            incomingStartPosition: nextAudibleStart,
            usesBeatAlignment: false,
            harmonicCompatibility: harmonicCompatibility
        )
        guard baseCrossfadeDuration > 0,
              harmonicCompatibility >= 0.7,
              let currentAnalysis,
              let nextAnalysis,
              let currentTempo = currentAnalysis.estimatedTempoBPM,
              let nextTempo = nextAnalysis.estimatedTempoBPM,
              currentTempo > 0,
              nextTempo > 0,
              currentAnalysis.tempoConfidence >= minimumTempoConfidence,
              nextAnalysis.tempoConfidence >= minimumTempoConfidence,
              let currentReferenceBeat = currentAnalysis.beatPositions?.first,
              let nextReferenceBeat = nextAnalysis.beatPositions?.first else {
            return fallback
        }
        let tempoDifference = abs(currentTempo - nextTempo) / max(currentTempo, nextTempo)
        guard tempoDifference <= maximumTempoDifferenceRatio else { return fallback }

        let averageTempo = (currentTempo + nextTempo) / 2
        let alignedDuration = min(
            baseCrossfadeDuration,
            transitionBeatCount * 60 / averageTempo
        )
        guard alignedDuration >= 0.5 else { return fallback }
        let outgoingEnd = beat(
            onOrBefore: currentAudibleEnd,
            reference: currentReferenceBeat,
            interval: 60 / currentTempo
        )
        guard outgoingEnd >= currentElapsed + alignedDuration + 0.05 else {
            return fallback
        }
        let incomingAnchor = beat(
            onOrAfter: nextAudibleStart + alignedDuration,
            reference: nextReferenceBeat,
            interval: 60 / nextTempo
        )
        let incomingStart = incomingAnchor - alignedDuration
        guard incomingStart >= nextAudibleStart - 0.001,
              incomingAnchor <= nextAudibleEnd else { return fallback }

        return OngakuMixTransitionPlan(
            crossfadeDuration: alignedDuration,
            outgoingEndPosition: outgoingEnd,
            incomingStartPosition: max(incomingStart, nextAudibleStart),
            usesBeatAlignment: true,
            harmonicCompatibility: harmonicCompatibility
        )
    }

    private nonisolated static func beat(
        onOrBefore target: TimeInterval,
        reference: TimeInterval,
        interval: TimeInterval
    ) -> TimeInterval {
        guard interval > 0 else { return target }
        return reference + floor((target - reference) / interval) * interval
    }

    private nonisolated static func beat(
        onOrAfter target: TimeInterval,
        reference: TimeInterval,
        interval: TimeInterval
    ) -> TimeInterval {
        guard interval > 0 else { return target }
        return reference + ceil((target - reference) / interval) * interval
    }
}

struct AudioSilenceAnalysis: Equatable, Sendable {
    let leadingSilence: TimeInterval
    let trailingSilence: TimeInterval

    static let none = AudioSilenceAnalysis(leadingSilence: 0, trailingSilence: 0)
}

enum SilenceAnalysisPolicy {
    static let maximumScanDuration: TimeInterval = 12
    static let blockDuration: TimeInterval = 0.01
    static let thresholdAmplitude = pow(10.0, -50.0 / 20.0)
    static let safetyPadding: TimeInterval = 0.02

    nonisolated static func silenceDuration(
        rmsBlocks: [Double],
        scannedDuration: TimeInterval,
        direction: ScanDirection
    ) -> TimeInterval {
        guard scannedDuration > 0, !rmsBlocks.isEmpty else { return 0 }
        let silentBlockCount: Int
        switch direction {
        case .leading:
            silentBlockCount = rmsBlocks.firstIndex(where: { $0 > thresholdAmplitude })
                ?? rmsBlocks.count
        case .trailing:
            if let lastAudible = rmsBlocks.lastIndex(where: { $0 > thresholdAmplitude }) {
                silentBlockCount = rmsBlocks.count - lastAudible - 1
            } else {
                silentBlockCount = rmsBlocks.count
            }
        }
        let detected = min(Double(silentBlockCount) * blockDuration, scannedDuration)
        return max(detected - safetyPadding, 0)
    }

    enum ScanDirection: Sendable {
        case leading
        case trailing
    }
}

enum AudioSilenceAnalyzer {
    nonisolated static func analyze(url: URL) throws -> AudioSilenceAnalysis {
        let file = try AVAudioFile(forReading: url)
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0, file.length > 0 else { return .none }

        let maximumFrames = AVAudioFramePosition(
            SilenceAnalysisPolicy.maximumScanDuration * sampleRate
        )
        let scanFrames = min(file.length, maximumFrames)
        let blockFrames = max(
            AVAudioFrameCount(SilenceAnalysisPolicy.blockDuration * sampleRate),
            1
        )

        let leadingBlocks = try rmsBlocks(
            file: file,
            startFrame: 0,
            frameCount: scanFrames,
            blockFrames: blockFrames
        )
        let trailingBlocks = try rmsBlocks(
            file: file,
            startFrame: max(file.length - scanFrames, 0),
            frameCount: scanFrames,
            blockFrames: blockFrames
        )
        let scannedDuration = Double(scanFrames) / sampleRate
        return AudioSilenceAnalysis(
            leadingSilence: SilenceAnalysisPolicy.silenceDuration(
                rmsBlocks: leadingBlocks,
                scannedDuration: scannedDuration,
                direction: .leading
            ),
            trailingSilence: SilenceAnalysisPolicy.silenceDuration(
                rmsBlocks: trailingBlocks,
                scannedDuration: scannedDuration,
                direction: .trailing
            )
        )
    }

    private nonisolated static func rmsBlocks(
        file: AVAudioFile,
        startFrame: AVAudioFramePosition,
        frameCount: AVAudioFramePosition,
        blockFrames: AVAudioFrameCount
    ) throws -> [Double] {
        file.framePosition = startFrame
        var remaining = frameCount
        var blocks: [Double] = []
        var squareSum = 0.0
        var samplesInBlock = 0
        let channelCount = Int(file.processingFormat.channelCount)
        let chunkCapacity: AVAudioFrameCount = 8_192

        while remaining > 0 {
            let requested = AVAudioFrameCount(
                min(remaining, AVAudioFramePosition(chunkCapacity))
            )
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: requested
            ) else { break }
            try file.read(into: buffer, frameCount: requested)
            let framesRead = Int(buffer.frameLength)
            guard framesRead > 0, channelCount > 0,
                  let channels = buffer.floatChannelData else { break }

            for frame in 0..<framesRead {
                if buffer.format.isInterleaved {
                    for channel in 0..<channelCount {
                        let sample = Double(channels[0][frame * channelCount + channel])
                        squareSum += sample * sample
                        samplesInBlock += 1
                    }
                } else {
                    for channel in 0..<channelCount {
                        let sample = Double(channels[channel][frame])
                        squareSum += sample * sample
                        samplesInBlock += 1
                    }
                }

                if samplesInBlock >= Int(blockFrames) * channelCount {
                    blocks.append(sqrt(squareSum / Double(samplesInBlock)))
                    squareSum = 0
                    samplesInBlock = 0
                }
            }
            remaining -= AVAudioFramePosition(framesRead)
        }

        if samplesInBlock > 0 {
            blocks.append(sqrt(squareSum / Double(samplesInBlock)))
        }
        return blocks
    }
}

// AVAudioEngine invokes tap blocks on its realtime messenger queue. Creating this
// block outside PlaybackController prevents it from inheriting MainActor isolation.
func makeStereoMeterTapBlock(
    throttle: StereoMeterThrottle,
    deliver: @escaping @Sendable (AudioVisualizationSnapshot) -> Void
) -> AVAudioNodeTapBlock {
    { buffer, _ in
        guard throttle.shouldEmit() else { return }
        deliver(AudioVisualizationSnapshot(
            levels: StereoLevelMath.measure(buffer),
            spectrum: SpectrumMath.measure(buffer)
        ))
    }
}

@MainActor
final class PlaybackController: ObservableObject {
    private static let signalPathLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "OngakuDesktop",
        category: "AudioSignalPath"
    )
    private static let automaticUpsamplingKey = "audio.automaticUpsampling"
    private static let effectSettingsKey = "audio.effectSettings.v1"
    private static let effectsBypassedKey = "audio.effectsBypassed"
    private static let playbackModeKey = "audio.playbackMode.v1"
    private static let crossfadeDurationKey = "audio.crossfadeDuration.v1"
    private static let disableCrossfadeWithinAlbumKey = "audio.disableCrossfadeWithinAlbum.v1"
    private static let loudnessNormalizationModeKey = "audio.loudnessNormalizationMode.v1"
    private static let loudnessTargetKey = "audio.loudnessTargetLUFS.v2"
    private static let preventsClippingKey = "audio.preventsClipping.v1"

    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published var volume: Double = 0.8 {
        didSet { finalOutputProtection.setVolume(volume, engine: engine) }
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var sourceSampleRate: Double = 0
    @Published private(set) var sourceChannelCount: UInt32 = 0
    @Published private(set) var outputSampleRate: Double = 0
    @Published private(set) var outputChannelCount: UInt32 = 0
    @Published private(set) var stereoLevels = StereoLevels.silent
    @Published private(set) var stereoSpectrum = StereoSpectrum.silent
    @Published private(set) var queueState = PlaybackQueueState()
    @Published private(set) var effectSettings: [RealtimeAudioEffectSetting]
    @Published private(set) var effectsBypassed: Bool
    @Published var playbackMode: PlaybackMode {
        didSet { UserDefaults.standard.set(playbackMode.rawValue, forKey: Self.playbackModeKey) }
    }
    @Published var automaticUpsampling: Bool {
        didSet {
            UserDefaults.standard.set(automaticUpsampling, forKey: Self.automaticUpsamplingKey)
        }
    }
    @Published var crossfadeDuration: Double {
        didSet {
            let clamped = min(max(crossfadeDuration, 0), CrossfadePolicy.maximumDuration)
            if crossfadeDuration != clamped {
                crossfadeDuration = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.crossfadeDurationKey)
        }
    }
    @Published var disableCrossfadeWithinAlbum: Bool {
        didSet {
            UserDefaults.standard.set(
                disableCrossfadeWithinAlbum,
                forKey: Self.disableCrossfadeWithinAlbumKey
            )
        }
    }
    @Published var loudnessNormalizationMode: LoudnessNormalizationMode {
        didSet {
            guard oldValue != loudnessNormalizationMode else { return }
            UserDefaults.standard.set(
                loudnessNormalizationMode.rawValue,
                forKey: Self.loudnessNormalizationModeKey
            )
            applyPlaybackGains(refreshReferences: true)
            logSignalPath(reason: "normalization-mode-changed")
        }
    }
    @Published var loudnessTargetLUFS: Double {
        didSet {
            let clamped = min(
                max(loudnessTargetLUFS, LoudnessNormalizationPolicy.targetRange.lowerBound),
                LoudnessNormalizationPolicy.targetRange.upperBound
            )
            if loudnessTargetLUFS != clamped {
                loudnessTargetLUFS = clamped
                return
            }
            guard oldValue != loudnessTargetLUFS else { return }
            UserDefaults.standard.set(clamped, forKey: Self.loudnessTargetKey)
            applyPlaybackGains(refreshReferences: true)
            logSignalPath(reason: "normalization-target-changed")
        }
    }
    @Published var preventsClipping: Bool {
        didSet {
            guard oldValue != preventsClipping else { return }
            UserDefaults.standard.set(preventsClipping, forKey: Self.preventsClippingKey)
            applyPlaybackGains(refreshReferences: true)
            logSignalPath(reason: "normalization-protection-changed")
        }
    }

    let playbackEventPublisher = PassthroughSubject<PlaybackEvent, Never>()
    let missingTrackPublisher = PassthroughSubject<Track.ID, Never>()

    private let engine = AVAudioEngine()
    private var configuredGraph: AudioGraphConfiguration?
    private var graphConfigurationGeneration: UInt64 = 0
    private let primaryPlayerNode = AVAudioPlayerNode()
    private let secondaryPlayerNode = AVAudioPlayerNode()
    private let playerNodeStopExecutor: PlayerNodeStopCoordinator.Execute?
    private lazy var playerNodeStops: PlayerNodeStopCoordinator = {
        let nodes = [primaryPlayerNode, secondaryPlayerNode]
        if let playerNodeStopExecutor { return PlayerNodeStopCoordinator(nodes: nodes, execute: playerNodeStopExecutor) }
        return PlayerNodeStopCoordinator(nodes: nodes)
    }()
    private var transportMutationID = UUID()
    private let sourceMixerNode = AudioMixerCapacity.makeMixer()
    private var activePlayerIndex = 0
    private var playerNode: AVAudioPlayerNode {
        activePlayerIndex == 0 ? primaryPlayerNode : secondaryPlayerNode
    }
    private var standbyPlayerNode: AVAudioPlayerNode {
        activePlayerIndex == 0 ? secondaryPlayerNode : primaryPlayerNode
    }
    private let effectOutputProtection = EffectOutputProtection()
    private let finalOutputProtection = FinalOutputProtection()
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
    private let effectAudioGain = AudioThreadGainStage(gain: 1)
    private let transportAudioGain = AudioThreadGainStage(gain: 0)
#endif
    private var effectAudioRamp: EffectParameterTransition.Ramp? {
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        return { [weak self] target, duration, current, completion in
            guard let self else { return }
            self.effectAudioGain.ramp(to: target, duration: duration,
                isRunning: { [weak self] in self?.engine.isRunning == true }, isCurrent: current,
                stalled: { [weak self] in self?.engine.pause(); self?.isPlaying = false }, completion: completion)
        }
#else
        return nil
#endif
    }
    private var transportAudioRamp: TransportOutputEnvelope.Ramp? {
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        return { [weak self] target, duration, current, completion in
            guard let self else { return }
            self.transportAudioGain.ramp(to: target, duration: duration,
                isRunning: { [weak self] in self?.engine.isRunning == true }, isCurrent: current,
                stalled: { [weak self] in self?.engine.pause(); self?.isPlaying = false }, completion: completion)
        }
#else
        return nil
#endif
    }

    private let effectPipeline: [AudioEffectNode]
    private lazy var effectParameterTransition = EffectParameterTransition(
        isAudible: { [weak self] in
            guard let self else { return false }
            return (!self.playerNodeStops.isStopping(self.primaryPlayerNode) && self.primaryPlayerNode.isPlaying)
                || (!self.playerNodeStops.isStopping(self.secondaryPlayerNode) && self.secondaryPlayerNode.isPlaying)
        },
        shouldDefer: { [weak self] in
            guard let prepared = self?.prerolledTrack,
                  prepared.crossfadeDuration > 0,
                  let start = prepared.crossfadeStartHostTime else { return false }
            return mach_absolute_time() + AVAudioTime.hostTime(forSeconds: EffectTransitionPolicy.protectionWindow) >= start
        },
        processingLatency: { [weak self] in
            self?.effectPipeline.reduce(0.0) { $0 + $1.transitionLatency } ?? 0
        },
        setEnvelope: { [weak self] gain in
            guard let self else { return }
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
            self.effectAudioGain.setImmediate(gain)
#else
            self.finalOutputProtection.setTransitionGain(gain, engine: self.engine)
#endif
        },
        audioRamp: effectAudioRamp,
        commit: { [weak self] settings in self?.commitEffectSettings(settings) }
    )
    private lazy var transportEnvelope = TransportOutputEnvelope(audioRamp: transportAudioRamp) { [weak self] gain in
        guard let self else { return }
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        self.transportAudioGain.setImmediate(gain)
#else
        self.finalOutputProtection.setTransportGain(gain, engine: self.engine)
#endif
    }
    private var pendingLoad: (track: Track, position: TimeInterval)?
    private struct NormalizationReference {
        let track: AudioFeatureAnalysis?
        let album: AlbumLoudnessMeasurement?
    }
    private var normalizationReferences: [Track.ID: NormalizationReference] = [:]

    private let outputManager = AudioOutputManager()
    private let audioFileOpener: (URL) throws -> AVAudioFile
    private var audioFile: AVAudioFile?
    private var scheduledStartFrame: AVAudioFramePosition = 0
    private var playbackGeneration = UUID()
    // A gapless chain shares a transport generation, node and sometimes track
    // ID (repeat-one). Every scheduled segment still needs its own EOF owner.
    private var activePlaybackScheduleID = UUID()
    private var activePlaybackEnded = false
    private var playbackQueue: [Track] = []
    private var queueUndoStack: [[Track]] = []
    private var lastPublishedPositionBucket = -1
    private var playbackSession = PlaybackSessionTracker()
    private var timer: Timer?
    private var crossfadeTimer: Timer?
    private var isMeterTapInstalled = false
    private let meterThrottle = StereoMeterThrottle()
    private var lastMeterUpdateTime: TimeInterval?
    private var recoveryObservations = Set<AnyCancellable>()
    private var recoveryTask: Task<Void, Never>?
    private var recoveryState = PlaybackRecoveryState()
    private var suppressConfigurationRecoveryUntil: TimeInterval = 0
    private var activeTrackNodeStartSampleTime: AVAudioFramePosition = 0
    private var prerolledTrack: PrerolledTrack?
    private var silenceAnalyses: [URL: AudioSilenceAnalysis] = [:]
    private var silenceAnalysisTasks: [URL: Task<Void, Never>] = [:]
    private var audioFeatures: [Track.ID: AudioFeatureAnalysis] = [:] {
        didSet {
            audioFeatureRevision &+= 1
            albumMeasurementTasks.values.forEach { $0.cancel() }
            albumMeasurementTasks.removeAll()
            albumMeasurements.removeAll()
            unavailableAlbumMeasurements.removeAll()
        }
    }
    private struct AlbumMeasurementKey: Hashable, Sendable {
        let trackIDs: [Track.ID]
        let revision: UInt64
    }
    private var audioFeatureRevision: UInt64 = 0
    private var albumMeasurements: [AlbumMeasurementKey: AlbumLoudnessMeasurement] = [:]
    private var unavailableAlbumMeasurements: Set<AlbumMeasurementKey> = []
    private var albumMeasurementTasks: [AlbumMeasurementKey: Task<Void, Never>] = [:]
    private var usesOngakuMixTransitions = false
    private var externalPlaybackStopHandler: (() -> Void)?

    private struct PrerolledTrack {
        let track: Track
        let file: AVAudioFile
        let generation: UUID
        let scheduleID: UUID
        var hasReachedEnd = false
        let nodeStartSampleTime: AVAudioFramePosition
        let playbackNode: AVAudioPlayerNode
        let crossfadeDuration: TimeInterval
        let crossfadeStartHostTime: UInt64?
        let scheduledStartFrame: AVAudioFramePosition
        let outgoingTransitionPosition: TimeInterval
        var normalizationReference: NormalizationReference
    }

    init(
        audioFileOpener: @escaping (URL) throws -> AVAudioFile = {
            try AVAudioFile(forReading: $0)
        },
        playerNodeStopExecutor: PlayerNodeStopCoordinator.Execute? = nil
    ) {
        self.audioFileOpener = audioFileOpener
        self.playerNodeStopExecutor = playerNodeStopExecutor
        let defaultSettings = AudioEffectModuleRegistry.makeDefaultSettings()
        effectPipeline = AudioEffectModuleRegistry.makePipeline()
        effectSettings = Self.loadEffectSettings(defaults: defaultSettings)
        effectsBypassed = UserDefaults.standard.bool(forKey: Self.effectsBypassedKey)
        playbackMode = UserDefaults.standard.string(forKey: Self.playbackModeKey)
            .flatMap(PlaybackMode.init(rawValue:)) ?? .sequential
        automaticUpsampling = UserDefaults.standard.object(forKey: Self.automaticUpsamplingKey) as? Bool ?? true
        crossfadeDuration = min(
            max(UserDefaults.standard.double(forKey: Self.crossfadeDurationKey), 0),
            CrossfadePolicy.maximumDuration
        )
        disableCrossfadeWithinAlbum = UserDefaults.standard.object(
            forKey: Self.disableCrossfadeWithinAlbumKey
        ) as? Bool ?? true
        loudnessNormalizationMode = UserDefaults.standard.string(
            forKey: Self.loudnessNormalizationModeKey
        ).flatMap(LoudnessNormalizationMode.init(rawValue:)) ?? .off
        let storedTarget = UserDefaults.standard.object(forKey: Self.loudnessTargetKey) as? Double
            ?? LoudnessNormalizationPolicy.defaultTargetLUFS
        loudnessTargetLUFS = min(
            max(storedTarget, LoudnessNormalizationPolicy.targetRange.lowerBound),
            LoudnessNormalizationPolicy.targetRange.upperBound
        )
        preventsClipping = UserDefaults.standard.object(
            forKey: Self.preventsClippingKey
        ) as? Bool ?? true
        AudioMixerCapacity.reserve(engine.mainMixerNode)
        engine.attach(primaryPlayerNode)
        engine.attach(secondaryPlayerNode)
        engine.attach(sourceMixerNode)
        effectPipeline.forEach { $0.attach(to: engine) }
        effectOutputProtection.attach(to: engine)
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        engine.attach(effectAudioGain.node)
        engine.attach(transportAudioGain.node)
#endif
        finalOutputProtection.attach(to: engine)
        AudioMixerCapacity.reserveAvailableMixers(in: engine)
        // Apply once after the first graph has its negotiated processing format.
        primaryPlayerNode.volume = 1
        secondaryPlayerNode.volume = 1
        sourceMixerNode.outputVolume = 1
        // configureEngine applies the current user volume before any render starts.
        observeSystemAudioEvents()
    }

    var duration: TimeInterval {
        guard let audioFile else { return currentTrack?.duration ?? 0 }
        return Double(audioFile.length) / audioFile.processingFormat.sampleRate
    }

    var isUpsampling: Bool { outputSampleRate > sourceSampleRate + 1 }

    var enabledEffectCount: Int {
        effectsBypassed ? 0 : effectSettings.count(where: \.isEnabled)
    }

    func effectCountSummary(for pageTab: AudioEffectPageTab) -> AudioEffectCountSummary {
        AudioEffectModuleRegistry.countSummary(
            for: pageTab,
            settings: effectSettings,
            effectsBypassed: effectsBypassed
        )
    }

    var signalPathSnapshot: AudioSignalPathSnapshot? {
        guard sourceSampleRate > 0, sourceChannelCount > 0,
              outputSampleRate > 0, outputChannelCount > 0 else { return nil }
        let normalization = currentTrack.map { normalizationResult(for: $0) } ?? .unity
        return AudioSignalPathSnapshot(
            sourceSampleRate: sourceSampleRate,
            sourceChannelCount: sourceChannelCount,
            processingSampleRate: AudioProcessingPolicy.processingSampleRate(for: sourceSampleRate),
            processingChannelCount: max(2, sourceChannelCount),
            outputSampleRate: outputSampleRate,
            outputChannelCount: outputChannelCount,
            enabledEffects: effectsBypassed
                ? [] : effectSettings.filter(\.isEnabled).map(\.kind),
            effectsBypassed: effectsBypassed,
            normalizationMode: loudnessNormalizationMode,
            normalizationGainDB: normalization.gainDB,
            normalizationLimitedByPeak: normalization.isLimitedByPeak,
            finalTruePeakEnabled: finalOutputProtection.isEnabled,
            finalProtectionLatency: finalOutputProtection.latency
        )
    }

    var loudnessAdjustmentDescription: String? {
        guard loudnessNormalizationMode != .off, let currentTrack else { return nil }
        guard audioFeatures[currentTrack.id] != nil else {
            return L10n.text("settings.playback.normalization.pending")
        }
        let result = normalizationResult(for: currentTrack)
        return result.isLimitedByPeak
            ? L10n.format("settings.playback.normalization.currentLimited", result.gainDB)
            : L10n.format("settings.playback.normalization.current", result.gainDB)
    }

    func setExternalPlaybackStopHandler(_ handler: @escaping () -> Void) {
        externalPlaybackStopHandler = handler
    }

    func pauseForExternalPlayback() {
        guard isPlaying else { return }
        pauseTransport()
    }

    private func pauseTransport() {
        if let pendingLoad {
            load(pendingLoad.track, position: pendingLoad.position, autoplay: false)
            return
        }
        elapsed = transportEnvelope.isStopping ? elapsed : currentElapsed()
        let position = elapsed
        isPlaying = false
        performTransportChange { [weak self] in
            guard let self, let file = self.audioFile else { return }
            self.schedule(fromFrame: min(AVAudioFramePosition(position * file.processingFormat.sampleRate), file.length),
                          reportsEmptyEnd: false)
            self.engine.pause()
            self.clearAudioVisualization()
            self.publishQueueState(force: true)
        }
        publishQueueState(force: true)
    }

    var queuedTracks: [Track] { playbackQueue }
    var canUndoQueueEdit: Bool { !queueUndoStack.isEmpty }

    func setEffectsBypassed(_ bypassed: Bool) {
        guard effectsBypassed != bypassed else { return }
        effectsBypassed = bypassed
        UserDefaults.standard.set(bypassed, forKey: Self.effectsBypassedKey)
        applyEffectSettings()
        logSignalPath(reason: "dsp-bypass-changed")
    }

    func effectSetting(for kind: RealtimeAudioEffectKind) -> RealtimeAudioEffectSetting {
        effectSettings.first(where: { $0.kind == kind }) ?? RealtimeAudioEffectSetting(kind: kind)
    }

    func setEffectEnabled(_ isEnabled: Bool, for kind: RealtimeAudioEffectKind) {
        updateEffect(kind) { $0.isEnabled = isEnabled }
    }

    func setEffectParameter(_ value: Double, key: String, for kind: RealtimeAudioEffectKind) {
        updateEffect(kind) { setting in
            guard let definition = kind.parameterDefinitions.first(where: { $0.key == key }) else { return }
            setting.parameters[key] = min(max(value, definition.range.lowerBound), definition.range.upperBound)
        }
    }

    func resetEffect(_ kind: RealtimeAudioEffectKind) {
        guard let index = effectSettings.firstIndex(where: { $0.kind == kind }) else { return }
        let wasEnabled = effectSettings[index].isEnabled
        effectSettings[index] = RealtimeAudioEffectSetting(kind: kind, isEnabled: wasEnabled)
        applyEffectSettings()
        persistEffectSettings()
    }

    var signalPathDescription: String? {
        guard sourceSampleRate > 0, outputSampleRate > 0 else { return nil }
        if isUpsampling {
            return L10n.format(
                "player.upsamplingFormat",
                Self.sampleRateString(sourceSampleRate),
                Self.sampleRateString(outputSampleRate)
            )
        }
        return L10n.format("player.outputFormat", Self.sampleRateString(outputSampleRate))
    }

    func play(_ track: Track) {
        usesOngakuMixTransitions = false
        guard reportPlaybackReadiness(for: track) else { return }
        playQueuedTrack(track)
    }

    func play(_ track: Track, queue: [Track]) {
        var seen = Set<Track.ID>()
        playbackQueue = queue.filter { seen.insert($0.id).inserted }
        if !playbackQueue.contains(where: { $0.id == track.id }) {
            playbackQueue.insert(track, at: 0)
        }
        usesOngakuMixTransitions = false
        queueUndoStack.removeAll()
        guard reportPlaybackReadiness(for: track) else { return }
        playQueuedTrack(track)
    }

    func playOngakuMix(
        _ track: Track,
        queue: [Track],
        audioFeatures: [Track.ID: AudioFeatureAnalysis]
    ) {
        var seen = Set<Track.ID>()
        playbackQueue = queue.filter { seen.insert($0.id).inserted }
        if !playbackQueue.contains(where: { $0.id == track.id }) {
            playbackQueue.insert(track, at: 0)
        }
        self.audioFeatures = audioFeatures
        usesOngakuMixTransitions = true
        queueUndoStack.removeAll()
        guard reportPlaybackReadiness(for: track) else { return }
        playQueuedTrack(track)
    }

    func updateAudioFeatures(_ audioFeatures: [Track.ID: AudioFeatureAnalysis]) {
        self.audioFeatures = audioFeatures
        if loudnessNormalizationMode == .album {
            if let currentTrack { _ = albumMeasurement(for: currentTrack) }
            if let prepared = prerolledTrack { _ = albumMeasurement(for: prepared.track) }
        }
        applyPlaybackGains()
    }

    private func playQueuedTrack(_ track: Track) {
        guard reportPlaybackReadiness(for: track) else { return }
        externalPlaybackStopHandler?()
        finishPlaybackSession(kind: .skipped)
        if !playbackQueue.contains(where: { $0.id == track.id }) {
            playbackQueue.append(track)
        }
        load(track, position: 0, autoplay: true)
    }

    private func reportPlaybackReadiness(for track: Track) -> Bool {
        if let issue = playbackReadinessMessage(for: track) {
            if currentTrack?.id != track.id {
                stopCurrentPlayback()
            }
            errorMessage = issue
            publishQueueState(force: true)
            return false
        }
        return true
    }

    private func playbackReadinessMessage(for track: Track) -> String? {
        if track.isExcludedFromPlayback {
            return L10n.format(
                "player.playbackUnavailable",
                track.title,
                L10n.text("player.playback.reason.excluded")
            )
        }

        let fileURL = track.fileURL.standardizedFileURL
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            missingTrackPublisher.send(track.id)
            return L10n.format(
                "player.playbackUnavailable",
                track.title,
                L10n.text("player.playback.reason.missing")
            )
        }

        if track.health == .missing {
            return L10n.format(
                "player.playbackUnavailable",
                track.title,
                L10n.text("player.playback.reason.missing")
            )
        }

        if track.health == .unreadable {
            return L10n.format(
                "player.playbackUnavailable",
                track.title,
                L10n.text("player.playback.reason.unreadable")
            )
        }

        return nil
    }

    func restorePlaybackQueue(_ savedState: PlaybackQueueState?, tracks: [Track]) {
        usesOngakuMixTransitions = false
        finishPlaybackSession(kind: .skipped)
        let tracksByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let requestedIDs = savedState?.trackIDs ?? tracks.map(\.id)
        var seen = Set<Track.ID>()
        playbackQueue = requestedIDs.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return tracksByID[id]
        }
        queueUndoStack.removeAll()

        guard let currentID = savedState?.currentTrackID,
              let current = tracksByID[currentID] else {
            clearCurrentTrack()
            publishQueueState(force: true)
            return
        }
        if !playbackQueue.contains(where: { $0.id == currentID }) {
            playbackQueue.append(current)
        }
        load(current, position: savedState?.position ?? 0, autoplay: false)
    }

    func reconcilePlaybackQueue(with tracks: [Track]) {
        let tracksByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        playbackQueue = playbackQueue.compactMap { tracksByID[$0.id] }
        if !queueState.trackIDs.isEmpty || currentTrack != nil {
            let queuedIDs = Set(playbackQueue.map(\.id))
            playbackQueue.append(contentsOf: tracks.filter { !queuedIDs.contains($0.id) })
        }
        if let currentID = currentTrack?.id {
            if let updated = tracksByID[currentID] {
                currentTrack = updated
            } else {
                finishPlaybackSession(kind: .skipped)
                stopCurrentPlayback()
                currentTrack = nil
            }
        }
        publishQueueState(force: true)
    }

    func enqueueNext(_ tracks: [Track]) {
        editQueue { queue in
            let incomingIDs = Set(tracks.map(\.id))
            queue.removeAll { incomingIDs.contains($0.id) && $0.id != currentTrack?.id }
            let insertionIndex = currentTrack.flatMap { current in
                queue.firstIndex(where: { $0.id == current.id }).map { $0 + 1 }
            } ?? 0
            queue.insert(contentsOf: tracks.filter { $0.id != currentTrack?.id }, at: insertionIndex)
        }
    }

    func appendToQueue(_ tracks: [Track]) {
        editQueue { queue in
            let incomingIDs = Set(tracks.map(\.id))
            queue.removeAll { incomingIDs.contains($0.id) && $0.id != currentTrack?.id }
            queue.append(contentsOf: tracks.filter { $0.id != currentTrack?.id })
        }
    }

    func removeFromQueue(_ track: Track) {
        guard track.id != currentTrack?.id else { return }
        editQueue { $0.removeAll { $0.id == track.id } }
    }

    func moveInQueue(_ track: Track, offset: Int) {
        editQueue { queue in
            guard let source = queue.firstIndex(where: { $0.id == track.id }) else { return }
            let destination = min(max(source + offset, 0), queue.count - 1)
            guard source != destination else { return }
            let moved = queue.remove(at: source)
            queue.insert(moved, at: destination)
        }
    }

    func moveInQueue(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        guard !offsets.isEmpty else { return }
        editQueue { queue in
            let validOffsets = offsets.filter { queue.indices.contains($0) }
            guard !validOffsets.isEmpty else { return }
            let moving = validOffsets.map { queue[$0] }
            for index in validOffsets.sorted(by: >) {
                queue.remove(at: index)
            }
            let removedBeforeDestination = validOffsets.count(where: { $0 < destination })
            let insertionIndex = min(
                max(destination - removedBeforeDestination, 0),
                queue.count
            )
            queue.insert(contentsOf: moving, at: insertionIndex)
        }
    }

    func clearUpcomingQueue() {
        editQueue { queue in
            if let currentTrack {
                queue = [currentTrack]
            } else {
                queue.removeAll()
            }
        }
    }

    func undoLastQueueEdit() {
        guard let previous = queueUndoStack.popLast() else { return }
        playbackQueue = previous
        publishQueueState(force: true)
    }

    private func load(_ track: Track, position: TimeInterval, autoplay: Bool) {
        pendingLoad = (track, position)
        isPlaying = autoplay
        elapsed = position
        performTransportChange { [weak self] in
            guard let self else { return }
            self.pendingLoad = nil
            self.loadAfterDrain(track, position: position, autoplay: autoplay)
        }
    }

    private func loadAfterDrain(_ track: Track, position: TimeInterval, autoplay: Bool) {
        do {
            if let readinessError = playbackReadinessMessage(for: track) {
                throw NSError(
                    domain: "Ongaku.Desktop.Playback",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: readinessError]
                )
            }

            clearStoppedPlayback(preservingGraph: true)
            let fileURL = track.fileURL.standardizedFileURL
            let file = try audioFileOpener(fileURL)
            suppressConfigurationRecovery()
            let sourceRate = file.processingFormat.sampleRate
            let configuration = automaticUpsampling
                ? outputManager.configureDefaultOutput(sourceRate: sourceRate)
                : nil

            audioFile = file
            sourceSampleRate = sourceRate
            sourceChannelCount = file.processingFormat.channelCount
            outputSampleRate = configuration?.actualRate ?? sourceRate
            currentTrack = track
            primeTransitionAnalyses(startingWith: track)
            let fileDuration = Double(file.length) / file.processingFormat.sampleRate
            elapsed = min(max(position, 0), max(fileDuration - 0.01, 0))

            try configureEngine(for: file)
            let frame = AVAudioFramePosition(elapsed * file.processingFormat.sampleRate)
            schedule(fromFrame: min(frame, file.length))
            if autoplay {

#if ONGAKU_STARTUP_AUDIT
                try StartupCostAudit.measure("engine.start") { try engine.start() }
#else
                try engine.start()
#endif
                playerNode.play()
                startTransportOutput()
                isPlaying = true
                startTimer()
                beginPlaybackSessionIfNeeded()
                prepareNextTrackIfNeeded()
            }
            errorMessage = nil
            publishQueueState(force: true)
        } catch {
            isPlaying = false
            let finishFailure = { [weak self] in
                guard let self else { return }
                self.clearStoppedPlayback()
                self.currentTrack = track
                // Keep the persisted position even when a removable drive or network
                // library is temporarily unavailable during process restoration.
                self.elapsed = min(max(position, 0), max(track.duration, 0))
                self.isPlaying = false
                if let readinessError = self.playbackReadinessMessage(for: track) {
                    self.errorMessage = readinessError
                } else {
                    self.errorMessage = L10n.format(
                        "player.playbackUnavailable",
                        track.title,
                        L10n.format("player.playback.reason.openFailed", error.localizedDescription)
                    )
                }
                self.publishQueueState(force: true)
            }
            if playerNodeStops.areStopped([primaryPlayerNode, secondaryPlayerNode]) { finishFailure() }
            else { performTransportChange(finishFailure) }
        }
    }

    func updatePlaybackQueue(_ tracks: [Track]) {
        var seen = Set<Track.ID>()
        playbackQueue = tracks.filter { seen.insert($0.id).inserted }
        if let currentID = currentTrack?.id,
           let updatedCurrent = playbackQueue.first(where: { $0.id == currentID }) {
            currentTrack = updatedCurrent
            primeTransitionAnalyses(startingWith: updatedCurrent)
        }
        publishQueueState(force: true)
    }

    func togglePlayback() {
        if let pendingLoad {
            load(pendingLoad.track, position: pendingLoad.position, autoplay: !isPlaying)
            return
        }
        guard let currentTrack, reportPlaybackReadiness(for: currentTrack) else { return }
        if audioFile == nil { load(currentTrack, position: elapsed, autoplay: true); return }
        if isPlaying { pauseTransport(); return }
        externalPlaybackStopHandler?()
        let position = elapsed >= duration - 0.01 ? 0 : elapsed
        isPlaying = true
        performTransportChange { [weak self] in
            guard let self else { return }
            self.seekAfterDrain(to: position, shouldResume: true)
            self.beginPlaybackSessionIfNeeded()
        }
    }

    func playPrevious() {
        guard let currentTrack else { return }
        if elapsed > 3 {
            seek(to: 0)
            return
        }
        guard let previous = PlaybackQueueNavigator.previousTrack(
            before: currentTrack,
            in: playbackQueue,
            mode: playbackMode
        ) else {
            seek(to: 0)
            return
        }
        playQueuedTrack(previous)
    }

    func playNext() {
        guard let currentTrack else { return }
        let navigationMode: PlaybackMode = playbackMode == .repeatOne ? .sequential : playbackMode
        guard let next = PlaybackQueueNavigator.nextTrack(
            after: currentTrack,
            in: playbackQueue,
            mode: navigationMode
        ) else { return }
        playQueuedTrack(next)
    }

    func clearCurrentTrack() {
        usesOngakuMixTransitions = false
        finishPlaybackSession(kind: .skipped)
        stopCurrentPlayback()
        currentTrack = nil
        errorMessage = nil
        publishQueueState(force: true)
    }

    func seek(to value: TimeInterval) {
        if let pendingLoad {
            load(pendingLoad.track, position: value, autoplay: isPlaying)
            return
        }
        guard audioFile != nil else { return }
        let shouldResume = isPlaying
        elapsed = min(max(0, value), duration)
        performTransportChange { [weak self] in
            self?.seekAfterDrain(to: value, shouldResume: shouldResume)
        }
    }

    private func seekAfterDrain(to value: TimeInterval, shouldResume: Bool) {
        guard let audioFile else { return }
        let clamped = min(max(0, value), duration)
        let frame = min(
            AVAudioFramePosition(clamped * audioFile.processingFormat.sampleRate),
            audioFile.length
        )

        stopPlayerNodes()
        clearAudioVisualization()
        if frame >= audioFile.length {
            playbackGeneration = UUID()
            elapsed = duration
            isPlaying = false
            stopTimer()
            publishQueueState(force: true)
            return
        }
        schedule(fromFrame: frame)
        elapsed = clamped
        if shouldResume {
            do {
                if !engine.isRunning {
#if ONGAKU_STARTUP_AUDIT
                try StartupCostAudit.measure("engine.start") { try engine.start() }
#else
                try engine.start()
#endif
                }
                playerNode.play()
                isPlaying = true
                startTransportOutput()
                startTimer()
                prepareNextTrackIfNeeded()
            } catch {
                isPlaying = false
                errorMessage = error.localizedDescription
            }
        }
        publishQueueState(force: true)
    }

#if DEBUG
    private var frameAuditOutput: AVAudioFormat?

    /// Drives the shipping graph builder without a physical output device.
    /// Consecutive calls retain this controller to exercise reconnect/reuse.
    func auditProductFrames(url: URL, outputRate: Double, overlap: Bool, maximumFrames: AVAudioFrameCount = 2048, reuseGraph: Bool = false, incomingURL: URL? = nil, renderSeconds: Double? = nil, spaceSize: Double? = nil, capturePCM: ((AVAudioPCMBuffer) -> Void)? = nil) throws -> (peak: Float, mixers: [String], generation: UInt64) {
        if let renderSeconds, !renderSeconds.isFinite || renderSeconds <= 0 || renderSeconds > 20 {
            throw NSError(domain: "Ongaku.FrameAudit", code: -3)
        }
        engine.stop()
        primaryPlayerNode.stop(); secondaryPlayerNode.stop()
        removeMeterTapIfNeeded()
        let output = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 2)!
        let canRetainManualGraph = reuseGraph && engine.isInManualRenderingMode
            && engine.manualRenderingFormat.isEqual(output)
            && engine.manualRenderingMaximumFrameCount == maximumFrames
        if !canRetainManualGraph { engine.disableManualRenderingMode() }
        frameAuditOutput = output
        effectsBypassed = false
        effectSettings = AudioEffectModuleRegistry.makeDefaultSettings().map { setting in
            var enabled = setting
            enabled.isEnabled = true
            for key in enabled.parameters.keys { enabled.parameters[key] = 0.5 }
            if enabled.kind == .space, let spaceSize { enabled.parameters["size"] = spaceSize }
            return enabled
        }
        finalOutputProtection.setTransitionGain(1, engine: engine)
        finalOutputProtection.setTransportGain(1, engine: engine)
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        effectAudioGain.setImmediate(1); transportAudioGain.setImmediate(1)
#endif
        defer { engine.stop(); primaryPlayerNode.stop(); secondaryPlayerNode.stop(); frameAuditOutput = nil }
        if !canRetainManualGraph {
            try engine.enableManualRenderingMode(.offline, format: output, maximumFrameCount: maximumFrames)
        }
        let reusableState = canRetainManualGraph && AudioGraphLifecycle.resetWhilePaused(engine)
        let file = try AVAudioFile(forReading: url)
        try configureEngine(for: file, forceRebuild: !reusableState)
        primaryPlayerNode.scheduleFile(file, at: nil, completionHandler: nil)
        if overlap {
            let next = try AVAudioFile(forReading: incomingURL ?? url)
            guard next.processingFormat.isEqual(file.processingFormat) else { throw NSError(domain: "Ongaku.FrameAudit", code: -4) }
            secondaryPlayerNode.scheduleFile(next, at: nil, completionHandler: nil)
        }
        primaryPlayerNode.volume = overlap ? 0.5 : 1
        secondaryPlayerNode.volume = overlap ? 0.5 : 0
        try engine.start()
#if ONGAKU_ENABLE_TRUE_PEAK
        guard finalOutputProtection.isEnabled else { throw NSError(domain: "Ongaku.FrameAudit", code: -2) }
#endif
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        // Match production start: allocation initializes native gain AUs muted.
        effectAudioGain.synchronizeAfterStart()
        transportAudioGain.synchronizeAfterStart()
#endif
        primaryPlayerNode.play()
        if overlap { secondaryPlayerNode.play() }
        let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 2048)!
        var peak: Float = 0
        let requests: [AVAudioFrameCount] = maximumFrames == 512 ? [128, 256, 512, 512] : [512, 558, 1024, 2048]
        let rounds = renderSeconds.map { Int(ceil($0 * outputRate / Double(requests.reduce(0, +)))) } ?? 4
        var renderedFrames = 0
        for step in 0..<rounds {
            if overlap {
                let gains = CrossfadePolicy.clippingProtectedGains(progress: renderSeconds == nil ? Double(step) / 3 : min(1, Double(renderedFrames) / outputRate / 0.25),
                    outgoingNormalization: 1, incomingNormalization: 1, preventsClipping: preventsClipping)
                primaryPlayerNode.volume = gains.outgoing
                secondaryPlayerNode.volume = gains.incoming
            }
            for frames in requests {
                let status = try engine.renderOffline(frames, to: buffer)
                guard status == .success, buffer.frameLength == frames else {
                    throw NSError(domain: "Ongaku.FrameAudit", code: Int(status.rawValue))
                }
                for c in 0..<2 { for i in 0..<Int(frames) {
                    let sample = buffer.floatChannelData![c][i]
                    guard sample.isFinite else { throw NSError(domain: "Ongaku.FrameAudit", code: -1) }
                    peak = max(peak, abs(sample))
                } }
                capturePCM?(buffer) // Manual-render audit thread, never the render callback.
                renderedFrames += Int(frames)
            }
        }
        let capacities = engine.attachedNodes.compactMap { node -> String? in
            guard let mixer = node as? AVAudioMixerNode else { return nil }
            return "\(mixer.auAudioUnit.componentName ?? "mixer"):\(mixer.auAudioUnit.maximumFramesToRender)"
        }.sorted()
        return (peak, capacities, graphConfigurationGeneration)
    }
#endif

    private func configureEngine(for file: AVAudioFile, forceRebuild: Bool = false) throws {
#if ONGAKU_STARTUP_AUDIT
        let audit = StartupCostAudit.begin(); defer { StartupCostAudit.end("graph.configure", audit) }
#endif
        let processingFormat = AVAudioFormat(standardFormatWithSampleRate:
            AudioProcessingPolicy.processingSampleRate(for: file.processingFormat.sampleRate),
            channels: max(2, file.processingFormat.channelCount))!
#if DEBUG
        let hardwareFormat = frameAuditOutput ?? engine.outputNode.outputFormat(forBus: 0)
#else
        let hardwareFormat = engine.outputNode.outputFormat(forBus: 0)
#endif
        let configuration = AudioGraphConfiguration(source: file.processingFormat,
            processing: processingFormat, output: hardwareFormat,
            routeIdentifier: {
#if DEBUG
                if frameAuditOutput != nil { return "offline-frame-audit" }
#endif
                return outputManager.defaultOutputIdentity
            }())
        if !forceRebuild, !engine.isRunning, let configuration, configuredGraph == configuration {
            // loadAfterDrain has already muted and retired the previous source.
            // Reuse only the graph; new file/schedule/gain references still apply.
            applyEffectSettings(immediately: true, force: true)
            finalOutputProtection.setVolume(volume, engine: engine)
            finalOutputProtection.resetWhileStopped(engine: engine)
            outputSampleRate = hardwareFormat.sampleRate
            outputChannelCount = hardwareFormat.channelCount
            if !isMeterTapInstalled { installMeterTap() }
#if ONGAKU_STARTUP_AUDIT
            StartupCostAudit.end("graph.reuse", audit)
#endif
            logSignalPath(reason: "engine-reused")
            return
        }
        configuredGraph = nil
        engine.stop()
        removeMeterTapIfNeeded()
        engine.disconnectNodeOutput(primaryPlayerNode)
        engine.disconnectNodeOutput(secondaryPlayerNode)
        engine.disconnectNodeOutput(sourceMixerNode)
        for effect in effectPipeline {
            effect.nodes.forEach { engine.disconnectNodeOutput($0) }
        }
        effectOutputProtection.nodes.forEach { engine.disconnectNodeOutput($0) }
        finalOutputProtection.nodes.forEach { engine.disconnectNodeOutput($0) }
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        engine.disconnectNodeOutput(effectAudioGain.node)
        engine.disconnectNodeOutput(transportAudioGain.node)
#endif
        engine.disconnectNodeOutput(engine.mainMixerNode)
        AudioMixerCapacity.reserveAvailableMixers(in: engine)

        // Both player nodes share a source mixer so compatible tracks can overlap
        // without rebuilding the DSP graph at the song boundary.
        engine.connect(
            primaryPlayerNode,
            to: sourceMixerNode,
            fromBus: 0,
            toBus: 0,
            format: file.processingFormat
        )
        engine.connect(
            secondaryPlayerNode,
            to: sourceMixerNode,
            fromBus: 0,
            toBus: 1,
            format: file.processingFormat
        )
        // Source mixer performs the file -> common DSP-rate conversion.
        // Transport clocks and seeks continue to use file.processingFormat.
        // Like iPhone, expand mono before the rack: stereo-only Audio Units
        // reject a one-channel bus even while their effect is bypassed.
        var upstream: AVAudioNode = sourceMixerNode
        for effect in effectPipeline {
            engine.connect(upstream, to: effect.inputNode, format: processingFormat)
            effect.connectInternalNodes(engine: engine, format: processingFormat)
            upstream = effect.outputNode
        }
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        guard processingFormat.channelCount <= 2 else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        effectOutputProtection.connect(from: upstream, engine: engine, format: processingFormat,
                                       destination: effectAudioGain.node)
        engine.connect(effectAudioGain.node, to: transportAudioGain.node, format: processingFormat)
        engine.connect(transportAudioGain.node, to: finalOutputProtection.inputNode(in: engine), format: processingFormat)
#else
        effectOutputProtection.connect(from: upstream, engine: engine, format: processingFormat,
                                       destination: finalOutputProtection.inputNode(in: engine))
#endif
        // Reapply sample-rate-dependent settings after the new format is connected.
        applyEffectSettings(immediately: true, force: true)
        try finalOutputProtection.connect(engine: engine, outputFormat: hardwareFormat)
        finalOutputProtection.setVolume(volume, engine: engine)
        finalOutputProtection.resetWhileStopped(engine: engine)
        outputSampleRate = hardwareFormat.sampleRate
        outputChannelCount = hardwareFormat.channelCount
        // Reserve before installing the tap, which can prepare the mixer.
        AudioMixerCapacity.reserveAvailableMixers(in: engine)
        installMeterTap()
#if ONGAKU_STARTUP_AUDIT
        StartupCostAudit.measure("engine.prepare") { engine.prepare() }
#else
        engine.prepare()
#endif
        configuredGraph = configuration
        graphConfigurationGeneration &+= 1
        logSignalPath(reason: "engine-configured")
        let mixerFrames = engine.attachedNodes.compactMap { ($0 as? AVAudioMixerNode)?.auAudioUnit.maximumFramesToRender }
        let sourceFrames = sourceMixerNode.auAudioUnit.maximumFramesToRender
        let mainFrames = engine.mainMixerNode.auAudioUnit.maximumFramesToRender
        let outputFrames = engine.outputNode.auAudioUnit.maximumFramesToRender
        Self.signalPathLogger.info("renderCapacity source=\(sourceFrames) main=\(mainFrames) output=\(outputFrames) mixerMin=\(mixerFrames.min() ?? 0)")
    }

    private func observeSystemAudioEvents() {
        NotificationCenter.default.publisher(
            for: .AVAudioEngineConfigurationChange,
            object: engine
        )
        // AVAudioEngine posts this notification from its private engine queue.
        // Deliver it to the main queue before entering this MainActor-isolated closure.
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.scheduleAudioEngineRecovery()
        }
        .store(in: &recoveryObservations)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.prepareForSystemSleep()
            }
            .store(in: &recoveryObservations)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recoverAfterSystemWake()
            }
            .store(in: &recoveryObservations)
    }

    private func prepareForSystemSleep() {
        configuredGraph = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        let position = isPlaying ? currentElapsed() : elapsed
        recoveryState.prepareForSleep(position: position, isPlaying: isPlaying)
        elapsed = position
        performTransportChange { [weak self] in
            self?.stopPlayerNodes()
            self?.engine.pause()
        }
        isPlaying = false
        clearAudioVisualization()
        stopTimer()
        publishQueueState(force: true)
    }

    private func recoverAfterSystemWake() {
        guard let request = recoveryState.requestAfterWake() else { return }
        if let pendingLoad {
            load(pendingLoad.track, position: pendingLoad.position, autoplay: request.shouldResume)
            return
        }
        recoverAudioEngine(
            position: request.position,
            shouldResume: request.shouldResume
        )
    }

    private func scheduleAudioEngineRecovery() {
        guard !recoveryState.isSleeping, !transportEnvelope.isBusy, !playerNodeStops.isBusy,
              audioFile != nil,
              ProcessInfo.processInfo.systemUptime >= suppressConfigurationRecoveryUntil else {
            return
        }
        let request = PlaybackRecoveryRequest(
            position: isPlaying ? currentElapsed() : elapsed,
            shouldResume: isPlaying
        )
        let generation = playbackGeneration
        let scheduleID = activePlaybackScheduleID
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self,
                  self.playbackGeneration == generation,
                  self.activePlaybackScheduleID == scheduleID,
                  !self.activePlaybackEnded else { return }
            self.recoverAudioEngine(
                position: request.position,
                shouldResume: request.shouldResume
            )
        }
    }

    private func recoverAudioEngine(position: TimeInterval, shouldResume: Bool) {
        performTransportChange { [weak self] in
            self?.recoverAudioEngineAfterDrain(position: position, shouldResume: shouldResume)
        }
    }

    private func recoverAudioEngineAfterDrain(position: TimeInterval, shouldResume: Bool) {
        guard let audioFile else { return }
        do {
            suppressConfigurationRecovery()
            stopPlayerNodes()
            engine.stop()
            stopTimer()
            isPlaying = false
            clearAudioVisualization()

            let sourceRate = audioFile.processingFormat.sampleRate
            let configuration = automaticUpsampling
                ? outputManager.configureDefaultOutput(sourceRate: sourceRate)
                : nil
            sourceSampleRate = sourceRate
            sourceChannelCount = audioFile.processingFormat.channelCount
            outputSampleRate = configuration?.actualRate ?? sourceRate

            try configureEngine(for: audioFile, forceRebuild: true)
            let fileDuration = Double(audioFile.length) / sourceRate
            elapsed = min(max(position, 0), max(fileDuration - 0.01, 0))
            let frame = AVAudioFramePosition(elapsed * sourceRate)
            schedule(fromFrame: min(frame, audioFile.length))

            if shouldResume {

#if ONGAKU_STARTUP_AUDIT
                try StartupCostAudit.measure("engine.start") { try engine.start() }
#else
                try engine.start()
#endif
                playerNode.play()
                startTransportOutput()
                isPlaying = true
                startTimer()
                beginPlaybackSessionIfNeeded()
                prepareNextTrackIfNeeded()
            }
            errorMessage = nil
            publishQueueState(force: true)
        } catch {
            isPlaying = false
            stopTimer()
            errorMessage = error.localizedDescription
            publishQueueState(force: true)
        }
    }

    private func suppressConfigurationRecovery() {
        suppressConfigurationRecoveryUntil = ProcessInfo.processInfo.systemUptime + 1
    }

    private func installMeterTap() {
        let deliver: @Sendable (AudioVisualizationSnapshot) -> Void = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.applyAudioVisualization(snapshot)
            }
        }
        let tapBlock = makeStereoMeterTapBlock(throttle: meterThrottle, deliver: deliver)
        sourceMixerNode.installTap(
            onBus: 0,
            bufferSize: AudioVisualizationConfiguration.tapBufferSize,
            format: nil,
            block: tapBlock
        )
        isMeterTapInstalled = true
    }

    private func removeMeterTapIfNeeded() {
        guard isMeterTapInstalled else { return }
        sourceMixerNode.removeTap(onBus: 0)
        isMeterTapInstalled = false
    }

    private func applyAudioVisualization(_ incoming: AudioVisualizationSnapshot) {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastMeterUpdateTime.map { now - $0 } ?? (1.0 / 48.0)
        lastMeterUpdateTime = now
        stereoLevels = StereoLevels(
            left: VUMeterBallistics.smoothed(
                current: stereoLevels.left,
                target: incoming.levels.left,
                elapsed: elapsed
            ),
            right: VUMeterBallistics.smoothed(
                current: stereoLevels.right,
                target: incoming.levels.right,
                elapsed: elapsed
            )
        )
        stereoSpectrum = StereoSpectrum(
            left: SpectrumMath.smoothed(
                current: stereoSpectrum.left,
                target: incoming.spectrum.left
            ),
            right: SpectrumMath.smoothed(
                current: stereoSpectrum.right,
                target: incoming.spectrum.right
            )
        )
    }

    private func clearAudioVisualization() {
        stereoLevels = .silent
        stereoSpectrum = .silent
        lastMeterUpdateTime = nil
    }

    private func schedule(fromFrame frame: AVAudioFramePosition, reportsEmptyEnd: Bool = true) {
        guard let audioFile, let currentTrack else { return }
        stopPlayerNodes()
        playbackGeneration = UUID()
        let generation = playbackGeneration
        activePlaybackScheduleID = UUID()
        activePlaybackEnded = false
        let scheduleID = activePlaybackScheduleID
        // Capture identity only: AVAudioPlayerNode must stay on MainActor.
        let scheduledNodeID = ObjectIdentifier(playerNode)
        scheduledStartFrame = frame
        activeTrackNodeStartSampleTime = 0
        prerolledTrack = nil
        let remaining = max(0, audioFile.length - frame)
        guard remaining > 0 else {
            // A pause can reach EOF during its silent drain. Preparing that
            // paused position must not turn the user's pause into autoplay.
            if reportsEmptyEnd {
                didFinishPlaying(generation: generation, scheduleID: scheduleID,
                                 finishedTrackID: currentTrack.id, finishedNodeID: scheduledNodeID)
            }
            return
        }
        let frameCount = AVAudioFrameCount(min(remaining, AVAudioFramePosition(UInt32.max)))
        playerNode.volume = normalizationResult(for: currentTrack).linearGain
        playerNodeStops.willSchedule(playerNode)
        playerNode.scheduleSegment(
            audioFile,
            startingFrame: frame,
            frameCount: frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                self?.didFinishPlaying(
                    generation: generation,
                    scheduleID: scheduleID,
                    finishedTrackID: currentTrack.id,
                    finishedNodeID: scheduledNodeID
                )
            }
        }
    }

    private func currentElapsed() -> TimeInterval {
        // The engine can stop or replace its render clock before the
        // configuration notification reaches MainActor. Prefer the last
        // published position whenever the current clock is unavailable.
        guard !playerNodeStops.isStopping(playerNode), let audioFile, engine.isRunning, playerNode.isPlaying,
              let renderTime = playerNode.lastRenderTime,
              let playerTime = OngakuSafePlayerTime(playerNode, renderTime),
              playerTime.isSampleTimeValid,
              audioFile.processingFormat.sampleRate.isFinite,
              audioFile.processingFormat.sampleRate > 0 else {
            return elapsed
        }
        let renderedFrames = max(0, playerTime.sampleTime)
        let framesInCurrentTrack = max(0, renderedFrames - activeTrackNodeStartSampleTime)
        let totalFrames = scheduledStartFrame + framesInCurrentTrack
        return min(Double(totalFrames) / audioFile.processingFormat.sampleRate, duration)
    }

    // Internal callback boundary also permits deterministic delivery-order tests.
    func didFinishPlaying(generation: UUID, scheduleID: UUID,
                          finishedTrackID: Track.ID, finishedNodeID: ObjectIdentifier) {
        guard !transportEnvelope.isStopping, generation == playbackGeneration else { return }
        if let prepared = prerolledTrack,
           prepared.scheduleID == scheduleID, prepared.track.id == finishedTrackID,
           ObjectIdentifier(prepared.playbackNode) == finishedNodeID {
            // MainActor delivery can lag behind rendering. Keep a short
            // incoming segment's EOF until it becomes the current segment.
            prerolledTrack?.hasReachedEnd = true
            return
        }
        guard scheduleID == activePlaybackScheduleID, !activePlaybackEnded,
              finishedNodeID == ObjectIdentifier(playerNode),
              currentTrack?.id == finishedTrackID else { return }
        activePlaybackEnded = true
        recoveryTask?.cancel(); recoveryTask = nil
        finishPlaybackSession(kind: .completed, position: duration)

        if let prepared = prerolledTrack,
           prepared.generation == generation {
            advanceToPrerolledTrack(prepared)
            return
        }

        if let currentTrack,
           let nextTrack = PlaybackQueueNavigator.nextTrack(
               after: currentTrack,
               in: playbackQueue,
               mode: playbackMode
           ) {
            load(nextTrack, position: 0, autoplay: true)
            return
        }
        isPlaying = false
        elapsed = duration
        clearAudioVisualization()
        stopTimer()
        publishQueueState(force: true)
    }

    private func analysisKey(for url: URL) -> URL {
        url.standardizedFileURL
    }

    private func primeTransitionAnalyses(startingWith track: Track) {
        primeSilenceAnalysis(for: track)
        if let nextTrack = PlaybackQueueNavigator.nextTrack(
            after: track,
            in: playbackQueue,
            mode: playbackMode
        ) {
            primeSilenceAnalysis(for: nextTrack)
        }
    }

    private func primeSilenceAnalysis(for track: Track) {
        let key = analysisKey(for: track.fileURL)
        guard silenceAnalyses[key] == nil, silenceAnalysisTasks[key] == nil else { return }
        silenceAnalysisTasks[key] = Task { [weak self] in
            let analysis = await Task.detached(priority: .utility) {
                (try? AudioSilenceAnalyzer.analyze(url: key)) ?? .none
            }.value
            guard !Task.isCancelled, let self else { return }
            silenceAnalyses[key] = analysis
            silenceAnalysisTasks[key] = nil
            prepareNextTrackIfNeeded()
        }
    }

    private func prepareNextTrackIfNeeded() {
        guard isPlaying, !transportEnvelope.isBusy, !playerNodeStops.isBusy,
              let currentTrack, let audioFile else { return }
        let remaining = duration - currentElapsed()
        let preparationLeadTime = max(
            GaplessPrerollPolicy.leadTime,
            min(crossfadeDuration, CrossfadePolicy.maximumDuration)
                + SilenceAnalysisPolicy.maximumScanDuration + 1
        )
        guard GaplessPrerollPolicy.shouldPrepare(
                  remaining: remaining,
                  alreadyPrepared: prerolledTrack != nil,
                  leadTime: preparationLeadTime
              ),
              let nextTrack = PlaybackQueueNavigator.nextTrack(
                  after: currentTrack,
                  in: playbackQueue,
                  mode: playbackMode
              ),
              let nextFile = try? audioFileOpener(nextTrack.fileURL) else {
            return
        }

        let formatsAreCompatible = GaplessAudioFormat(audioFile.processingFormat)
            .canSharePlayerNode(with: GaplessAudioFormat(nextFile.processingFormat))
        guard formatsAreCompatible else { return }
        let usesSilenceAwareCrossfade = crossfadeDuration > 0
            && !(disableCrossfadeWithinAlbum && currentTrack.albumID == nextTrack.albumID)
        let currentAnalysis: AudioSilenceAnalysis
        let nextAnalysis: AudioSilenceAnalysis
        if usesSilenceAwareCrossfade {
            guard let cachedCurrent = silenceAnalyses[analysisKey(for: currentTrack.fileURL)],
                  let cachedNext = silenceAnalyses[analysisKey(for: nextTrack.fileURL)] else {
                primeSilenceAnalysis(for: currentTrack)
                primeSilenceAnalysis(for: nextTrack)
                return
            }
            currentAnalysis = cachedCurrent
            nextAnalysis = cachedNext
        } else {
            currentAnalysis = .none
            nextAnalysis = .none
        }
        let nextDuration = Double(nextFile.length) / nextFile.processingFormat.sampleRate
        let audibleCurrentRemaining = max(remaining - currentAnalysis.trailingSilence, 0)
        let audibleNextDuration = max(
            nextDuration - nextAnalysis.leadingSilence - nextAnalysis.trailingSilence,
            0
        )
        let effectiveCrossfadeDuration = CrossfadePolicy.effectiveDuration(
            requestedDuration: crossfadeDuration,
            currentRemaining: audibleCurrentRemaining,
            nextDuration: audibleNextDuration,
            isSameAlbum: currentTrack.albumID == nextTrack.albumID,
            disablesWithinAlbum: disableCrossfadeWithinAlbum,
            formatsAreCompatible: formatsAreCompatible
        )
        let currentPosition = max(duration - remaining, 0)
        let transitionPlan = OngakuMixTransitionPolicy.plan(
            baseCrossfadeDuration: effectiveCrossfadeDuration,
            currentElapsed: currentPosition,
            currentAudibleEnd: max(duration - currentAnalysis.trailingSilence, 0),
            nextAudibleStart: nextAnalysis.leadingSilence,
            nextAudibleEnd: max(nextDuration - nextAnalysis.trailingSilence, 0),
            currentAnalysis: usesOngakuMixTransitions ? audioFeatures[currentTrack.id] : nil,
            nextAnalysis: usesOngakuMixTransitions ? audioFeatures[nextTrack.id] : nil
        )

        let generation = playbackGeneration
        let nodeStartSampleTime = activeTrackNodeStartSampleTime
            + max(0, audioFile.length - scheduledStartFrame)
        let nextStartFrame = transitionPlan.crossfadeDuration > 0
            ? min(
                AVAudioFramePosition(
                    transitionPlan.incomingStartPosition
                        * nextFile.processingFormat.sampleRate
                ),
                nextFile.length
            )
            : 0
        let frameCount = AVAudioFrameCount(
            min(
                max(nextFile.length - nextStartFrame, 0),
                AVAudioFramePosition(UInt32.max)
            )
        )
        guard frameCount > 0 else { return }

        let targetNode: AVAudioPlayerNode
        let crossfadeStartHostTime: UInt64?
        if transitionPlan.crossfadeDuration > 0 {
            // The regular playback tick retries preparation after the short protection ramp.
            guard !effectParameterTransition.isProtectingOutput else { return }
            targetNode = standbyPlayerNode
            if !playerNodeStops.areStopped([targetNode]) {
                let requestGeneration = playbackGeneration
                let trackID = currentTrack.id
                playerNodeStops.stop([targetNode], engine: engine, retaining: [audioFile, nextFile]) { [weak self] in
                    guard let self, self.playbackGeneration == requestGeneration,
                          self.currentTrack?.id == trackID else { return }
                    self.prepareNextTrackIfNeeded()
                }
                return
            }
            targetNode.volume = 0
            crossfadeStartHostTime = mach_absolute_time()
                + AVAudioTime.hostTime(
                    forSeconds: max(
                        transitionPlan.outgoingEndPosition
                            - currentPosition
                            - transitionPlan.crossfadeDuration,
                        0
                    )
                )
        } else {
            targetNode = playerNode
            crossfadeStartHostTime = nil
        }

        let incomingReference = captureNormalizationReference(for: nextTrack)
        let scheduleID = UUID()
        prerolledTrack = PrerolledTrack(
            track: nextTrack,
            file: nextFile,
            generation: generation,
            scheduleID: scheduleID,
            nodeStartSampleTime: transitionPlan.crossfadeDuration > 0 ? 0 : nodeStartSampleTime,
            playbackNode: targetNode,
            crossfadeDuration: transitionPlan.crossfadeDuration,
            crossfadeStartHostTime: crossfadeStartHostTime,
            scheduledStartFrame: nextStartFrame,
            outgoingTransitionPosition: transitionPlan.outgoingEndPosition,
            normalizationReference: incomingReference
        )
        let targetNodeID = ObjectIdentifier(targetNode)
        playerNodeStops.willSchedule(targetNode)
        targetNode.scheduleSegment(
            nextFile,
            startingFrame: nextStartFrame,
            frameCount: frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                self?.didFinishPlaying(
                    generation: generation,
                    scheduleID: scheduleID,
                    finishedTrackID: nextTrack.id,
                    finishedNodeID: targetNodeID
                )
            }
        }
        if let crossfadeStartHostTime {
            targetNode.play(at: AVAudioTime(hostTime: crossfadeStartHostTime))
            startCrossfadeTimer()
        }
    }

    private func advanceToPrerolledTrack(_ prepared: PrerolledTrack) {
        recoveryTask?.cancel(); recoveryTask = nil
        activePlaybackScheduleID = prepared.scheduleID
        activePlaybackEnded = false
        stopCrossfadeTimer()
        let outgoingNode = playerNode
        let outgoingFile = audioFile
        let changesPlayerNode = prepared.playbackNode !== outgoingNode
        prerolledTrack = nil
        if changesPlayerNode {
            outgoingNode.volume = 0
            activePlayerIndex = activePlayerIndex == 0 ? 1 : 0
        }
        audioFile = prepared.file
        currentTrack = prepared.track
        normalizationReferences = [prepared.track.id: prepared.normalizationReference]
        playerNode.volume = normalizationResult(for: prepared.track).linearGain
        primeTransitionAnalyses(startingWith: prepared.track)
        sourceSampleRate = prepared.file.processingFormat.sampleRate
        sourceChannelCount = prepared.file.processingFormat.channelCount
        scheduledStartFrame = prepared.scheduledStartFrame
        activeTrackNodeStartSampleTime = changesPlayerNode ? 0 : prepared.nodeStartSampleTime
        elapsed = currentElapsed()
        errorMessage = nil
        beginPlaybackSessionIfNeeded()
        publishQueueState(force: true)
        logSignalPath(reason: "track-transition")
        if changesPlayerNode {
            let requestGeneration = playbackGeneration
            playerNodeStops.stop([outgoingNode], engine: engine, retaining: [outgoingFile].compactMap { $0 }) { [weak self] in
                guard let self, self.playbackGeneration == requestGeneration else { return }
                if self.playerNodeStops.areStopped([outgoingNode]) { outgoingNode.volume = 1 }
                self.prepareNextTrackIfNeeded()
            }
        }
        if prepared.hasReachedEnd {
            didFinishPlaying(generation: prepared.generation, scheduleID: prepared.scheduleID,
                             finishedTrackID: prepared.track.id,
                             finishedNodeID: ObjectIdentifier(prepared.playbackNode))
        } else {
            prepareNextTrackIfNeeded()
        }
    }

    private func performTransportChange(_ completion: @escaping () -> Void) {
        transportMutationID = UUID()
        let request = transportMutationID
        recoveryTask?.cancel(); recoveryTask = nil
        playbackGeneration = UUID() // EOF cannot advance the queue during descent.
        stopTimer()
        stopCrossfadeTimer() // Retain both schedules and their last overlap gains.
        effectParameterTransition.freezeForTransport()
        let rate = max(8_000, engine.outputNode.inputFormat(forBus: 0).sampleRate)
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        let mixerDrain = max(0, engine.mainMixerNode.auAudioUnit.latency)
#else
        let mixerDrain: TimeInterval = 0
#endif
        let drain = max(0.012, 2 * Double(engine.outputNode.auAudioUnit.maximumFramesToRender) / rate)
            + finalOutputProtection.latency + mixerDrain
        transportEnvelope.stop(running: engine.isRunning, drain: drain) { [weak self] in
            guard let self, self.transportMutationID == request else { return }
            self.engine.pause()
            self.transportEnvelope.beginResourceRetirement()
            let files = [self.audioFile, self.prerolledTrack?.file].compactMap { $0 }
            self.playerNodeStops.stop([self.primaryPlayerNode, self.secondaryPlayerNode], engine: self.engine,
                                      retaining: files) { [weak self] in
                guard let self, self.transportMutationID == request else { return }
                self.transportEnvelope.endResourceRetirement()
                completion()
            }
        }
    }

    private func startTransportOutput() {
#if ONGAKU_ENABLE_AUDIO_THREAD_GAIN
        effectAudioGain.synchronizeAfterStart()
        transportAudioGain.setImmediate(0)
#endif
        var baseline: AVAudioFramePosition?
        let rate = audioFile?.processingFormat.sampleRate ?? 48_000
        let rackLatency = (effectPipeline.flatMap(\.nodes) + effectOutputProtection.nodes)
            .reduce(0.0) { $0 + $1.auAudioUnit.latency }
        let minimum = max(0.008, rackLatency + finalOutputProtection.latency)
        transportEnvelope.start(ready: { [weak self] in
            guard let self, self.engine.isRunning, self.playerNode.isPlaying,
                  let stamp = self.playerNode.lastRenderTime,
                  let time = OngakuSafePlayerTime(self.playerNode, stamp) else { return false }
            guard time.isSampleTimeValid else { return false }
            if baseline == nil { baseline = time.sampleTime }
            return Double(time.sampleTime - (baseline ?? time.sampleTime)) / rate >= minimum
        }, failed: { [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.stopTimer()
            self.performTransportChange { [weak self] in
                guard let self else { return }
                self.stopPlayerNodes()
                self.engine.pause()
                self.publishQueueState(force: true)
            }
        }, completion: { [weak self] in self?.prepareNextTrackIfNeeded() })
    }

    private func stopCurrentPlayback() {
        pendingLoad = nil
        isPlaying = false
        performTransportChange { [weak self] in self?.clearStoppedPlayback() }
    }

    private func clearStoppedPlayback(preservingGraph: Bool = false) {
        normalizationReferences.removeAll()

        recoveryTask?.cancel()
        recoveryTask = nil
        playbackGeneration = UUID()
        prerolledTrack = nil
        activeTrackNodeStartSampleTime = 0
        if preservingGraph { engine.pause() }
        stopPlayerNodes(resetActivePlayer: true)
        if preservingGraph {
            if audioFile != nil, !AudioGraphLifecycle.resetWhilePaused(engine) { configuredGraph = nil }
        } else {
            engine.stop()
            configuredGraph = nil
        }
        stopTimer()
        audioFile = nil
        isPlaying = false
        elapsed = 0
        sourceSampleRate = 0
        outputSampleRate = 0
        sourceChannelCount = 0
        outputChannelCount = 0
        clearAudioVisualization()
    }

    private func stopPlayerNodes(resetActivePlayer: Bool = false) {
        precondition(playerNodeStops.areStopped([primaryPlayerNode, secondaryPlayerNode]))
        stopCrossfadeTimer()
        // Do not let queued lookahead PCM leak across pause, seek or stop. The
        // compatible gapless/crossfade path deliberately does not call this helper.
        if finalOutputProtection.isEnabled {
            // The transport owner has drained to silence. Pause I/O while
            // resetting lookahead, retaining the prepared rack for rescheduling.
            engine.pause()
            finalOutputProtection.resetWhileStopped(engine: engine)
        }
        effectPipeline.forEach { $0.resetTailState() }
        applyEffectSettings(immediately: true)
        primaryPlayerNode.volume = 1
        secondaryPlayerNode.volume = 1
        if resetActivePlayer { activePlayerIndex = 0 }
        prerolledTrack = nil
        normalizationReferences = normalizationReferences.filter { $0.key == currentTrack?.id }
    }

    private func updateCrossfadeVolumes() {
        guard !transportEnvelope.isStopping, !transportEnvelope.isRetiringResources,
              let prepared = prerolledTrack,
              prepared.crossfadeDuration > 0,
              let startHostTime = prepared.crossfadeStartHostTime else { return }
        let now = mach_absolute_time()
        guard now >= startHostTime else { return }
        let elapsedHostTime = now - startHostTime
        let progress = AVAudioTime.seconds(forHostTime: elapsedHostTime)
            / prepared.crossfadeDuration
        let gains = CrossfadePolicy.clippingProtectedGains(
            progress: progress,
            outgoingNormalization: currentTrack.map {
                normalizationResult(for: $0).linearGain
            } ?? 1,
            incomingNormalization: normalizationResult(reference: prepared.normalizationReference).linearGain,
            preventsClipping: preventsClipping
        )
        playerNode.volume = gains.outgoing
        prepared.playbackNode.volume = gains.incoming
        if progress >= 1 {
            finishPlaybackSession(
                kind: .completed,
                position: prepared.outgoingTransitionPosition
            )
            advanceToPrerolledTrack(prepared)
        }
    }

    private func startCrossfadeTimer() {
        stopCrossfadeTimer()
        crossfadeTimer = Timer.scheduledTimer(
            timeInterval: 1.0 / 60.0,
            target: self,
            selector: #selector(crossfadeTick),
            userInfo: nil,
            repeats: true
        )
        if let crossfadeTimer {
            RunLoop.main.add(crossfadeTimer, forMode: .common)
        }
    }

    private func stopCrossfadeTimer() {
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
    }

    @objc private func crossfadeTick() {
        updateCrossfadeVolumes()
    }

    private func normalizationResult(for track: Track) -> LoudnessNormalizationResult {
        let reference: NormalizationReference
        if let retained = normalizationReferences[track.id] { reference = retained }
        else {
            reference = captureNormalizationReference(for: track)
            normalizationReferences[track.id] = reference // Includes intentionally absent measurements.
        }
        return normalizationResult(reference: reference)
    }

    private func captureNormalizationReference(for track: Track) -> NormalizationReference {
        NormalizationReference(track: audioFeatures[track.id],
            album: loudnessNormalizationMode == .album ? albumMeasurement(for: track) : nil)
    }

    private func normalizationResult(reference: NormalizationReference) -> LoudnessNormalizationResult {
        LoudnessNormalizationPolicy.result(
            mode: loudnessNormalizationMode,
            trackAnalysis: reference.track,
            albumMeasurement: reference.album,
            targetLUFS: loudnessTargetLUFS,
            preventsClipping: preventsClipping
        )
    }

    private func albumMeasurement(for track: Track) -> AlbumLoudnessMeasurement? {
        let ids = Set(playbackQueue.filter { $0.albumID == track.albumID }.map(\.id))
            .sorted { $0.uuidString < $1.uuidString }
        let key = AlbumMeasurementKey(trackIDs: ids, revision: audioFeatureRevision)
        if let cached = albumMeasurements[key] { return cached }
        guard !ids.isEmpty, albumMeasurementTasks[key] == nil,
              !unavailableAlbumMeasurements.contains(key) else { return nil }
        let analyses = ids.compactMap { audioFeatures[$0] }
        guard analyses.count == ids.count else { return nil }
        albumMeasurementTasks[key] = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { AlbumLoudnessMeasurement.measure(analyses) }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.audioFeatureRevision == key.revision else { return }
            self.albumMeasurementTasks[key] = nil
            if let result { self.albumMeasurements[key] = result }
            else { self.unavailableAlbumMeasurements.insert(key) }
            self.applyPlaybackGains()
        }
        return nil
    }

    private func applyPlaybackGains(refreshReferences: Bool = false) {
        if refreshReferences {
            normalizationReferences.removeAll()
            if let prepared = prerolledTrack {
                prerolledTrack?.normalizationReference = captureNormalizationReference(for: prepared.track)
            }
        }
        guard !transportEnvelope.isStopping, !transportEnvelope.isRetiringResources,
              !playerNodeStops.isStopping(playerNode), let currentTrack else { return }
        if prerolledTrack?.crossfadeDuration ?? 0 > 0 {
            updateCrossfadeVolumes()
        } else {
            playerNode.volume = normalizationResult(for: currentTrack).linearGain
        }
    }

    private func beginPlaybackSessionIfNeeded() {
        guard let currentTrack,
              let event = playbackSession.begin(
                  trackID: currentTrack.id,
                  position: elapsed
              ) else { return }
        playbackEventPublisher.send(event)
    }

    private func finishPlaybackSession(
        kind: PlaybackEvent.Kind,
        position explicitPosition: TimeInterval? = nil
    ) {
        guard let currentTrack else { return }
        let position = explicitPosition ?? (isPlaying ? currentElapsed() : elapsed)
        guard let event = playbackSession.finish(
            trackID: currentTrack.id,
            kind: kind,
            position: position
        ) else { return }
        playbackEventPublisher.send(event)
    }

    private func updateEffect(
        _ kind: RealtimeAudioEffectKind,
        mutation: (inout RealtimeAudioEffectSetting) -> Void
    ) {
        guard let index = effectSettings.firstIndex(where: { $0.kind == kind }) else { return }
        mutation(&effectSettings[index])
        applyEffectSettings()
        persistEffectSettings()
        logSignalPath(reason: "dsp-setting-changed")
    }

    private func applyEffectSettings(immediately: Bool = false, force: Bool = false) {
        guard !transportEnvelope.isStopping, !transportEnvelope.isRetiringResources else { return }
        let effective = effectSettings.map { setting in
            var result = setting
            if effectsBypassed { result.isEnabled = false }
            return result
        }
        effectParameterTransition.apply(effective, immediately: immediately, force: force)
    }

    private func commitEffectSettings(_ settings: [RealtimeAudioEffectSetting]) {
        for setting in settings {
            effectPipeline.first(where: { $0.kind == setting.kind })?.apply(setting: setting)
        }
        // Safety latency and trim stay fixed through user-DSP bypass and its
        // retained tails, matching iPhone's always-present final sample limiter.
    }

    private func persistEffectSettings() {
        guard let data = try? JSONEncoder().encode(effectSettings) else { return }
        UserDefaults.standard.set(data, forKey: Self.effectSettingsKey)
    }

    private static func loadEffectSettings(
        defaults: [RealtimeAudioEffectSetting]
    ) -> [RealtimeAudioEffectSetting] {
        guard let data = UserDefaults.standard.data(forKey: effectSettingsKey),
              let saved = try? JSONDecoder().decode([RealtimeAudioEffectSetting].self, from: data) else {
            return defaults
        }
        let savedByKind = Dictionary(saved.map { ($0.kind, $0) }, uniquingKeysWith: { _, latest in latest })
        return defaults.map { defaultSetting in
            guard var restored = savedByKind[defaultSetting.kind] else { return defaultSetting }
            let definitions = defaultSetting.kind.parameterDefinitions
            restored.parameters = Dictionary(uniqueKeysWithValues: definitions.map { definition in
                let savedValue = restored.parameters[definition.key] ?? definition.defaultValue
                return (definition.key, min(max(savedValue, definition.range.lowerBound), definition.range.upperBound))
            })
            return restored
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func tick() {
        elapsed = currentElapsed()
        publishQueueState()
        prepareNextTrackIfNeeded()
    }

    private func editQueue(_ mutation: (inout [Track]) -> Void) {
        let previous = playbackQueue
        mutation(&playbackQueue)
        guard previous != playbackQueue else { return }
        queueUndoStack.append(previous)
        if queueUndoStack.count > 20 { queueUndoStack.removeFirst() }
        publishQueueState(force: true)
    }

    private func publishQueueState(force: Bool = false) {
        let positionBucket = Int(max(elapsed, 0) / 5)
        guard force || positionBucket != lastPublishedPositionBucket else { return }
        lastPublishedPositionBucket = positionBucket
        let updated = PlaybackQueueState(
            trackIDs: playbackQueue.map(\.id),
            currentTrackID: currentTrack?.id,
            position: currentTrack == nil ? 0 : elapsed
        )
        if force || updated != queueState { queueState = updated }
    }

    private static func sampleRateString(_ rate: Double) -> String {
        let kilohertz = rate / 1_000
        if abs(kilohertz.rounded() - kilohertz) < 0.01 {
            return String(format: "%.0f kHz", kilohertz)
        }
        return String(format: "%.1f kHz", kilohertz)
    }

    private func logSignalPath(reason: String) {
        guard let line = signalPathSnapshot?.diagnosticLine else { return }
        Self.signalPathLogger.info("reason=\(reason, privacy: .public) \(line, privacy: .public)")
    }
}
