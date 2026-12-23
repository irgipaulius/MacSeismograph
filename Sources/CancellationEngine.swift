import Foundation
import Accelerate

/// Thread-safe timestamped reference ring buffer for aligning audio/haptic references
/// to accelerometer sample timestamps (both on ProcessInfo.systemUptime).
final class ReferenceRing {
    private let lock = NSLock()
    private let cap = 4096
    private var ts = [Double](repeating: 0, count: 4096)
    private var vals = [Double](repeating: 0, count: 4096)
    private var head = 0
    private var count = 0
    private var lastWriteTime = 0.0

    func pushBatch(_ batch: [(Double, Double)]) {
        guard !batch.isEmpty else { return }
        lock.lock()
        for (t, v) in batch {
            ts[head] = t
            vals[head] = v
            head = (head + 1) % cap
            if count < cap { count += 1 }
            if t > lastWriteTime { lastWriteTime = t }
        }
        lock.unlock()
    }

    func sampleBatch(timestamps: [Double], out: inout [Double]) {
        let n = timestamps.count
        if out.count < n { out = [Double](repeating: 0, count: n) }

        lock.lock()
        defer { lock.unlock() }
        guard count >= 2 else {
            for i in 0..<n { out[i] = 0 }
            return
        }

        let newestIdx = (head - 1 + cap) % cap
        let oldestIdx = (head - count + cap) % cap
        let tNewest = ts[newestIdx]
        let tOldest = ts[oldestIdx]

        for i in 0..<n {
            let t = timestamps[i]
            if t < tOldest - 0.15 || t > tNewest + 0.15 {
                out[i] = 0
                continue
            }
            if t >= tNewest {
                out[i] = (t - tNewest < 0.05) ? vals[newestIdx] : 0
                continue
            }
            if t <= tOldest {
                out[i] = 0
                continue
            }
            var lo = 0
            var hi = count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) >> 1
                let idx = (oldestIdx + mid) % cap
                if ts[idx] <= t { lo = mid } else { hi = mid }
            }
            let i0 = (oldestIdx + lo) % cap
            let i1 = (oldestIdx + hi) % cap
            let dt = ts[i1] - ts[i0]
            if dt > 1e-9 && dt < 0.05 {
                let frac = (t - ts[i0]) / dt
                out[i] = vals[i0] + frac * (vals[i1] - vals[i0])
            } else {
                out[i] = vals[i0]
            }
        }
    }

    func reset() {
        lock.lock()
        head = 0
        count = 0
        lastWriteTime = 0
        lock.unlock()
    }
}

/// 3-axis adaptive NLMS FIR filter (L = 128 taps at ~805 Hz = ~159 ms) using vDSP.
/// Includes a double-talk freeze so slaps/bumps/scratches do not corrupt the weights.
final class AdaptiveNLMS3Axis {
    let taps: Int
    private var wX: [Double]
    private var wY: [Double]
    private var wZ: [Double]
    private var refHist: [Double]
    private let mu: Double
    private let eps: Double
    private let leak: Double
    private(set) var isFrozen = false

    init(taps: Int = 128, mu: Double = 0.06, eps: Double = 5e-4, leak: Double = 0.9998) {
        self.taps = taps
        self.mu = mu
        self.eps = eps
        self.leak = leak
        wX = [Double](repeating: 0, count: taps)
        wY = [Double](repeating: 0, count: taps)
        wZ = [Double](repeating: 0, count: taps)
        refHist = [Double](repeating: 0, count: taps)
    }

    func reset() {
        for i in 0..<taps { wX[i] = 0; wY[i] = 0; wZ[i] = 0; refHist[i] = 0 }
        isFrozen = false
    }

    /// Processes a batch of n samples; subtracts estimated reference vibration from (x, y, z).
    func processBatch(
        ref: [Double],
        xIn: [Double], yIn: [Double], zIn: [Double],
        xOut: inout [Double], yOut: inout [Double], zOut: inout [Double],
        count n: Int
    ) {
        var refSumSq = 0.0
        var inSumSq = 0.0
        for i in 0..<n {
            refSumSq += ref[i] * ref[i]
            inSumSq += xIn[i] * xIn[i] + yIn[i] * yIn[i] + zIn[i] * zIn[i]
        }
        let refRms = sqrt(refSumSq / Double(max(1, n)))
        let inRms = sqrt(inSumSq / Double(max(1, n)))

        let freezeUpdate = (refRms < 1e-4) || (inRms > 0.035 && inRms > 0.4 * refRms)
        isFrozen = freezeUpdate && (refRms >= 1e-4)

        let tapsLen = vDSP_Length(taps)
        for i in 0..<n {
            refHist.withUnsafeMutableBufferPointer { buf in
                let base = buf.baseAddress!
                memmove(base.advanced(by: 1), base, (taps - 1) * MemoryLayout<Double>.size)
                base[0] = ref[i]
            }

            var yHatX = 0.0, yHatY = 0.0, yHatZ = 0.0
            vDSP_dotprD(wX, 1, refHist, 1, &yHatX, tapsLen)
            vDSP_dotprD(wY, 1, refHist, 1, &yHatY, tapsLen)
            vDSP_dotprD(wZ, 1, refHist, 1, &yHatZ, tapsLen)

            let eX = xIn[i] - yHatX
            let eY = yIn[i] - yHatY
            let eZ = zIn[i] - yHatZ
            xOut[i] = eX
            yOut[i] = eY
            zOut[i] = eZ

            if !freezeUpdate {
                var norm = 0.0
                vDSP_dotprD(refHist, 1, refHist, 1, &norm, tapsLen)
                let denom = norm + eps
                var stepX = mu * eX / denom
                var stepY = mu * eY / denom
                var stepZ = mu * eZ / denom
                var lk = leak

                vDSP_vsmulD(wX, 1, &lk, &wX, 1, tapsLen)
                vDSP_vsmulD(wY, 1, &lk, &wY, 1, tapsLen)
                vDSP_vsmulD(wZ, 1, &lk, &wZ, 1, tapsLen)

                vDSP_vsmaD(refHist, 1, &stepX, wX, 1, &wX, 1, tapsLen)
                vDSP_vsmaD(refHist, 1, &stepY, wY, 1, &wY, 1, tapsLen)
                vDSP_vsmaD(refHist, 1, &stepZ, wZ, 1, &wZ, 1, tapsLen)
            }
        }
    }
}

/// 3-axis low-latency STFT Overlap-Add Wiener / Spectral Subtraction filter (N=256, hop=64).
/// Learns per-axis idle noise PSD during a 5 s calibration window.
final class SpectralWiener3Axis {
    private let N = 256
    private let hop = 64
    private let halfN = 128
    private let log2n: vDSP_Length = 8
    private var fftSetup: FFTSetupD?
    private var win: [Double]

    private var inBuf: [[Double]]
    private var olaBuf: [[Double]]
    private var outQueue: [[Double]]
    private var inCount = 0

    private(set) var isCalibrating = false
    private(set) var isCalibrated = false
    private(set) var calibrationRemaining = 0.0
    private var calFramesTarget = 62
    private var calFramesDone = 0
    private var noiseAcc: [[Double]]
    private var noisePsd: [[Double]]
    private var prevGain: [[Double]]

    init() {
        fftSetup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2))
        var w = [Double](repeating: 0, count: 256)
        for i in 0..<256 { w[i] = sin(Double.pi * Double(i) / 256.0) }
        win = w

        inBuf = Array(repeating: [Double](repeating: 0, count: 256), count: 3)
        olaBuf = Array(repeating: [Double](repeating: 0, count: 256), count: 3)
        outQueue = Array(repeating: [], count: 3)
        noiseAcc = Array(repeating: [Double](repeating: 0, count: 128), count: 3)
        noisePsd = Array(repeating: [Double](repeating: 1e-12, count: 128), count: 3)
        prevGain = Array(repeating: [Double](repeating: 1.0, count: 128), count: 3)
    }

    deinit {
        if let s = fftSetup { vDSP_destroy_fftsetupD(s) }
    }

    func startCalibration(seconds: Double = 5.0, fs: Double = 805.0) {
        calFramesTarget = max(10, Int((seconds * fs / Double(hop)).rounded()))
        calFramesDone = 0
        for a in 0..<3 {
            for k in 0..<halfN { noiseAcc[a][k] = 0 }
        }
        isCalibrating = true
        calibrationRemaining = seconds
        appLog("Layer 3 calibration started (\(String(format: "%.1f", seconds))s, \(calFramesTarget) STFT frames)")
    }

    func processBatch(
        enabled: Bool,
        xIn: [Double], yIn: [Double], zIn: [Double],
        xOut: inout [Double], yOut: inout [Double], zOut: inout [Double],
        count n: Int
    ) {
        let inputs = [xIn, yIn, zIn]
        for i in 0..<n {
            for a in 0..<3 {
                inBuf[a].withUnsafeMutableBufferPointer { buf in
                    let base = buf.baseAddress!
                    memmove(base, base.advanced(by: 1), (N - 1) * MemoryLayout<Double>.size)
                    base[N - 1] = inputs[a][i]
                }
            }
            inCount += 1
            if inCount >= hop {
                inCount = 0
                processFrame(applyFilter: enabled && isCalibrated)
            }
            if !outQueue[0].isEmpty {
                xOut[i] = outQueue[0].removeFirst()
                yOut[i] = outQueue[1].removeFirst()
                zOut[i] = outQueue[2].removeFirst()
            } else {
                xOut[i] = xIn[i]
                yOut[i] = yIn[i]
                zOut[i] = zIn[i]
            }
        }
    }

    private func processFrame(applyFilter: Bool) {
        guard let setup = fftSetup else { return }
        let invScale = 1.0 / (2.0 * Double(N) * 2.0)

        for a in 0..<3 {
            var framed = [Double](repeating: 0, count: N)
            vDSP_vmulD(inBuf[a], 1, win, 1, &framed, 1, vDSP_Length(N))

            var realp = [Double](repeating: 0, count: halfN)
            var imagp = [Double](repeating: 0, count: halfN)

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    framed.withUnsafeBufferPointer { fBuf in
                        fBuf.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: halfN) { cPtr in
                            vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(halfN))
                        }
                    }
                    vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                    if isCalibrating {
                        for k in 1..<halfN {
                            let p = rBuf[k] * rBuf[k] + iBuf[k] * iBuf[k]
                            noiseAcc[a][k] += p
                        }
                    }

                    if applyFilter {
                        for k in 1..<halfN {
                            let p = rBuf[k] * rBuf[k] + iBuf[k] * iBuf[k]
                            let nPsd = noisePsd[a][k]
                            let snr = max(0.0, p / max(nPsd, 1e-18) - 1.0)
                            let gRaw = max(0.10, snr / (snr + 1.3))
                            let g = 0.55 * prevGain[a][k] + 0.45 * gRaw
                            prevGain[a][k] = g
                            rBuf[k] *= g
                            iBuf[k] *= g
                        }
                        rBuf[0] *= prevGain[a][1]
                        iBuf[0] *= prevGain[a][halfN - 1]
                    }

                    vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                    framed.withUnsafeMutableBufferPointer { fBuf in
                        fBuf.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: halfN) { cPtr in
                            vDSP_ztocD(&split, 1, cPtr, 2, vDSP_Length(halfN))
                        }
                    }
                }
            }

            var synth = [Double](repeating: 0, count: N)
            vDSP_vmulD(framed, 1, win, 1, &synth, 1, vDSP_Length(N))
            var sc = invScale
            vDSP_vsmulD(synth, 1, &sc, &synth, 1, vDSP_Length(N))

            for j in 0..<N {
                olaBuf[a][j] += synth[j]
            }
            for j in 0..<hop {
                outQueue[a].append(olaBuf[a][j])
            }
            olaBuf[a].withUnsafeMutableBufferPointer { buf in
                let base = buf.baseAddress!
                memmove(base, base.advanced(by: hop), (N - hop) * MemoryLayout<Double>.size)
                memset(base.advanced(by: N - hop), 0, hop * MemoryLayout<Double>.size)
            }
        }

        if isCalibrating {
            calFramesDone += 1
            calibrationRemaining = max(0.0, Double(calFramesTarget - calFramesDone) * Double(hop) / 805.0)
            if calFramesDone >= calFramesTarget {
                let invF = 1.0 / Double(calFramesDone)
                for a in 0..<3 {
                    for k in 0..<halfN {
                        noisePsd[a][k] = max(1e-18, noiseAcc[a][k] * invF)
                    }
                }
                isCalibrating = false
                isCalibrated = true
                calibrationRemaining = 0.0
                appLog("Layer 3 calibration complete (\(calFramesDone) frames)")
            }
        }
    }
}

/// 3-axis 15-100 Hz Butterworth bandpass + 3-second rolling RMS meter for per-layer dB readouts.
final class Band15to100Meter {
    private var setups: [vDSP_biquad_SetupD?] = []
    private var delays: [[Double]] = []
    private let winCap = 2400
    private var sqRing = [Double](repeating: 0, count: 2400)
    private var head = 0
    private var filled = 0
    private var sumSq = 0.0
    private var tmpIn = [Double](repeating: 0, count: 128)
    private var tmpOut = [Double](repeating: 0, count: 128)

    init(fs: Double = 805.0) {
        let q = 0.7071067811865476
        func hp(_ fc: Double) -> [Double] {
            let w0 = 2.0 * Double.pi * fc / fs
            let cw = cos(w0), sw = sin(w0), alpha = sw / (2.0 * q), a0 = 1.0 + alpha
            return [(1 + cw) / (2 * a0), -(1 + cw) / a0, (1 + cw) / (2 * a0), (-2 * cw) / a0, (1 - alpha) / a0]
        }
        func lp(_ fc: Double) -> [Double] {
            let w0 = 2.0 * Double.pi * fc / fs
            let cw = cos(w0), sw = sin(w0), alpha = sw / (2.0 * q), a0 = 1.0 + alpha
            return [(1 - cw) / (2 * a0), (1 - cw) / a0, (1 - cw) / (2 * a0), (-2 * cw) / a0, (1 - alpha) / a0]
        }
        let coeffs = hp(15.0) + lp(100.0)
        for _ in 0..<3 {
            setups.append(vDSP_biquad_CreateSetupD(coeffs, 2))
            delays.append([Double](repeating: 0, count: 2 * 2 + 2))
        }
    }

    deinit {
        for s in setups { if let s { vDSP_biquad_DestroySetupD(s) } }
    }

    func update(x: [Double], y: [Double], z: [Double], count n: Int) {
        if tmpIn.count < n {
            tmpIn = [Double](repeating: 0, count: n)
            tmpOut = [Double](repeating: 0, count: n)
        }
        var fx = [Double](repeating: 0, count: n)
        var fy = [Double](repeating: 0, count: n)
        var fz = [Double](repeating: 0, count: n)
        let axes = [x, y, z]
        for a in 0..<3 {
            for i in 0..<n { tmpIn[i] = axes[a][i] }
            if let s = setups[a] {
                vDSP_biquadD(s, &delays[a], &tmpIn, 1, &tmpOut, 1, vDSP_Length(n))
            }
            for i in 0..<n {
                if a == 0 { fx[i] = tmpOut[i] }
                else if a == 1 { fy[i] = tmpOut[i] }
                else { fz[i] = tmpOut[i] }
            }
        }
        for i in 0..<n {
            let sq = fx[i] * fx[i] + fy[i] * fy[i] + fz[i] * fz[i]
            if filled == winCap {
                sumSq -= sqRing[head]
            } else {
                filled += 1
            }
            sqRing[head] = sq
            sumSq = max(0.0, sumSq + sq)
            head = (head + 1) % winCap
        }
    }

    var rmsMg: Double {
        guard filled > 0 else { return 0.0 }
        return sqrt(sumSq / Double(filled)) * 1000.0
    }
}

struct CancellationStats {
    let raw15to100Mg: Double
    let l1ResidualMg: Double
    let l1RemovedDb: Double
    let l2ResidualMg: Double
    let l2RemovedDb: Double
    let l3ResidualMg: Double
    let l3RemovedDb: Double
    let totalRemovedDb: Double
    let l1Enabled: Bool
    let l2Enabled: Bool
    let l3Enabled: Bool
    let l1Frozen: Bool
    let l2Frozen: Bool
    let l3Calibrating: Bool
    let l3Calibrated: Bool
    let l3CalRemaining: Double
}

final class CancellationEngine {
    let spkRef = ReferenceRing()
    let hapRef = ReferenceRing()

    private let nlmsSpk = AdaptiveNLMS3Axis(taps: 128, mu: 0.06, eps: 5e-4, leak: 0.9998)
    private let nlmsHap = AdaptiveNLMS3Axis(taps: 128, mu: 0.06, eps: 5e-4, leak: 0.9998)
    private let wiener = SpectralWiener3Axis()

    private let mRaw = Band15to100Meter()
    private let mL1 = Band15to100Meter()
    private let mL2 = Band15to100Meter()
    private let mL3 = Band15to100Meter()

    var l1Enabled = false
    var l2Enabled = false
    var l3Enabled = false

    private var rSpk = [Double](repeating: 0, count: 64)
    private var rHap = [Double](repeating: 0, count: 64)
    private var x1 = [Double](repeating: 0, count: 64)
    private var y1 = [Double](repeating: 0, count: 64)
    private var z1 = [Double](repeating: 0, count: 64)
    private var x2 = [Double](repeating: 0, count: 64)
    private var y2 = [Double](repeating: 0, count: 64)
    private var z2 = [Double](repeating: 0, count: 64)
    private var x3 = [Double](repeating: 0, count: 64)
    private var y3 = [Double](repeating: 0, count: 64)
    private var z3 = [Double](repeating: 0, count: 64)

    func startLayer3Calibration(seconds: Double = 5.0, fs: Double = 805.0) {
        wiener.startCalibration(seconds: seconds, fs: fs)
    }

    func resetAdaptiveFilters() {
        nlmsSpk.reset()
        nlmsHap.reset()
    }

    func processBatch(
        timestamps: [Double],
        xIn: [Double], yIn: [Double], zIn: [Double],
        count n: Int
    ) -> (xClean: [Double], yClean: [Double], zClean: [Double], spkRef: [Double], hapRef: [Double]) {
        if rSpk.count < n {
            rSpk = [Double](repeating: 0, count: n)
            rHap = [Double](repeating: 0, count: n)
            x1 = [Double](repeating: 0, count: n); y1 = [Double](repeating: 0, count: n); z1 = [Double](repeating: 0, count: n)
            x2 = [Double](repeating: 0, count: n); y2 = [Double](repeating: 0, count: n); z2 = [Double](repeating: 0, count: n)
            x3 = [Double](repeating: 0, count: n); y3 = [Double](repeating: 0, count: n); z3 = [Double](repeating: 0, count: n)
        }

        mRaw.update(x: xIn, y: yIn, z: zIn, count: n)

        spkRef.sampleBatch(timestamps: timestamps, out: &rSpk)
        hapRef.sampleBatch(timestamps: timestamps, out: &rHap)

        if l1Enabled {
            nlmsSpk.processBatch(ref: rSpk, xIn: xIn, yIn: yIn, zIn: zIn, xOut: &x1, yOut: &y1, zOut: &z1, count: n)
        } else {
            for i in 0..<n { x1[i] = xIn[i]; y1[i] = yIn[i]; z1[i] = zIn[i] }
        }
        mL1.update(x: x1, y: y1, z: z1, count: n)

        if l2Enabled {
            nlmsHap.processBatch(ref: rHap, xIn: x1, yIn: y1, zIn: z1, xOut: &x2, yOut: &y2, zOut: &z2, count: n)
        } else {
            for i in 0..<n { x2[i] = x1[i]; y2[i] = y1[i]; z2[i] = z1[i] }
        }
        mL2.update(x: x2, y: y2, z: z2, count: n)

        if l3Enabled || wiener.isCalibrating {
            wiener.processBatch(enabled: l3Enabled, xIn: x2, yIn: y2, zIn: z2, xOut: &x3, yOut: &y3, zOut: &z3, count: n)
        } else {
            for i in 0..<n { x3[i] = x2[i]; y3[i] = y2[i]; z3[i] = z2[i] }
        }
        mL3.update(x: x3, y: y3, z: z3, count: n)

        return (x3, y3, z3, rSpk, rHap)
    }

    func currentStats() -> CancellationStats {
        let r0 = mRaw.rmsMg
        let r1 = mL1.rmsMg
        let r2 = mL2.rmsMg
        let r3 = mL3.rmsMg
        func dbRemoved(_ before: Double, _ after: Double) -> Double {
            guard before > 1e-6 && after > 1e-6 else { return 0.0 }
            return 20.0 * log10(before / after)
        }
        return CancellationStats(
            raw15to100Mg: r0,
            l1ResidualMg: r1,
            l1RemovedDb: l1Enabled ? dbRemoved(r0, r1) : 0.0,
            l2ResidualMg: r2,
            l2RemovedDb: l2Enabled ? dbRemoved(r1, r2) : 0.0,
            l3ResidualMg: r3,
            l3RemovedDb: (l3Enabled && wiener.isCalibrated) ? dbRemoved(r2, r3) : 0.0,
            totalRemovedDb: dbRemoved(r0, r3),
            l1Enabled: l1Enabled,
            l2Enabled: l2Enabled,
            l3Enabled: l3Enabled,
            l1Frozen: nlmsSpk.isFrozen,
            l2Frozen: nlmsHap.isFrozen,
            l3Calibrating: wiener.isCalibrating,
            l3Calibrated: wiener.isCalibrated,
            l3CalRemaining: wiener.calibrationRemaining
        )
    }
}
