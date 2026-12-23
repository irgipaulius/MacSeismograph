import Foundation
import Darwin

// Force Touch actuator test tone synthesis (technique credited to nospeaker, MIT License; see NOTICE)
final class TrackpadSynth {
    typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
    typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
    typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
    typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

    private let mtHandle: UnsafeMutableRawPointer?
    private let actuatorClose: ActuatorClose?
    private let actuationCreate: ActuationCreate?
    private let actuationPlay: ActuationPlay?

    private var motor: CFTypeRef?
    private var motorPointer: UnsafeMutableRawPointer?

    let isAvailable: Bool
    private let queue = DispatchQueue(label: "com.macseismograph.haptics", qos: .userInteractive)
    private let lock = NSLock()
    private var generation: UInt64 = 0

    private let ticksPerSecond: Double = {
        var tb = mach_timebase_info()
        mach_timebase_info(&tb)
        return 1e9 * Double(tb.denom) / Double(tb.numer)
    }()

    init() {
        let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
        mtHandle = h
        func sym<T>(_ name: String, _: T.Type) -> T? {
            guard let h, let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }

        let createList = sym("MTDeviceCreateList", CreateList.self)
        let getID = sym("MTDeviceGetDeviceID", GetID.self)
        let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
        let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
        let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
        actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
        actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
        actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

        guard let createList, let getID, let actuatorCreate, let actuatorOpen,
              actuationCreate != nil, actuationPlay != nil,
              let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
            isAvailable = false
            appLog("TrackpadSynth: MultitouchSupport actuator unavailable")
            return
        }

        var ids: [(id: UInt64, builtIn: Bool)] = []
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var id: UInt64 = 0
            if getID(dev, &id) == 0 {
                ids.append((id, isBuiltIn?(dev) ?? false))
            }
        }

        for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
            if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
                motor = ref
                motorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
                isAvailable = true
                appLog("TrackpadSynth: opened \(d.builtIn ? "built-in" : "external") Force Touch actuator (id=\(d.id))")
                return
            }
        }
        isAvailable = false
        appLog("TrackpadSynth: no Force Touch actuator could be opened")
    }

    deinit {
        if let motor, let actuatorClose {
            _ = actuatorClose(motor)
        }
    }

    func cancel() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    private func isCurrent(_ tok: UInt64) -> Bool {
        lock.lock()
        let ok = (generation == tok)
        lock.unlock()
        return ok
    }

    private func playTone(hz: Double, ms: Double, level: Double) {
        guard isAvailable, let mp = motorPointer, let create = actuationCreate, let act = actuationPlay else { return }
        let lv = Float(min(1.0, max(0.0, level)))
        guard lv > 0.005 else { return }
        let shape: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
            "Tones": [[
                "Type": "Sine",
                "Amplitude": 1.0,
                "DurationMS": ms,
                "DelayMS": 0.0,
                "FrequencykHz": max(0.02, min(4.5, hz / 1000.0)),
            ]],
        ]
        guard let actuation = create(shape as CFDictionary, 0) else { return }
        _ = act(actuation, mp, 0, lv, 0)
        Unmanaged<AnyObject>.fromOpaque(actuation).release()
    }

    /// Plays a quiet known haptic signal (50 Hz and 66.7 Hz phase-coherent chunks) and streams
    /// the exact synthesized drive waveform at ~805 Hz into onRefBatch for Layer 2 cancellation.
    func playTestHaptic(
        durationSec: Double = 5.0,
        level: Double = 0.16,
        onRefBatch: @escaping ([(Double, Double)]) -> Void,
        onComplete: @escaping () -> Void
    ) {
        guard isAvailable else {
            DispatchQueue.main.async { onComplete() }
            return
        }
        lock.lock()
        generation &+= 1
        let tok = generation
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            appLog(String(format: "TestHaptic started: %.1fs at level=%.2f", durationSec, level))
            let startMach = mach_absolute_time()
            let dt = 1.0 / 805.0
            let chunkDur = 0.060 // 60 ms -> 3 cycles at 50 Hz, 4 cycles at 66.67 Hz
            var t = 0.0
            var chunkIdx = 0

            while t < durationSec && self.isCurrent(tok) {
                let hz = 50.0
                let tChunkStart = ProcessInfo.processInfo.systemUptime
                self.playTone(hz: hz, ms: chunkDur * 1000.0, level: level)

                let nSamp = Int((chunkDur / dt).rounded())
                var batch: [(Double, Double)] = []
                batch.reserveCapacity(nSamp)
                for i in 0..<nSamp {
                    let localT = Double(i) * dt
                    let val = level * sin(2.0 * Double.pi * hz * localT)
                    batch.append((tChunkStart + localT, val))
                }
                onRefBatch(batch)

                t += chunkDur
                chunkIdx += 1
                mach_wait_until(startMach + UInt64(t * self.ticksPerSecond))
            }
            appLog("TestHaptic finished")
            DispatchQueue.main.async { onComplete() }
        }
    }
}
