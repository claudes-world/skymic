// SPDX-License-Identifier: MIT

import Foundation

public struct ChannelMeasurement: Equatable, Sendable {
    public let peakHz: Double
    public let rmsDBFS: Double
    public let tonePurity: Double

    public init(peakHz: Double, rmsDBFS: Double, tonePurity: Double) {
        self.peakHz = peakHz
        self.rmsDBFS = rmsDBFS
        self.tonePurity = tonePurity
    }
}

public struct StereoVerificationReport: Equatable, Sendable {
    public let label: String
    public let sampleRate: Double
    public let frameCount: Int
    public let left: ChannelMeasurement
    public let right: ChannelMeasurement
    public let expectedLeftHz: Double
    public let expectedRightHz: Double
    public let passed: Bool
    public let failures: [String]

    public var summaryLine: String {
        let status = passed ? "PASS" : "FAIL(\(failures.joined(separator: "; ")))"
        return String(
            format: "%@ rate=%.0fHz frames=%d L=(%.2fHz/%.2fdBFS/purity=%.2f exp=%.1fHz) R=(%.2fHz/%.2fdBFS/purity=%.2f exp=%.1fHz) => %@",
            label,
            sampleRate,
            frameCount,
            left.peakHz,
            left.rmsDBFS,
            left.tonePurity,
            expectedLeftHz,
            right.peakHz,
            right.rmsDBFS,
            right.tonePurity,
            expectedRightHz,
            status
        )
    }
}

/// Independent in-memory stereo frequency & RMS analyzer.
/// Never logs or writes raw audio samples to disk.
public enum StereoSignalVerifier {
    public struct Expectations: Sendable {
        public let leftFreqHz: Double
        public let rightFreqHz: Double
        public let minRMSdBFS: Double
        public let maxFreqErrorPercent: Double
        public let minFreqToleranceHz: Double
        public let minTonePurity: Double
        public let minDurationSeconds: Double

        public init(
            leftFreqHz: Double = 440.0,
            rightFreqHz: Double = 880.0,
            minRMSdBFS: Double = -30.0,
            maxFreqErrorPercent: Double = 1.5,
            minFreqToleranceHz: Double = 6.0,
            minTonePurity: Double = 0.65,
            minDurationSeconds: Double = 0.15
        ) {
            self.leftFreqHz = leftFreqHz
            self.rightFreqHz = rightFreqHz
            self.minRMSdBFS = minRMSdBFS
            self.maxFreqErrorPercent = maxFreqErrorPercent
            self.minFreqToleranceHz = minFreqToleranceHz
            self.minTonePurity = minTonePurity
            self.minDurationSeconds = minDurationSeconds
        }
    }

    public static func verify(
        label: String,
        left: [Float],
        right: [Float],
        sampleRate: Double,
        expectations: Expectations = Expectations()
    ) -> StereoVerificationReport {
        let count = min(left.count, right.count)
        guard sampleRate > 0, count > 0 else {
            let empty = ChannelMeasurement(peakHz: 0, rmsDBFS: -120.0, tonePurity: 0)
            return StereoVerificationReport(
                label: label,
                sampleRate: sampleRate,
                frameCount: count,
                left: empty,
                right: empty,
                expectedLeftHz: expectations.leftFreqHz,
                expectedRightHz: expectations.rightFreqHz,
                passed: false,
                failures: ["no samples captured (sampleRate=\(sampleRate), frames=\(count))"]
            )
        }

        // Trim a short settle margin (up to 10 ms at each end) when the segment is long enough,
        // so converter startup / rate-switch transients do not bias RMS or spectral peak.
        let margin = count > Int(sampleRate * 0.12) ? Int(sampleRate * 0.01) : 0
        let trimmedLeft = Array(left[margin..<(count - margin)])
        let trimmedRight = Array(right[margin..<(count - margin)])

        let leftMeas = analyzeChannel(trimmedLeft, sampleRate: sampleRate)
        let rightMeas = analyzeChannel(trimmedRight, sampleRate: sampleRate)

        var failures: [String] = []
        let minFrames = Int(sampleRate * expectations.minDurationSeconds)
        if count < minFrames {
            failures.append("insufficient frames (\(count) < \(minFrames) for \(expectations.minDurationSeconds)s)")
        }

        validateChannel(
            name: "left",
            measurement: leftMeas,
            expectedHz: expectations.leftFreqHz,
            expectations: expectations,
            failures: &failures
        )
        validateChannel(
            name: "right",
            measurement: rightMeas,
            expectedHz: expectations.rightFreqHz,
            expectations: expectations,
            failures: &failures
        )

        return StereoVerificationReport(
            label: label,
            sampleRate: sampleRate,
            frameCount: count,
            left: leftMeas,
            right: rightMeas,
            expectedLeftHz: expectations.leftFreqHz,
            expectedRightHz: expectations.rightFreqHz,
            passed: failures.isEmpty,
            failures: failures
        )
    }

    public static func verifyInterleaved(
        label: String,
        interleaved: [Float],
        channels: Int,
        sampleRate: Double,
        expectations: Expectations = Expectations()
    ) -> StereoVerificationReport {
        guard channels >= 2, interleaved.count >= channels else {
            let empty = ChannelMeasurement(peakHz: 0, rmsDBFS: -120.0, tonePurity: 0)
            return StereoVerificationReport(
                label: label,
                sampleRate: sampleRate,
                frameCount: 0,
                left: empty,
                right: empty,
                expectedLeftHz: expectations.leftFreqHz,
                expectedRightHz: expectations.rightFreqHz,
                passed: false,
                failures: ["expected at least 2 channels, got \(channels)"]
            )
        }
        let frames = interleaved.count / channels
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            left[i] = interleaved[i * channels]
            right[i] = interleaved[i * channels + 1]
        }
        return verify(
            label: label,
            left: left,
            right: right,
            sampleRate: sampleRate,
            expectations: expectations
        )
    }

    private static func validateChannel(
        name: String,
        measurement: ChannelMeasurement,
        expectedHz: Double,
        expectations: Expectations,
        failures: inout [String]
    ) {
        if measurement.rmsDBFS < expectations.minRMSdBFS {
            failures.append(
                String(
                    format: "%@ channel silent/missing (%.2f dBFS < %.2f dBFS)",
                    name,
                    measurement.rmsDBFS,
                    expectations.minRMSdBFS
                )
            )
            return
        }

        let allowedHz = max(
            expectations.minFreqToleranceHz,
            expectedHz * (expectations.maxFreqErrorPercent / 100.0)
        )
        let diffHz = abs(measurement.peakHz - expectedHz)
        if diffHz > allowedHz {
            failures.append(
                String(
                    format: "%@ channel pitch mismatch (measured %.2f Hz, expected %.2f Hz ± %.2f Hz)",
                    name,
                    measurement.peakHz,
                    expectedHz,
                    allowedHz
                )
            )
        }

        if measurement.tonePurity < expectations.minTonePurity {
            failures.append(
                String(
                    format: "%@ channel low tone purity (%.2f < %.2f)",
                    name,
                    measurement.tonePurity,
                    expectations.minTonePurity
                )
            )
        }
    }

    /// Computes RMS dBFS, Hann-windowed FFT peak frequency (parabolic interpolation), and tone purity.
    public static func analyzeChannel(_ samples: [Float], sampleRate: Double) -> ChannelMeasurement {
        guard !samples.isEmpty, sampleRate > 0 else {
            return ChannelMeasurement(peakHz: 0, rmsDBFS: -120.0, tonePurity: 0)
        }

        var mean = 0.0
        for s in samples { mean += Double(s) }
        mean /= Double(samples.count)

        var sumSq = 0.0
        for s in samples {
            let v = Double(s) - mean
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(samples.count))
        let rmsDBFS = rms > 1e-6 ? max(-120.0, min(0.0, 20.0 * log10(rms))) : -120.0
        if rms <= 1e-6 {
            return ChannelMeasurement(peakHz: 0, rmsDBFS: -120.0, tonePurity: 0)
        }

        // Choose largest power-of-2 FFT window up to 16384 that fits in `samples`.
        var fftSize = 16_384
        while fftSize > samples.count && fftSize > 256 {
            fftSize >>= 1
        }
        if fftSize > samples.count {
            return ChannelMeasurement(peakHz: 0, rmsDBFS: rmsDBFS, tonePurity: 0)
        }

        // Take a centered window of `fftSize` samples with Hann tapering.
        let startIdx = (samples.count - fftSize) / 2
        var real = [Double](repeating: 0, count: fftSize)
        var imag = [Double](repeating: 0, count: fftSize)
        let denom = Double(fftSize - 1)
        for i in 0..<fftSize {
            let w = 0.5 * (1.0 - cos((2.0 * Double.pi * Double(i)) / denom))
            real[i] = (Double(samples[startIdx + i]) - mean) * w
        }

        radix2FFT(&real, &imag)

        let half = fftSize / 2
        var power = [Double](repeating: 0, count: half)
        var totalPower = 0.0
        var peakBin = 1
        var peakPower = -1.0

        for k in 1..<half {
            let p = real[k] * real[k] + imag[k] * imag[k]
            power[k] = p
            totalPower += p
            if p > peakPower {
                peakPower = p
                peakBin = k
            }
        }

        guard totalPower > 0, peakPower > 0 else {
            return ChannelMeasurement(peakHz: 0, rmsDBFS: rmsDBFS, tonePurity: 0)
        }

        // Parabolic interpolation on log-magnitude around peakBin for sub-Hz precision.
        var delta = 0.0
        if peakBin > 1 && peakBin < half - 1 {
            let alpha = log(max(power[peakBin - 1], 1e-30))
            let beta = log(max(power[peakBin], 1e-30))
            let gamma = log(max(power[peakBin + 1], 1e-30))
            let d = alpha - 2.0 * beta + gamma
            if abs(d) > 1e-12 {
                delta = max(-0.5, min(0.5, 0.5 * (alpha - gamma) / d))
            }
        }

        let peakHz = (Double(peakBin) + delta) * (sampleRate / Double(fftSize))

        // Main-lobe purity: fraction of spectral power within ±3 bins of the peak.
        let lo = max(1, peakBin - 3)
        let hi = min(half - 1, peakBin + 3)
        var lobePower = 0.0
        for k in lo...hi {
            lobePower += power[k]
        }
        let purity = min(1.0, max(0.0, lobePower / totalPower))

        return ChannelMeasurement(peakHz: peakHz, rmsDBFS: rmsDBFS, tonePurity: purity)
    }

    private static func radix2FFT(_ real: inout [Double], _ imag: inout [Double]) {
        let n = real.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while (j & bit) != 0 {
                j ^= bit
                bit >>= 1
            }
            j ^= bit
            if i < j {
                real.swapAt(i, j)
                imag.swapAt(i, j)
            }
        }

        var len = 2
        while len <= n {
            let halfLen = len >> 1
            let angle = -2.0 * Double.pi / Double(len)
            let wLenRe = cos(angle)
            let wLenIm = sin(angle)
            var i = 0
            while i < n {
                var wRe = 1.0
                var wIm = 0.0
                for k in 0..<halfLen {
                    let uRe = real[i + k]
                    let uIm = imag[i + k]
                    let vRe = real[i + k + halfLen] * wRe - imag[i + k + halfLen] * wIm
                    let vIm = real[i + k + halfLen] * wIm + imag[i + k + halfLen] * wRe
                    real[i + k] = uRe + vRe
                    imag[i + k] = uIm + vIm
                    real[i + k + halfLen] = uRe - vRe
                    imag[i + k + halfLen] = uIm - vIm
                    let nextRe = wRe * wLenRe - wIm * wLenIm
                    let nextIm = wRe * wLenIm + wIm * wLenRe
                    wRe = nextRe
                    wIm = nextIm
                }
                i += len
            }
            len <<= 1
        }
    }
}
