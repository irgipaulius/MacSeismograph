import Foundation
import Accelerate

enum DetectorMode: Int {
    case fast = 0
    case legacy = 1
}

struct FastDetectorSnapshot {
    var score: Double = 0.0
    var detected: Bool = false
    var pActivity: Double = 0.0
    var pNotImpact: Double = 1.0
    var bpRmsMg: Double = 0.0
    var crest: Double = 0.0
    var subBlockCV: Double = 0.0
    var vetoActive: Bool = false
}

/// Direct Form II Transposed 2nd-order section (biquad) matching scipy.signal.sosfilt.
private struct BiquadSection {
    let b0: Double, b1: Double, b2: Double
    let a1: Double, a2: Double
    var z1: Double = 0.0
    var z2: Double = 0.0

    init(_ coeffs: [Double]) {
        // scipy SOS row: [b0, b1, b2, a0(=1), a1, a2]
        self.b0 = coeffs[0]
        self.b1 = coeffs[1]
        self.b2 = coeffs[2]
        self.a1 = coeffs[4]
        self.a2 = coeffs[5]
    }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    mutating func reset() {
        z1 = 0.0
        z2 = 0.0
    }
}

/// Two-section (4th-order bandpass) 3-axis causal Butterworth filter.
private struct TriAxisSOS {
    var sx0: BiquadSection, sx1: BiquadSection
    var sy0: BiquadSection, sy1: BiquadSection
    var sz0: BiquadSection, sz1: BiquadSection

    init(_ sos: [[Double]]) {
        sx0 = BiquadSection(sos[0]); sx1 = BiquadSection(sos[1])
        sy0 = BiquadSection(sos[0]); sy1 = BiquadSection(sos[1])
        sz0 = BiquadSection(sos[0]); sz1 = BiquadSection(sos[1])
    }

    @inline(__always)
    mutating func process(x: Double, y: Double, z: Double) -> (Double, Double, Double) {
        let ox = sx1.process(sx0.process(x))
        let oy = sy1.process(sy0.process(y))
        let oz = sz1.process(sz0.process(z))
        return (ox, oy, oz)
    }

    mutating func reset() {
        sx0.reset(); sx1.reset()
        sy0.reset(); sy1.reset()
        sz0.reset(); sz1.reset()
    }
}

/// Low-latency causal scratch/rub detector (~126 ms median, ~167 ms p90 onset latency).
/// Uses 3 causal Butterworth bandpass filters (5-18 Hz, 15-95 Hz, 38-95 Hz), a 256-sample
/// (318 ms) sliding window evaluated every 32 samples (~40 ms), two 10-feature L2-regularized
/// logistic classifiers (Stage 1: scratch/rub vs idle; Stage 2: scratch/rub vs typing/impacts),
/// a loud-impact cooldown veto, and an asymmetric confidence accumulator with hysteresis.
final class FastScratchDetector {
    private let winN = 256
    private let hopN = 32
    private let log2n: vDSP_Length = 8

    // 2nd-order Butterworth bandpass SOS coefficients designed at fs = 804.4 Hz
    private var lfFilter = TriAxisSOS([
        [0.0024032810565803985, 0.004806562113160797, 0.0024032810565803985, 1.0, -1.8851672755306275, 0.899710072460364],
        [1.0, -2.0, 1.0, 1.0, -1.9608579822838876, 0.9627892078289968]
    ])
    private var bpFilter = TriAxisSOS([
        [0.06683639363185463, 0.13367278726370926, 0.06683639363185463, 1.0, -1.1599951719377608, 0.4806646930866155],
        [1.0, -2.0, 1.0, 1.0, -1.8470017448724538, 0.8629070338705644]
    ])
    private var hfFilter = TriAxisSOS([
        [0.03736515726043807, 0.07473031452087614, 0.03736515726043807, 1.0, -1.3042492260980516, 0.6613175433726928],
        [1.0, -2.0, 1.0, 1.0, -1.707429603781635, 0.806155391730912]
    ])

    // Ring buffers (length 256)
    private var ringRawX = [Double](repeating: 0, count: 256)
    private var ringRawY = [Double](repeating: 0, count: 256)
    private var ringRawZ = [Double](repeating: 0, count: 256)
    private var ringBpX = [Double](repeating: 0, count: 256)
    private var ringBpY = [Double](repeating: 0, count: 256)
    private var ringBpZ = [Double](repeating: 0, count: 256)
    private var ringBpMag = [Double](repeating: 0, count: 256)
    private var ringHfMag = [Double](repeating: 0, count: 256)
    private var ringLfMag = [Double](repeating: 0, count: 256)

    private var head = 0
    private var filled = 0
    private var hopCount = 0

    // FFT scratch buffers (preallocated, zero per-frame allocations)
    private var fftSetup: FFTSetupD?
    private var hannWindow: [Double]
    private var sumW2: Double
    private var fftBuf = [Double](repeating: 0, count: 256)
    private var realBuf = [Double](repeating: 0, count: 128)
    private var imagBuf = [Double](repeating: 0, count: 128)
    private var powerBins = [Double](repeating: 0, count: 128)
    private var sortBuf = [Double](repeating: 0, count: 256)
    private var sbRms = [Double](repeating: 0, count: 8)

    // Folded logistic regression weights (standardization folded into w and b)
    // Stage 1: (scratch + rub) vs idle — 10 desk/lap-invariant 15-95 Hz features
    private let s1Weights: [Double] = [
        3.178982, 2.669634, -1.988579, 0.360514, 0.069002,
        0.236470, 1.989289, 0.649732, -0.378046, 21.352090
    ]
    private let s1Bias: Double = -2.721471

    // Stage 2: (scratch + rub) vs loud artifacts (typing, taps, desk bumps, walking)
    private let s2Weights: [Double] = [
        -0.906083, -0.965857, 0.590560, 0.008770, -0.581408,
         2.574186, -0.922147, -0.143521, -2.926459, -0.189306
    ]
    private let s2Bias: Double = 2.754865

    // Accumulator, hysteresis, and impact-cooldown veto (Opt3 operating point)
    private let alphaUp = 0.24
    private let alphaDn = 0.16
    private let onThresh = 0.54
    private let offThresh = 0.35
    private let vetoP2Thresh = 0.20
    private let vetoBpRmsMg = 5.5
    private let vetoBpPeakMg = 22.0
    private let vetoHoldFrames = 28  // ~1.1 s at 40 ms hop

    private var confidence = 0.0
    private var isDetected = false
    private var vetoRemaining = 0

    private(set) var state = FastDetectorSnapshot()

    init() {
        fftSetup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2))
        var win = [Double](repeating: 0, count: winN)
        var sw2 = 0.0
        for i in 0..<winN {
            let w = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(winN - 1))
            win[i] = w
            sw2 += w * w
        }
        hannWindow = win
        sumW2 = sw2
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetupD(setup)
        }
    }

    func reset() {
        lfFilter.reset()
        bpFilter.reset()
        hfFilter.reset()
        head = 0
        filled = 0
        hopCount = 0
        confidence = 0.0
        isDetected = false
        vetoRemaining = 0
        state = FastDetectorSnapshot()
    }

    /// Push one gravity-removed acceleration sample (in g). Evaluates every 32 samples (~40 ms).
    func ingest(ax: Double, ay: Double, az: Double, fs: Double) {
        let (lx, ly, lz) = lfFilter.process(x: ax, y: ay, z: az)
        let (bx, by, bz) = bpFilter.process(x: ax, y: ay, z: az)
        let (hx, hy, hz) = hfFilter.process(x: ax, y: ay, z: az)

        ringRawX[head] = ax
        ringRawY[head] = ay
        ringRawZ[head] = az
        ringBpX[head] = bx
        ringBpY[head] = by
        ringBpZ[head] = bz
        ringBpMag[head] = sqrt(bx * bx + by * by + bz * bz)
        ringHfMag[head] = sqrt(hx * hx + hy * hy + hz * hz)
        ringLfMag[head] = sqrt(lx * lx + ly * ly + lz * lz)

        head = (head + 1) & 255
        if filled < winN { filled += 1 }
        hopCount += 1

        if hopCount >= hopN && filled >= winN {
            hopCount = 0
            evaluateFrame(fs: fs > 100.0 ? fs : 804.4)
        }
    }

    private func evaluateFrame(fs: Double) {
        let n = winN
        let invN = 1.0 / Double(n)
        let start = head  // oldest sample in full 256-sample ring

        var bpSumSq = 0.0, hfSumSq = 0.0, lfSumSq = 0.0
        var bpPeakG = 0.0, bpMean = 0.0
        var axSumSqX = 0.0, axSumSqY = 0.0, axSumSqZ = 0.0

        for i in 0..<n {
            let idx = (start + i) & 255
            let bm = ringBpMag[idx]
            let hm = ringHfMag[idx]
            let lm = ringLfMag[idx]
            sortBuf[i] = bm
            bpSumSq += bm * bm
            hfSumSq += hm * hm
            lfSumSq += lm * lm
            bpMean += bm
            if bm > bpPeakG { bpPeakG = bm }
            let bx = ringBpX[idx], by = ringBpY[idx], bz = ringBpZ[idx]
            axSumSqX += bx * bx
            axSumSqY += by * by
            axSumSqZ += bz * bz
        }
        bpMean *= invN

        var bmVar = 0.0, bmM4 = 0.0
        for i in 0..<n {
            let d = sortBuf[i] - bpMean
            let d2 = d * d
            bmVar += d2
            bmM4 += d2 * d2
        }
        bmVar *= invN
        bmM4 *= invN
        let kurt = bmM4 / (bmVar * bmVar + 1e-18)

        let bpRms = sqrt(bpSumSq * invN) * 1000.0 + 1e-9
        let hfRms = sqrt(hfSumSq * invN) * 1000.0 + 1e-9
        let lfRms = sqrt(lfSumSq * invN) * 1000.0 + 1e-9
        let bpPeak = bpPeakG * 1000.0
        let crest = bpPeak / bpRms

        // Median and P95 on sorted bp_mag
        sortBuf.sort()
        let medBm = sortBuf[n / 2] * 1000.0 + 1e-9
        let p95Bm = sortBuf[Int(0.95 * Double(n - 1))] * 1000.0
        let p95Med = p95Bm / medBm

        // 8 sub-blocks of 32 samples (~40 ms each)
        var sbMean = 0.0
        var sbMin = Double.greatestFiniteMagnitude
        var sbMax = 0.0
        for b in 0..<8 {
            var s = 0.0
            let base = b * 32
            for j in 0..<32 {
                let v = ringBpMag[(start + base + j) & 255]
                s += v * v
            }
            let r = sqrt(s / 32.0) * 1000.0
            sbRms[b] = r
            sbMean += r
            if r < sbMin { sbMin = r }
            if r > sbMax { sbMax = r }
        }
        sbMean /= 8.0
        var sbVar = 0.0
        for b in 0..<8 {
            let d = sbRms[b] - sbMean
            sbVar += d * d
        }
        let sbCv = sqrt(sbVar / 8.0) / (sbMean + 1e-9)
        let sbMaxMin = sbMax / (sbMin + 1e-9)

        // Axis energy shares in 15-95 Hz
        let axX = sqrt(axSumSqX * invN)
        let axY = sqrt(axSumSqY * invN)
        let axZ = sqrt(axSumSqZ * invN)
        let axSum = axX + axY + axZ + 1e-12
        let fx = axX / axSum, fy = axY / axSum, fz = axZ / axSum
        let aniso = max(fx, max(fy, fz)) - min(fx, min(fy, fz))

        // 256-pt FFT spectral centroid & flatness in 15-95 Hz
        compute3AxisPower(start: start)
        let df = fs / Double(n)
        var pSum = 0.0, fPSum = 0.0, logPSum = 0.0
        var pCount = 0
        for k in 1..<128 {
            let freq = Double(k) * df
            if freq >= 15.0 && freq < 95.0 {
                let p = powerBins[k] + 1e-18
                pSum += p
                fPSum += freq * p
                logPSum += log(p)
                pCount += 1
            }
        }
        let cent = pSum > 0 ? (fPSum / pSum) : 30.0
        let flat = pCount > 0 ? (exp(logPSum / Double(pCount)) / (pSum / Double(pCount))) : 0.05

        // Feature vector (14 features)
        let f0 = log(bpRms + 0.05)
        let f1 = log(hfRms + 0.02)
        let f2 = log(hfRms / (bpRms + 1e-9) + 0.01)
        let f3 = crest
        let f4 = p95Med
        let f5 = log(kurt + 0.1)
        let f6 = sbCv
        let f7 = log(sbMaxMin + 0.1)
        let f8 = aniso
        let f9 = flat
        let f10 = log(lfRms + 0.05)
        let f11 = log(bpRms / (lfRms + 0.05) + 0.01)
        let f12 = fz
        let f13 = cent / 50.0

        // Stage 1: scratch/rub vs idle
        let z1 = s1Bias
            + s1Weights[0] * f0 + s1Weights[1] * f1 + s1Weights[2] * f2 + s1Weights[3] * f3 + s1Weights[4] * f4
            + s1Weights[5] * f5 + s1Weights[6] * f6 + s1Weights[7] * f7 + s1Weights[8] * f8 + s1Weights[9] * f9
        let p1 = 1.0 / (1.0 + exp(-max(-20.0, min(20.0, z1))))

        // Stage 2: scratch/rub vs loud artifacts
        let z2 = s2Bias
            + s2Weights[0] * f0 + s2Weights[1] * f1 + s2Weights[2] * f3 + s2Weights[3] * f5 + s2Weights[4] * f8
            + s2Weights[5] * f9 + s2Weights[6] * f10 + s2Weights[7] * f11 + s2Weights[8] * f12 + s2Weights[9] * f13
        let p2 = 1.0 / (1.0 + exp(-max(-20.0, min(20.0, z2))))

        var vetoNow = false
        if p2 < vetoP2Thresh || bpRms > vetoBpRmsMg || bpPeak > vetoBpPeakMg {
            vetoRemaining = vetoHoldFrames
            confidence *= 0.25
            isDetected = false
            vetoNow = true
        } else if vetoRemaining > 0 {
            vetoRemaining -= 1
            confidence *= 0.5
            isDetected = false
            vetoNow = true
        } else {
            let p = p1 * p2
            let a = (p > confidence) ? alphaUp : alphaDn
            confidence = (1.0 - a) * confidence + a * p
            if !isDetected && confidence >= onThresh {
                isDetected = true
            } else if isDetected && confidence < offThresh {
                isDetected = false
            }
        }

        state = FastDetectorSnapshot(
            score: confidence,
            detected: isDetected,
            pActivity: p1,
            pNotImpact: p2,
            bpRmsMg: bpRms,
            crest: crest,
            subBlockCV: sbCv,
            vetoActive: vetoNow
        )
    }

    private func compute3AxisPower(start: Int) {
        guard let setup = fftSetup else { return }
        let half = winN / 2
        let scale = 0.5 / (Double(winN) * sumW2)
        for k in 0..<half { powerBins[k] = 0.0 }

        func addAxis(_ ring: [Double]) {
            for i in 0..<winN {
                fftBuf[i] = ring[(start + i) & 255] * hannWindow[i]
            }
            realBuf.withUnsafeMutableBufferPointer { rPtr in
                imagBuf.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPDoubleSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    fftBuf.withUnsafeBufferPointer { sPtr in
                        sPtr.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: half) { cPtr in
                            vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    for k in 1..<half {
                        let re = split.realp[k]
                        let im = split.imagp[k]
                        powerBins[k] += (re * re + im * im) * scale
                    }
                }
            }
        }

        addAxis(ringRawX)
        addAxis(ringRawY)
        addAxis(ringRawZ)
    }
}
