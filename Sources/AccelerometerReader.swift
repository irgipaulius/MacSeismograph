import Foundation
import IOKit
import IOKit.hid

private let logMutex = NSLock()
private let logFilePath = "/tmp/macseismograph.log"
private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    return f
}()

func appLog(_ message: String) {
    let line = "[\(isoFormatter.string(from: Date()))] \(message)\n"
    logMutex.lock()
    defer { logMutex.unlock() }
    if let bytes = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFilePath) {
            if let handle = FileHandle(forWritingAtPath: logFilePath) {
                handle.seekToEndOfFile()
                handle.write(bytes)
                try? handle.close()
            }
        } else {
            FileManager.default.createFile(atPath: logFilePath, contents: bytes)
        }
    }
    fputs(line, stdout)
    fflush(stdout)
}

/// Streams 3-axis acceleration samples from the Apple Silicon SPU accelerometer
/// via IOKit HID (non-exclusive open, dedicated CFRunLoop thread).
///
/// The Apple SPU HID discovery and report-layout approach is based on public
/// documentation from the MIT-licensed spank project (see NOTICE).
final class AccelerometerReader {
    /// Invoked on the HID reader thread with (monotonicSeconds, x_g, y_g, z_g).
    var onSample: ((_ t: Double, _ x: Double, _ y: Double, _ z: Double) -> Void)?

    private static let vendorUsagePage = 0xFF00
    private static let accelerometerUsage = 3
    private static let q16Divisor = 65536.0
    private static let int16Divisor = 16384.0
    private static let reportCapacity = 256

    private let stateLock = NSLock()
    private var running = false
    private var device: IOHIDDevice?
    private var runLoop: CFRunLoop?
    private var readerThread: Thread?
    private var reportBuf: UnsafeMutablePointer<UInt8>?
    private var loggedFirstSample = false

    func start() -> Bool {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        configureSPUDrivers()

        guard let service = locateAccelerometerService() else {
            appLog("ERROR: Apple SPU accelerometer HID service not found")
            return false
        }
        defer { IOObjectRelease(service) }

        guard let hid = IOHIDDeviceCreate(kCFAllocatorDefault, service) else {
            appLog("ERROR: IOHIDDeviceCreate failed for accelerometer service")
            return false
        }

        let status = IOHIDDeviceOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
        guard status == kIOReturnSuccess else {
            appLog(String(format: "ERROR: IOHIDDeviceOpen failed (0x%08x)", UInt32(bitPattern: status)))
            return false
        }

        // Re-apply driver wake properties after opening the device.
        configureSPUDrivers()

        let buffer = reportBuf ?? UnsafeMutablePointer<UInt8>.allocate(capacity: Self.reportCapacity)
        reportBuf = buffer

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            hid,
            buffer,
            Self.reportCapacity,
            { context, _, _, _, _, reportPtr, reportLen in
                guard let context else { return }
                let instance = Unmanaged<AccelerometerReader>.fromOpaque(context).takeUnretainedValue()
                instance.processInputReport(bytes: reportPtr, count: reportLen)
            },
            ctx
        )

        stateLock.lock()
        device = hid
        running = true
        loggedFirstSample = false
        stateLock.unlock()

        let thread = Thread { [weak self] in
            guard let self, let rl = CFRunLoopGetCurrent() else { return }
            self.stateLock.lock()
            self.runLoop = rl
            let stillRunning = self.running
            self.stateLock.unlock()

            if stillRunning {
                IOHIDDeviceScheduleWithRunLoop(hid, rl, CFRunLoopMode.defaultMode.rawValue)
                while self.isRunning {
                    CFRunLoopRunInMode(.defaultMode, 0.2, true)
                }
                IOHIDDeviceUnscheduleFromRunLoop(hid, rl, CFRunLoopMode.defaultMode.rawValue)
            }
            IOHIDDeviceClose(hid, IOOptionBits(kIOHIDOptionsTypeNone))

            self.stateLock.lock()
            self.runLoop = nil
            self.stateLock.unlock()
        }
        thread.name = "com.macseismograph.imu"
        thread.stackSize = 512 * 1024

        stateLock.lock()
        readerThread = thread
        stateLock.unlock()

        thread.start()
        appLog("AccelerometerReader started (~805 Hz Apple SPU HID stream)")
        return true
    }

    func stop() {
        stateLock.lock()
        guard running else {
            stateLock.unlock()
            return
        }
        running = false
        let rl = runLoop
        readerThread = nil
        device = nil
        stateLock.unlock()

        if let rl {
            CFRunLoopStop(rl)
        }
    }

    deinit {
        stop()
        if let buf = reportBuf {
            buf.deallocate()
            reportBuf = nil
        }
    }

    private var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func locateAccelerometerService() -> io_service_t? {
        guard let matching = IOServiceMatching("AppleSPUHIDDevice") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { return nil }

            var unmanagedProps: Unmanaged<CFMutableDictionary>?
            let kr = IORegistryEntryCreateCFProperties(entry, &unmanagedProps, kCFAllocatorDefault, 0)
            if kr == KERN_SUCCESS, let props = unmanagedProps?.takeRetainedValue() as? [String: Any] {
                let page = props["PrimaryUsagePage"] as? Int ?? 0
                let usage = props["PrimaryUsage"] as? Int ?? 0
                if page == Self.vendorUsagePage && usage == Self.accelerometerUsage {
                    return entry
                }
            }
            IOObjectRelease(entry)
        }
    }

    private func configureSPUDrivers() {
        guard let matching = IOServiceMatching("AppleSPUHIDDriver") else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        let settings: [(String, Int32)] = [
            ("SensorPropertyReportingState", 1),
            ("SensorPropertyPowerState", 1),
            ("ReportInterval", 1000),
        ]

        while true {
            let driver = IOIteratorNext(iterator)
            if driver == 0 { break }
            for (key, value) in settings {
                var raw = value
                if let cfNum = CFNumberCreate(kCFAllocatorDefault, .sInt32Type, &raw) {
                    IORegistryEntrySetCFProperty(driver, key as CFString, cfNum)
                }
            }
            IOObjectRelease(driver)
        }
    }

    private func processInputReport(bytes: UnsafePointer<UInt8>, count: Int) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let view = UnsafeBufferPointer(start: bytes, count: count)

        if let sample = decodeQ16Report(view) ?? decodeInt16Fallback(view) {
            if !loggedFirstSample {
                loggedFirstSample = true
                let mag = hypot(hypot(sample.x, sample.y), sample.z)
                appLog(String(format: "Accelerometer streaming OK (initial |a| = %.4f g)", mag))
            }
            onSample?(timestamp, sample.x, sample.y, sample.z)
        }
    }

    private func decodeQ16Report(_ view: UnsafeBufferPointer<UInt8>) -> (x: Double, y: Double, z: Double)? {
        guard view.count >= 18 else { return nil }
        let gx = Double(readLEInt32(view, at: 6)) / Self.q16Divisor
        let gy = Double(readLEInt32(view, at: 10)) / Self.q16Divisor
        let gz = Double(readLEInt32(view, at: 14)) / Self.q16Divisor
        let mag = hypot(hypot(gx, gy), gz)
        guard mag > 0.2 && mag < 25.0 else { return nil }
        return (gx, gy, gz)
    }

    private func decodeInt16Fallback(_ view: UnsafeBufferPointer<UInt8>) -> (x: Double, y: Double, z: Double)? {
        guard view.count >= 6 else { return nil }
        let maxOffset = min(4, view.count - 5)
        for off in 0..<maxOffset {
            let gx = Double(readLEInt16(view, at: off)) / Self.int16Divisor
            let gy = Double(readLEInt16(view, at: off + 2)) / Self.int16Divisor
            let gz = Double(readLEInt16(view, at: off + 4)) / Self.int16Divisor
            let mag = hypot(hypot(gx, gy), gz)
            if mag > 0.2 && mag < 25.0 {
                return (gx, gy, gz)
            }
        }
        return nil
    }

    private func readLEInt32(_ buf: UnsafeBufferPointer<UInt8>, at offset: Int) -> Int32 {
        let b0 = UInt32(buf[offset])
        let b1 = UInt32(buf[offset + 1]) << 8
        let b2 = UInt32(buf[offset + 2]) << 16
        let b3 = UInt32(buf[offset + 3]) << 24
        return Int32(bitPattern: b0 | b1 | b2 | b3)
    }

    private func readLEInt16(_ buf: UnsafeBufferPointer<UInt8>, at offset: Int) -> Int16 {
        let lo = UInt16(buf[offset])
        let hi = UInt16(buf[offset + 1]) << 8
        return Int16(bitPattern: lo | hi)
    }
}
