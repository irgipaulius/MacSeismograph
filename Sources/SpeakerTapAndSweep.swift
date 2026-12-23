import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import Accelerate

/// Captures global system audio output using CoreAudio Process Tap (macOS 14.2+),
/// applies a 4th-order 320 Hz Butterworth anti-alias filter (vDSP_biquadD), and
/// downsamples to ~805 Hz with monotonic timestamps aligned to ProcessInfo.systemUptime.
final class SpeakerTap {
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    private let targetRate = 805.0
    private var nativeRate = 48000.0
    private var decPhase = 0.0

    private var biquadSetup: vDSP_biquad_SetupD?
    private var biquadDelay = [Double](repeating: 0, count: 2 * 2 + 2)
    private var doubleBuf = [Double](repeating: 0, count: 4096)
    private var filteredBuf = [Double](repeating: 0, count: 4096)

    private let hostToSec: Double = {
        var tb = mach_timebase_info()
        mach_timebase_info(&tb)
        return Double(tb.numer) / (Double(tb.denom) * 1e9)
    }()

    private let lock = NSLock()
    private var _status = "Tap off"
    private var _hasAudio = false
    private var _totalCallbacks = 0

    var status: String {
        lock.lock(); defer { lock.unlock() }
        return _status
    }
    var hasAudio: Bool {
        lock.lock(); defer { lock.unlock() }
        return _hasAudio
    }

    var onSamples: (([(Double, Double)]) -> Void)?

    private func setStatus(_ s: String) {
        lock.lock(); _status = s; lock.unlock()
    }

    func start() -> Bool {
        guard !isRunning else { return true }

        guard #available(macOS 14.2, *) else {
            setStatus("Tap requires macOS 14.2+")
            return false
        }

        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        let tapUID = desc.uuid.uuidString

        var newTapID: AudioObjectID = kAudioObjectUnknown
        var err = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard err == noErr, newTapID != kAudioObjectUnknown else {
            let msg = "Tap create failed (OSStatus \(err))"
            setStatus(msg)
            appLog("SpeakerTap: \(msg)")
            return false
        }
        tapID = newTapID

        let aggUID = "com.macseismograph.tapagg.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacSeismographTapAgg",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard err == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
            let msg = "Aggregate device failed (OSStatus \(err))"
            setStatus(msg)
            appLog("SpeakerTap: \(msg)")
            return false
        }
        aggDeviceID = newAggID

        var sr: Float64 = 48000.0
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(aggDeviceID, &srAddr, 0, nil, &srSize, &sr) == noErr && sr >= 8000 {
            nativeRate = sr
        } else {
            nativeRate = 48000.0
        }

        setupAntiAliasFilter(fs: nativeRate, fc: 320.0)
        decPhase = 0.0

        var procID: AudioDeviceIOProcID?
        let queue = DispatchQueue(label: "com.macseismograph.speakertap", qos: .userInteractive)
        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggDeviceID, queue) { [weak self] inNow, inInputData, inInputTime, _, _ in
            guard let self else { return }
            self.handleAudioBuffer(inInputData: inInputData, inputTime: inInputTime, nowTime: inNow)
        }
        guard err == noErr, let procID else {
            stop()
            let msg = "IOProc create failed (OSStatus \(err))"
            setStatus(msg)
            appLog("SpeakerTap: \(msg)")
            return false
        }
        ioProcID = procID

        err = AudioDeviceStart(aggDeviceID, procID)
        guard err == noErr else {
            stop()
            let msg = "AudioDeviceStart failed (OSStatus \(err))"
            setStatus(msg)
            appLog("SpeakerTap: \(msg)")
            return false
        }

        isRunning = true
        let msg = String(format: "CoreAudio Tap active (%.0f -> %.0f Hz)", nativeRate, targetRate)
        setStatus(msg)
        appLog("SpeakerTap: \(msg)")
        return true
    }

    func stop() {
        if let procID = ioProcID, aggDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggDeviceID, procID)
        }
        ioProcID = nil
        if aggDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggDeviceID)
            aggDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
        if let setup = biquadSetup {
            vDSP_biquad_DestroySetupD(setup)
            biquadSetup = nil
        }
        isRunning = false
        setStatus("Tap off")
    }

    deinit {
        stop()
    }

    private func setupAntiAliasFilter(fs: Double, fc: Double) {
        if let s = biquadSetup { vDSP_biquad_DestroySetupD(s) }
        let w0 = 2.0 * Double.pi * fc / fs
        let cosw = cos(w0)
        let sinw = sin(w0)
        let qs = [0.541196100146197, 1.3065629648763766]
        var coeffs: [Double] = []
        for q in qs {
            let alpha = sinw / (2.0 * q)
            let a0 = 1.0 + alpha
            let b0 = ((1.0 - cosw) * 0.5) / a0
            let b1 = (1.0 - cosw) / a0
            let b2 = b0
            let a1 = (-2.0 * cosw) / a0
            let a2 = (1.0 - alpha) / a0
            coeffs.append(contentsOf: [b0, b1, b2, a1, a2])
        }
        biquadDelay = [Double](repeating: 0, count: 2 * 2 + 2)
        biquadSetup = vDSP_biquad_CreateSetupD(coeffs, vDSP_Length(2))
    }

    private func handleAudioBuffer(
        inInputData: UnsafePointer<AudioBufferList>,
        inputTime: UnsafePointer<AudioTimeStamp>,
        nowTime: UnsafePointer<AudioTimeStamp>
    ) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let first = abl.first, let mData = first.mData, first.mDataByteSize > 0 else { return }
        let channels = max(1, Int(first.mNumberChannels))
        let totalFloats = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = totalFloats / channels
        guard frameCount > 0 else { return }

        if doubleBuf.count < frameCount {
            doubleBuf = [Double](repeating: 0, count: frameCount)
            filteredBuf = [Double](repeating: 0, count: frameCount)
        }

        let ptr = mData.assumingMemoryBound(to: Float.self)
        var maxAbs: Double = 0.0
        if channels == 1 {
            for i in 0..<frameCount {
                let v = Double(ptr[i])
                doubleBuf[i] = v
                let a = abs(v)
                if a > maxAbs { maxAbs = a }
            }
        } else {
            let invCh = 1.0 / Double(channels)
            for i in 0..<frameCount {
                var sum = 0.0
                for c in 0..<channels {
                    sum += Double(ptr[i * channels + c])
                }
                let v = sum * invCh
                doubleBuf[i] = v
                let a = abs(v)
                if a > maxAbs { maxAbs = a }
            }
        }

        lock.lock()
        _totalCallbacks += 1
        if maxAbs > 1e-5 { _hasAudio = true }
        lock.unlock()

        if let setup = biquadSetup {
            vDSP_biquadD(setup, &biquadDelay, &doubleBuf, 1, &filteredBuf, 1, vDSP_Length(frameCount))
        } else {
            for i in 0..<frameCount { filteredBuf[i] = doubleBuf[i] }
        }

        let hostTime = (inputTime.pointee.mFlags.contains(.hostTimeValid) && inputTime.pointee.mHostTime > 0)
            ? inputTime.pointee.mHostTime
            : nowTime.pointee.mHostTime
        let tStart = hostTime > 0 ? Double(hostTime) * hostToSec : ProcessInfo.processInfo.systemUptime

        let step = targetRate / nativeRate
        var out: [(Double, Double)] = []
        out.reserveCapacity(Int(Double(frameCount) * step) + 2)
        for i in 0..<frameCount {
            decPhase += step
            if decPhase >= 1.0 {
                decPhase -= 1.0
                let ts = tStart + Double(i) / nativeRate
                out.append((ts, filteredBuf[i]))
            }
        }
        if !out.isEmpty {
            onSamples?(out)
        }
    }
}

/// Plays a gentle, low-volume 8-second speaker test signal (60-155 Hz sweep + low harmonics)
/// to measure speaker-to-accelerometer chassis leakage and Layer 1 cancellation depth.
final class SpeakerExperimentPlayer {
    private var engine: AVAudioEngine?
    private var isPlaying = false

    func playSweep(
        durationSec: Double = 8.0,
        gain: Double = 0.28,
        onDirectRefBatch: @escaping ([(Double, Double)]) -> Void,
        onComplete: @escaping () -> Void
    ) {
        stop()
        let eng = AVAudioEngine()
        let outFormat = eng.outputNode.outputFormat(forBus: 0)
        let sr = outFormat.sampleRate > 0 ? outFormat.sampleRate : 48000.0
        let ch = max(1, outFormat.channelCount)
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: ch) else {
            DispatchQueue.main.async { onComplete() }
            return
        }

        var sampleIndex: Int64 = 0
        let totalSamples = Int64(durationSec * sr)
        var phase1 = 0.0
        var phase2 = 0.0
        var phase3 = 0.0
        var decPhase = 0.0
        let targetRate = 805.0
        let step = targetRate / sr
        var finished = false

        let srcNode = AVAudioSourceNode(format: fmt) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let n = Int(frameCount)
            let tNow = ProcessInfo.processInfo.systemUptime
            var refOut: [(Double, Double)] = []
            refOut.reserveCapacity(Int(Double(n) * step) + 2)

            for i in 0..<n {
                let sIdx = sampleIndex
                sampleIndex += 1
                var val = 0.0
                if sIdx < totalSamples {
                    let t = Double(sIdx) / sr
                    let fadeIn = min(1.0, t / 0.25)
                    let fadeOut = min(1.0, max(0.0, (durationSec - t) / 0.25))
                    let env = fadeIn * fadeOut

                    let fSweep = 60.0 + 95.0 * (0.5 - 0.5 * cos(2.0 * Double.pi * t / durationSec))
                    phase1 += 2.0 * Double.pi * fSweep / sr
                    phase2 += 2.0 * Double.pi * 78.0 / sr
                    phase3 += 2.0 * Double.pi * 112.0 / sr
                    val = gain * env * (0.55 * sin(phase1) + 0.28 * sin(phase2) + 0.17 * sin(phase3))
                } else if !finished {
                    finished = true
                    DispatchQueue.main.async {
                        self.stop()
                        onComplete()
                    }
                }

                let fVal = Float(val)
                for buf in abl {
                    if let ptr = buf.mData?.assumingMemoryBound(to: Float.self) {
                        ptr[i] = fVal
                    }
                }

                decPhase += step
                if decPhase >= 1.0 {
                    decPhase -= 1.0
                    refOut.append((tNow + Double(i) / sr, val))
                }
            }
            if !refOut.isEmpty {
                onDirectRefBatch(refOut)
            }
            return noErr
        }

        eng.attach(srcNode)
        eng.connect(srcNode, to: eng.mainMixerNode, format: fmt)
        eng.mainMixerNode.outputVolume = 1.0

        do {
            try eng.start()
            engine = eng
            isPlaying = true
            appLog(String(format: "SpeakerExperiment started: %.1fs sweep at gain=%.2f (%.0f Hz)", durationSec, gain, sr))
        } catch {
            appLog("SpeakerExperiment failed to start: \(error)")
            DispatchQueue.main.async { onComplete() }
        }
    }

    func stop() {
        if let eng = engine {
            eng.stop()
            engine = nil
        }
        isPlaying = false
    }
}
