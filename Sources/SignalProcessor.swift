import Foundation
import Accelerate
import Darwin

struct RecordedSample {
    let tRel: Double
    let epochMs: Int64
    let x: Double
    let y: Double
    let z: Double
    let linMag: Double
    let cleanX: Double
    let cleanY: Double
    let cleanZ: Double
    let cleanMag: Double
    let spkRef: Double
    let hapRef: Double
}

struct RecordingResult {
    let label: String
    let slug: String
    let url: URL
    let sampleCount: Int
    let durationSec: Double
    let sampleRate: Double
}

struct UISnapshot {
    let streaming: Bool
    let sampleRate: Double
    let cpuPercent: Double
    let totalSamples: Int
    let currentRmsMg: Double
    let currentPeakMg: Double
    let noiseFloorMg: Double
    let bandRmsMg: [Double]
    let cleanBandRmsMg: [Double]
    let waveformMg: [Float]
    let cleanWaveformMg: [Float]
    let spectrogramCols: [[UInt8]]
    let scratchScore: Double
    let scratchDetected: Bool
    let crestFactor: Double
    let modRatio2to6Hz: Double
    let dutyCycle: Double
    let scratchBandMg: Double
    let detectorMode: DetectorMode
    let fastSnap: FastDetectorSnapshot
    let isRecording: Bool
    let recordingLabel: String
    let recordingRemaining: Double
    let recordingProgress: Double
    let cancelStats: CancellationStats
}

final class SelfCPUMonitor {
    private var lastWall: Double = ProcessInfo.processInfo.systemUptime
    private var lastCpu: Double = 0
    private var cachedPercent: Double = 0

    init() {
        lastCpu = currentProcessCPUTime()
    }

    private func currentProcessCPUTime() -> Double {
        var basic = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr1 = withUnsafeMutablePointer(to: &basic) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        var total = 0.0
        if kr1 == KERN_SUCCESS {
            total += Double(basic.user_time.seconds) + Double(basic.user_time.microseconds) * 1e-6
            total += Double(basic.system_time.seconds) + Double(basic.system_time.microseconds) * 1e-6
        }

        var tinfo = task_thread_times_info()
        var tcount = mach_msg_type_number_t(MemoryLayout<task_thread_times_info>.size / MemoryLayout<natural_t>.size)
        let kr2 = withUnsafeMutablePointer(to: &tinfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(tcount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), $0, &tcount)
            }
        }
        if kr2 == KERN_SUCCESS {
            total += Double(tinfo.user_time.seconds) + Double(tinfo.user_time.microseconds) * 1e-6
            total += Double(tinfo.system_time.seconds) + Double(tinfo.system_time.microseconds) * 1e-6
        }
        return total
    }

    func samplePercent() -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastWall
        if dt >= 1.0 {
            let cpu = currentProcessCPUTime()
            let dCpu = max(0.0, cpu - lastCpu)
            cachedPercent = (dCpu / dt) * 100.0
            lastWall = now
            lastCpu = cpu
        }
        return cachedPercent
    }
}

class SignalProcessor {
    private let lock = NSLock()
    let cancellation = CancellationEngine()
    private let cpuMonitor = SelfCPUMonitor()

    private var hasGravity = false
    private var gravX = 0.0, gravY = 0.0, gravZ = 0.0
    private let gravAlpha = 0.004

    private var prevAx = 0.0, prevAy = 0.0, prevAz = 0.0
    private var hpX = 0.0, hpY = 0.0, hpZ = 0.0
    private let hpAlpha = 0.80

    private var totalSamples = 0
    private var lastSampleTime = 0.0
    private var rateWindowStart = 0.0
    private var rateWindowCount = 0
    private var measuredRate = 805.0

    // Batch accumulator (32 samples = ~40 ms at 805 Hz) for efficient vDSP cancellation
    private let batchSize = 8
    private var batchT = [Double](repeating: 0, count: 32)
    private var batchRawGx = [Double](repeating: 0, count: 32)
    private var batchRawGy = [Double](repeating: 0, count: 32)
    private var batchRawGz = [Double](repeating: 0, count: 32)
    private var batchAx = [Double](repeating: 0, count: 32)
    private var batchAy = [Double](repeating: 0, count: 32)
    private var batchAz = [Double](repeating: 0, count: 32)
    private var batchLinMag = [Double](repeating: 0, count: 32)
    private var batchEpochMs = [Int64](repeating: 0, count: 32)
    private var batchCount = 0

    // Ring buffers for FFT & crest factor (raw + cleaned)
    private let fftSize = 256
    private let ringCap = 512
    private var ringX = [Double](repeating: 0, count: 512)
    private var ringY = [Double](repeating: 0, count: 512)
    private var ringZ = [Double](repeating: 0, count: 512)
    private var ringCleanX = [Double](repeating: 0, count: 512)
    private var ringCleanY = [Double](repeating: 0, count: 512)
    private var ringCleanZ = [Double](repeating: 0, count: 512)
    private var ringHpMag = [Double](repeating: 0, count: 512)
    private var ringLinMag = [Double](repeating: 0, count: 512)
    private var ringHead = 0
    private var ringFilled = 0

    // Waveform display rings (peak-hold every 4 samples -> ~200 Hz, 1000 pts = ~5 s)
    private let waveCap = 1000
    private var waveBuf = [Float](repeating: 0, count: 1000)
    private var cleanWaveBuf = [Float](repeating: 0, count: 1000)
    private var waveHead = 0
    private var decCount = 0
    private var decPeakMg: Float = 0
    private var decCleanPeakMg: Float = 0

    private let specColsCap = 240
    private let specBins = 128
    private var specHistory: [[UInt8]] = []

    private let log2n: vDSP_Length = 8
    private var fftSetup: FFTSetupD?
    private var hannWindow: [Double]
    private var sumW2: Double

    private let envCap = 32
    private var envScratch = [Double](repeating: 0, count: 32)
    private var envLow = [Double](repeating: 0, count: 32)
    private var envHead = 0
    private var envFilled = 0
    private var noiseFloorMg = 0.6
    private var floorInitialized = false
    private var floorWarmupValues: [Double] = []
    private var smoothScore = 0.0
    private var isDetected = false
    private let fastDetector = FastScratchDetector()
    private var detectorMode: DetectorMode = .fast

    private var lastLogTime = 0.0
    private var logCount = 0

    var recordingDuration = 8.0
    var includeExtraCSVColumns = true
    private var isRecording = false
    private var recLabel = ""
    private var recSlug = ""
    private var recStartTime = 0.0
    private var recSamples: [RecordedSample] = []
    var onRecordingFinished: ((RecordingResult) -> Void)?

    let recordingsDir: URL

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        recordingsDir = home.appendingPathComponent("Documents/MacSeismograph/recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        fftSetup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2))
        var win = [Double](repeating: 0, count: fftSize)
        vDSP_hann_windowD(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        hannWindow = win
        var sw2 = 0.0
        for w in win { sw2 += w * w }
        sumW2 = sw2

        specHistory = Array(repeating: [UInt8](repeating: 0, count: specBins), count: specColsCap)
    }

    deinit {
        if let setup = fftSetup { vDSP_destroy_fftsetupD(setup) }
    }

    func setLayerEnabled(layer: Int, enabled: Bool) {
        lock.lock()
        if layer == 1 { cancellation.l1Enabled = enabled }
        else if layer == 2 { cancellation.l2Enabled = enabled }
        else if layer == 3 { cancellation.l3Enabled = enabled }
        lock.unlock()
    }

    func startLayer3Calibration(seconds: Double = 5.0) {
        lock.lock()
        let fs = measuredRate > 100 ? measuredRate : 805.0
        cancellation.startLayer3Calibration(seconds: seconds, fs: fs)
        lock.unlock()
    }

    func getCancellationStats() -> CancellationStats {
        lock.lock()
        let st = cancellation.currentStats()
        lock.unlock()
        return st
    }

    func setDetectorMode(_ mode: DetectorMode) {
        lock.lock()
        detectorMode = mode
        if mode == .fast {
            fastDetector.reset()
        }
        lock.unlock()
    }

    func latestFastDetector() -> (mode: DetectorMode, snap: FastDetectorSnapshot, isRecording: Bool) {
        lock.lock()
        let res = (detectorMode, fastDetector.state, isRecording)
        lock.unlock()
        return res
    }

    /// Called on the HID thread at ~805 Hz; processes cancellation in 32-sample batches.
    func ingest(t: Double, x: Double, y: Double, z: Double) {
        var finishedSamples: [RecordedSample]? = nil
        var finishedLabel = ""
        var finishedSlug = ""
        var finishedDur = 0.0
        var includeExtra = true

        lock.lock()
        totalSamples += 1
        lastSampleTime = t

        if rateWindowStart == 0 { rateWindowStart = t }
        rateWindowCount += 1
        let dtRate = t - rateWindowStart
        if dtRate >= 1.0 {
            measuredRate = Double(rateWindowCount) / dtRate
            rateWindowStart = t
            rateWindowCount = 0
        }

        if !hasGravity {
            gravX = x; gravY = y; gravZ = z
            hasGravity = true
        } else {
            gravX += gravAlpha * (x - gravX)
            gravY += gravAlpha * (y - gravY)
            gravZ += gravAlpha * (z - gravZ)
        }

        let ax = x - gravX
        let ay = y - gravY
        let az = z - gravZ
        let linMag = sqrt(ax * ax + ay * ay + az * az)

        hpX = hpAlpha * (hpX + ax - prevAx)
        hpY = hpAlpha * (hpY + ay - prevAy)
        hpZ = hpAlpha * (hpZ + az - prevAz)
        prevAx = ax; prevAy = ay; prevAz = az
        let hpMag = sqrt(hpX * hpX + hpY * hpY + hpZ * hpZ)

        let bi = batchCount
        batchT[bi] = t
        batchRawGx[bi] = x
        batchRawGy[bi] = y
        batchRawGz[bi] = z
        batchAx[bi] = ax
        batchAy[bi] = ay
        batchAz[bi] = az
        batchLinMag[bi] = linMag
        batchEpochMs[bi] = Int64(Date().timeIntervalSince1970 * 1000.0)
        batchCount += 1

        ringX[ringHead] = ax
        ringY[ringHead] = ay
        ringZ[ringHead] = az
        ringHpMag[ringHead] = hpMag
        ringLinMag[ringHead] = linMag

        if batchCount >= batchSize {
            let n = batchCount
            let out = cancellation.processBatch(
                timestamps: batchT,
                xIn: batchAx, yIn: batchAy, zIn: batchAz,
                count: n
            )
            // Backfill cleaned rings and waveform + recording for this batch
            let startRing = (ringHead - (n - 1) + ringCap) % ringCap
            for i in 0..<n {
                let cx = out.xClean[i]
                let cy = out.yClean[i]
                let cz = out.zClean[i]
                let cmag = sqrt(cx * cx + cy * cy + cz * cz)
                let rIdx = (startRing + i) % ringCap
                ringCleanX[rIdx] = cx
                ringCleanY[rIdx] = cy
                ringCleanZ[rIdx] = cz
                fastDetector.ingest(ax: cx, ay: cy, az: cz, fs: measuredRate)

                let mg = Float(batchLinMag[i] * 1000.0)
                let cmg = Float(cmag * 1000.0)
                if mg > decPeakMg { decPeakMg = mg }
                if cmg > decCleanPeakMg { decCleanPeakMg = cmg }
                decCount += 1
                if decCount >= 4 {
                    waveBuf[waveHead] = decPeakMg
                    cleanWaveBuf[waveHead] = decCleanPeakMg
                    waveHead = (waveHead + 1) % waveCap
                    decCount = 0
                    decPeakMg = 0
                    decCleanPeakMg = 0
                }

                if isRecording {
                    if recStartTime == 0 { recStartTime = batchT[i] }
                    let elapsed = batchT[i] - recStartTime
                    recSamples.append(RecordedSample(
                        tRel: elapsed, epochMs: batchEpochMs[i],
                        x: batchRawGx[i], y: batchRawGy[i], z: batchRawGz[i],
                        linMag: batchLinMag[i],
                        cleanX: cx, cleanY: cy, cleanZ: cz, cleanMag: cmag,
                        spkRef: out.spkRef[i], hapRef: out.hapRef[i]
                    ))
                    if elapsed >= recordingDuration {
                        finishedSamples = recSamples
                        finishedLabel = recLabel
                        finishedSlug = recSlug
                        finishedDur = elapsed
                        includeExtra = includeExtraCSVColumns
                        isRecording = false
                        recSamples = []
                        recStartTime = 0
                    }
                }
            }
            batchCount = 0
        }

        ringHead = (ringHead + 1) % ringCap
        if ringFilled < ringCap { ringFilled += 1 }
        lock.unlock()

        if let samples = finishedSamples {
            saveRecordingAsync(samples: samples, label: finishedLabel, slug: finishedSlug, duration: finishedDur, includeExtra: includeExtra)
        }
    }

    func startRecording(label: String, slug: String) {
        lock.lock()
        isRecording = true
        recLabel = label
        recSlug = slug
        recStartTime = 0
        recSamples = []
        recSamples.reserveCapacity(7500)
        lock.unlock()
        appLog("Recording started: \(label) (\(slug))")
    }

    func cancelRecording() {
        lock.lock()
        let wasRec = isRecording
        isRecording = false
        recSamples = []
        recStartTime = 0
        lock.unlock()
        if wasRec { appLog("Recording cancelled") }
    }

    private func saveRecordingAsync(samples: [RecordedSample], label: String, slug: String, duration: Double, includeExtra: Bool) {
        let dir = recordingsDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let ts = df.string(from: Date())
            let filename = "\(slug)-\(ts).csv"
            let url = dir.appendingPathComponent(filename)

            var out = includeExtra
                ? "t_sec,epoch_ms,x_g,y_g,z_g,lin_mag_g,clean_x_g,clean_y_g,clean_z_g,clean_mag_g,spk_ref,hap_ref\n"
                : "t_sec,epoch_ms,x_g,y_g,z_g,lin_mag_g\n"
            out.reserveCapacity(samples.count * (includeExtra ? 120 : 64))
            for s in samples {
                if includeExtra {
                    out += String(format: "%.6f,%lld,%.7f,%.7f,%.7f,%.7f,%.7f,%.7f,%.7f,%.7f,%.6f,%.6f\n",
                                  s.tRel, s.epochMs, s.x, s.y, s.z, s.linMag,
                                  s.cleanX, s.cleanY, s.cleanZ, s.cleanMag, s.spkRef, s.hapRef)
                } else {
                    out += String(format: "%.6f,%lld,%.7f,%.7f,%.7f,%.7f\n",
                                  s.tRel, s.epochMs, s.x, s.y, s.z, s.linMag)
                }
            }
            do {
                try out.write(to: url, atomically: true, encoding: .utf8)
                let sr = duration > 0 ? Double(samples.count) / duration : 0
                appLog("Saved recording \(filename): \(samples.count) samples, \(String(format: "%.2f", duration))s, \(String(format: "%.1f", sr)) Hz")
                let res = RecordingResult(label: label, slug: slug, url: url,
                                          sampleCount: samples.count, durationSec: duration, sampleRate: sr)
                DispatchQueue.main.async {
                    self?.onRecordingFinished?(res)
                }
            } catch {
                appLog("ERROR saving recording \(filename): \(error)")
            }
        }
    }

    /// Cheap per-frame waveform copy into caller-owned persistent buffers (no allocation).
    func copyWaveforms(raw: inout [Float], clean: inout [Float]) {
        lock.lock()
        let wh = waveHead
        for i in 0..<waveCap {
            let wi = (wh + i) % waveCap
            raw[i] = waveBuf[wi]
            clean[i] = cleanWaveBuf[wi]
        }
        lock.unlock()
    }

    func computeSnapshot() -> UISnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let cpuPct = cpuMonitor.samplePercent()

        var snapX = [Double](repeating: 0, count: fftSize)
        var snapY = [Double](repeating: 0, count: fftSize)
        var snapZ = [Double](repeating: 0, count: fftSize)
        var snapCX = [Double](repeating: 0, count: fftSize)
        var snapCY = [Double](repeating: 0, count: fftSize)
        var snapCZ = [Double](repeating: 0, count: fftSize)
        var snapHp = [Double](repeating: 0, count: ringCap)
        var snapLin = [Double](repeating: 0, count: ringCap)
        var waveOut = [Float](repeating: 0, count: waveCap)
        var cleanWaveOut = [Float](repeating: 0, count: waveCap)

        lock.lock()
        let streaming = (totalSamples > 0) && ((now - lastSampleTime) < 1.0)
        let fs = measuredRate
        let tot = totalSamples
        let filled = ringFilled
        let head = ringHead
        let recActive = isRecording
        let recLbl = recLabel
        let recRem = recActive && recStartTime > 0 ? max(0, recordingDuration - (now - recStartTime)) : recordingDuration
        let recProg = recActive && recStartTime > 0 ? min(1.0, max(0.0, (now - recStartTime) / recordingDuration)) : 0.0
        let cStats = cancellation.currentStats()
        let detMode = detectorMode
        let fSnap = fastDetector.state

        let startFFT = (head - fftSize + ringCap) % ringCap
        for i in 0..<fftSize {
            let idx = (startFFT + i) % ringCap
            snapX[i] = ringX[idx]; snapY[i] = ringY[idx]; snapZ[i] = ringZ[idx]
            snapCX[i] = ringCleanX[idx]; snapCY[i] = ringCleanY[idx]; snapCZ[i] = ringCleanZ[idx]
        }
        for i in 0..<ringCap {
            let idx = (head + i) % ringCap
            snapHp[i] = ringHpMag[idx]
            snapLin[i] = ringLinMag[idx]
        }
        let wh = waveHead
        for i in 0..<waveCap {
            let wi = (wh + i) % waveCap
            waveOut[i] = waveBuf[wi]
            cleanWaveOut[i] = cleanWaveBuf[wi]
        }
        lock.unlock()

        var sumSq = 0.0, peakG = 0.0
        let countValid = min(filled, ringCap)
        if countValid > 0 {
            let offset = ringCap - countValid
            for i in offset..<ringCap {
                let v = snapLin[i]
                sumSq += v * v
                if v > peakG { peakG = v }
            }
        }
        let rmsMg = countValid > 0 ? sqrt(sumSq / Double(countValid)) * 1000.0 : 0.0
        let peakMg = peakG * 1000.0

        var hpSumSq = 0.0, hpPeak = 0.0
        if countValid > 0 {
            let offset = ringCap - countValid
            for i in offset..<ringCap {
                let v = snapHp[i]
                hpSumSq += v * v
                if v > hpPeak { hpPeak = v }
            }
        }
        let hpRms = countValid > 0 ? sqrt(hpSumSq / Double(countValid)) : 0.0
        let crest = hpRms > 1e-7 ? (hpPeak / hpRms) : 0.0

        let msBins = computePowerSpectrum(x: snapX, y: snapY, z: snapZ)
        let msClean = computePowerSpectrum(x: snapCX, y: snapCY, z: snapCZ)
        let df = fs / Double(fftSize)

        var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0
        var c0 = 0.0, c1 = 0.0, c2 = 0.0, c3 = 0.0
        var col = [UInt8](repeating: 0, count: specBins)
        for k in 1..<specBins {
            let freq = Double(k) * df
            let p = msBins[k]
            let pc = msClean[k]
            if freq >= 5.0 && freq < 30.0 { b0 += p; c0 += pc }
            else if freq >= 30.0 && freq < 100.0 { b1 += p; c1 += pc }
            else if freq >= 100.0 && freq < 300.0 { b2 += p; c2 += pc }
            else if freq >= 300.0 { b3 += p; c3 += pc }

            let db = 10.0 * log10(max(p, 1e-12))
            let norm = max(0.0, min(1.0, (db + 96.0) / 60.0))
            col[k] = UInt8(norm * 255.0)
        }
        col[0] = col[1]

        let bandMg = [sqrt(b0) * 1000.0, sqrt(b1) * 1000.0, sqrt(b2) * 1000.0, sqrt(b3) * 1000.0]
        let cleanBandMg = [sqrt(c0) * 1000.0, sqrt(c1) * 1000.0, sqrt(c2) * 1000.0, sqrt(c3) * 1000.0]

        if streaming {
            specHistory.removeFirst()
            specHistory.append(col)
        }

        let scratchBandMg = sqrt(b1 + b2) * 1000.0
        let lowBandMg = bandMg[0]

        if streaming && filled >= fftSize {
            envScratch[envHead] = scratchBandMg
            envLow[envHead] = lowBandMg
            envHead = (envHead + 1) % envCap
            if envFilled < envCap { envFilled += 1 }

            if !floorInitialized {
                floorWarmupValues.append(scratchBandMg)
                if floorWarmupValues.count >= 25 {
                    let sorted = floorWarmupValues.sorted()
                    noiseFloorMg = max(0.15, sorted[sorted.count / 4])
                    floorInitialized = true
                }
            } else {
                if scratchBandMg < noiseFloorMg * 1.4 {
                    noiseFloorMg = 0.985 * noiseFloorMg + 0.015 * scratchBandMg
                } else if scratchBandMg < noiseFloorMg * 2.5 {
                    noiseFloorMg = 0.998 * noiseFloorMg + 0.002 * scratchBandMg
                }
                noiseFloorMg = max(0.12, noiseFloorMg)
            }
        }

        let activeThresh = max(noiseFloorMg * 2.2, noiseFloorMg + 0.5)
        var activeCount = 0
        var envOrdered = [Double](repeating: 0, count: envCap)
        var envMean = 0.0, lowMean = 0.0
        if envFilled > 0 {
            for i in 0..<envCap {
                let idx = (envHead + i) % envCap
                let v = envScratch[idx]
                envOrdered[i] = v
                envMean += v
                lowMean += envLow[idx]
                if v > activeThresh { activeCount += 1 }
            }
            envMean /= Double(envCap)
            lowMean /= Double(envCap)
        }
        let duty = Double(activeCount) / Double(envCap)

        var modRatio = 0.0
        if envFilled >= envCap {
            let nMod = envCap
            var modPower = [Double](repeating: 0, count: nMod / 2)
            for k in 1..<(nMod / 2) {
                var re = 0.0, im = 0.0
                for n in 0..<nMod {
                    let w = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(n) / Double(nMod - 1))
                    let val = (envOrdered[n] - envMean) * w
                    let ang = -2.0 * Double.pi * Double(k * n) / Double(nMod)
                    re += val * cos(ang)
                    im += val * sin(ang)
                }
                modPower[k] = re * re + im * im
            }
            var totalMod = 0.0, bandMod = 0.0
            for k in 1..<(nMod / 2) {
                totalMod += modPower[k]
                if k >= 2 && k <= 8 { bandMod += modPower[k] }
            }
            if totalMod > 1e-12 { modRatio = bandMod / totalMod }
        }

        let snr = envMean / max(noiseFloorMg, 0.15)
        let energyScore = max(0.0, min(1.0, (snr - 1.8) / 3.5))
        let sustainedScore = max(0.0, min(1.0, (duty - 0.35) / 0.45))
        let crestScore = crest <= 5.5 ? 1.0 : (crest >= 9.5 ? 0.0 : 1.0 - (crest - 5.5) / 4.0)
        let bandRatioScore = max(0.0, min(1.0, (envMean / max(lowMean, 0.15) - 0.35) / 0.65))
        let modScore = max(0.0, min(1.0, (modRatio - 0.18) / 0.42))
        let rawScore = streaming ? (energyScore * sustainedScore * crestScore * bandRatioScore * (0.55 + 0.45 * modScore)) : 0.0
        smoothScore = 0.72 * smoothScore + 0.28 * rawScore
        if !isDetected && smoothScore >= 0.55 { isDetected = true }
        else if isDetected && smoothScore < 0.42 { isDetected = false }

        let logInterval = logCount < 5 ? 2.0 : 30.0
        if streaming && (now - lastLogTime >= logInterval) && filled >= fftSize {
            lastLogTime = now
            logCount += 1
            appLog(String(format: "STATS: rate=%.1f Hz | cpu=%.1f%% | raw15-100=%.3f mg | clean15-100=%.3f mg (%.1f dB) | L1=%.1fdB L2=%.1fdB L3=%.1fdB",
                          fs, cpuPct, cStats.raw15to100Mg, cStats.l3ResidualMg, cStats.totalRemovedDb,
                          cStats.l1RemovedDb, cStats.l2RemovedDb, cStats.l3RemovedDb))
        }

        return UISnapshot(
            streaming: streaming,
            sampleRate: fs,
            cpuPercent: cpuPct,
            totalSamples: tot,
            currentRmsMg: rmsMg,
            currentPeakMg: peakMg,
            noiseFloorMg: noiseFloorMg,
            bandRmsMg: bandMg,
            cleanBandRmsMg: cleanBandMg,
            waveformMg: waveOut,
            cleanWaveformMg: cleanWaveOut,
            spectrogramCols: specHistory,
            scratchScore: detMode == .fast ? fSnap.score : smoothScore,
            scratchDetected: detMode == .fast ? fSnap.detected : isDetected,
            crestFactor: detMode == .fast ? fSnap.crest : crest,
            modRatio2to6Hz: modRatio,
            dutyCycle: duty,
            scratchBandMg: detMode == .fast ? fSnap.bpRmsMg : scratchBandMg,
            detectorMode: detMode,
            fastSnap: fSnap,
            isRecording: recActive,
            recordingLabel: recLbl,
            recordingRemaining: recRem,
            recordingProgress: recProg,
            cancelStats: cStats
        )
    }

    private func computePowerSpectrum(x: [Double], y: [Double], z: [Double]) -> [Double] {
        guard let setup = fftSetup else { return [Double](repeating: 0, count: specBins) }
        var total = [Double](repeating: 0, count: specBins)
        let scale = 0.5 / (Double(fftSize) * sumW2)

        for axis in [x, y, z] {
            var windowed = [Double](repeating: 0, count: fftSize)
            vDSP_vmulD(axis, 1, hannWindow, 1, &windowed, 1, vDSP_Length(fftSize))

            var realp = [Double](repeating: 0, count: specBins)
            var imagp = [Double](repeating: 0, count: specBins)

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    windowed.withUnsafeBufferPointer { wBuf in
                        wBuf.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: specBins) { cPtr in
                            vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(specBins))
                        }
                    }
                    vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }

            for k in 1..<specBins {
                let re = realp[k]
                let im = imagp[k]
                total[k] += (re * re + im * im) * scale
            }
        }
        return total
    }
}
