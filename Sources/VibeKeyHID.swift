// Own driver for the AU05 vendor HID channel (usage page 0xFFFC, report 0x55, TEA-encrypted frames).
// Replaces the Ulanzi SDK: the SDK sent a heartbeat that moved all key presses into the vendor channel,
// so macOS stopped receiving K1/K2/K3. We NEVER send the heartbeat (06 01 23 …): keys stay native HID.
// Only read/write configuration requests are sent. Protocol facts credit: MrCroxx/olanzi docs.
import Foundation
import IOKit.hid

struct BatteryInfo {
    var percent = -1
    var voltage = 0
    var charging = false
}

enum TEA {
    static let key: [UInt32] = {
        let k: [UInt8] = [0xca, 0xba, 0xa5, 0xca, 0x6d, 0x8a, 0x2a, 0xbc, 0xba, 0x9e, 0x5a, 0xca, 0xca, 0x8b, 0xb8, 0x9b]
        return (0..<4).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(k[i * 4 + $1]) << (8 * UInt32($1)) } }
    }()
    static let delta: UInt32 = 0x9E37_79B9

    private static func word(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private static func put(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
    }

    static func encrypt(_ data: [UInt8]) -> [UInt8] {
        var b = data
        for blk in 0..<(b.count / 8) {
            var v0 = word(b, blk * 8), v1 = word(b, blk * 8 + 4), s: UInt32 = 0
            for _ in 0..<32 {
                s = s &+ delta
                v0 = v0 &+ (((v1 << 4) &+ key[0]) ^ (v1 &+ s) ^ ((v1 >> 5) &+ key[1]))
                v1 = v1 &+ (((v0 << 4) &+ key[2]) ^ (v0 &+ s) ^ ((v0 >> 5) &+ key[3]))
            }
            put(&b, blk * 8, v0); put(&b, blk * 8 + 4, v1)
        }
        return b
    }

    static func decrypt(_ data: [UInt8]) -> [UInt8] {
        var b = data
        for blk in 0..<(b.count / 8) {
            var v0 = word(b, blk * 8), v1 = word(b, blk * 8 + 4), s: UInt32 = delta &* 32
            for _ in 0..<32 {
                v1 = v1 &- (((v0 << 4) &+ key[2]) ^ (v0 &+ s) ^ ((v0 >> 5) &+ key[3]))
                v0 = v0 &- (((v1 << 4) &+ key[0]) ^ (v1 &+ s) ^ ((v1 >> 5) &+ key[1]))
                s = s &- delta
            }
            put(&b, blk * 8, v0); put(&b, blk * 8 + 4, v1)
        }
        return b
    }
}

final class VibeKey {
    static let shared = VibeKey()

    /// Called on the main thread after any device state change.
    var onChange: () -> Void = {}

    private(set) var available = false   // vendor interface opened
    private(set) var online = false      // remote reachable over the radio (dongle reply)
    private(set) var battery = BatteryInfo()
    private(set) var standbyTime = -1    // seconds, lights off
    private(set) var sleepTime = -1      // seconds, deep sleep
    private(set) var asleep = false

    private let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var dev: IOHIDDevice?
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)
    private var timer: Timer?

    func start() {
        IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID,
                                            kIOHIDPrimaryUsagePageKey: 0xFFFC] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { _, _, _, device in
            VibeKey.shared.attach(device)
        }, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { _, _, _, device in
            VibeKey.shared.detach(device)
        }, nil)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        // Do not IOHIDManagerOpen: matching callbacks fire without it; each device is opened individually.
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in VibeKey.shared.refresh() }
    }

    private func attach(_ device: IOHIDDevice) {
        let rc = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard rc == kIOReturnSuccess else {
            Log.shared.write(String(format: "vibekey open failed 0x%08X", rc))
            return
        }
        dev = device
        available = true
        IOHIDDeviceRegisterInputReportCallback(device, buf, 128, { _, _, _, _, _, report, length in
            let bytes = (0..<length).map { report[$0] }
            VibeKey.shared.received(bytes)
        }, nil)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        Log.shared.write("vibekey vendor channel opened")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
        onChange()
    }

    private func detach(_ device: IOHIDDevice) {
        guard device == dev else { return }
        dev = nil
        available = false
        online = false
        Log.shared.write("vibekey vendor channel removed")
        onChange()
    }

    // MARK: requests

    /// Read state: online (dongle), battery, timers, standby status. Read-only, does not affect keys.
    func refresh() {
        let frames: [[UInt8]] = [
            [0x06, 0x03, 0x0A, 0x01],  // online status
            [0x01, 0x01, 0x02, 0x01],  // battery
            [0x01, 0x01, 0x2C, 0x01],  // standby time
            [0x01, 0x01, 0x42, 0x01],  // sleep time
            [0x01, 0x01, 0x0D, 0x01],  // standby status
        ]
        for (i, f) in frames.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.25) { self.send(f) }
        }
    }

    func setStandbyTime(_ s: Int) { writeTime(0x2C, s) }
    func setSleepTime(_ s: Int) { writeTime(0x42, s) }

    private func writeTime(_ op: UInt8, _ s: Int) {
        let v = UInt16(clamping: s)
        send([0x01, 0x01, op, 0x04, UInt8(v & 0xFF), UInt8(v >> 8)])
        Log.shared.write("vibekey set op=0x\(String(op, radix: 16)) \(v)s")
    }

    private func send(_ frame: [UInt8]) {
        guard let dev else { return }
        let pt = Array((frame + [UInt8](repeating: 0, count: 64)).prefix(64))
        // 64-byte plaintext encrypted as 8 blocks; only 63 bytes fit after the report ID.
        var wire: [UInt8] = [0x55] + Array(TEA.encrypt(pt).prefix(63))
        let rc = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x55, &wire, wire.count)
        if rc != kIOReturnSuccess { Log.shared.write(String(format: "vibekey send failed 0x%08X", rc)) }
    }

    // MARK: replies

    private func received(_ raw: [UInt8]) {
        var bytes = raw
        if bytes.count == 64 && bytes.first == 0x55 { bytes.removeFirst() }
        let n = min(56, bytes.count / 8 * 8)  // the 8th block is truncated on the wire
        guard n >= 16 else { return }
        let p = TEA.decrypt(Array(bytes[0..<n]))
        func u16(_ o: Int) -> Int { Int(p[o]) | Int(p[o + 1]) << 8 }

        switch (p[0], p[1], p[2], p[3] & 0xF0) {
        case (0x06, 0x03, 0x0A, 0x10):
            online = p[4] == 1
            Log.shared.write("vibekey online=\(online)")
        case (0x81, 0x01, 0x02, 0x10):
            let old = battery
            battery = BatteryInfo(percent: u16(6), voltage: u16(4), charging: p[10] == 1)
            online = true
            if old.percent != battery.percent || old.charging != battery.charging {
                Log.shared.write("vibekey battery \(battery.percent)% \(battery.voltage)mV charging=\(battery.charging)")
            }
        case (0x81, 0x01, 0x2C, 0x10):
            standbyTime = u16(4)
            Log.shared.write("vibekey standby=\(standbyTime)s\(p[3] == 0x14 ? " (write ack)" : "")")
        case (0x81, 0x01, 0x42, 0x10):
            sleepTime = u16(4)
            Log.shared.write("vibekey sleep=\(sleepTime)s\(p[3] == 0x14 ? " (write ack)" : "")")
        case (0x81, 0x01, 0x0D, 0x10):
            asleep = p[4] == 1
        default:
            return
        }
        onChange()
    }
}
