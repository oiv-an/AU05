// Standalone probe for the AU05 vendor HID channel WITHOUT the Ulanzi SDK and WITHOUT the heartbeat.
// Protocol (TEA-ECB over report 0x55 on usage page 0xFFFC) documented by MrCroxx/olanzi (MIT).
// Build: swiftc -O probes/vibekey_probe.swift -o /tmp/vibekey_probe
// Usage: /tmp/vibekey_probe read            — online, battery, standby/sleep time, standby + charging status
//        /tmp/vibekey_probe raw 01 01 2c 01 — send one plaintext frame (hex bytes), print replies
import Foundation
import IOKit.hid

// MARK: TEA (32 rounds, ECB, little-endian words)

let teaKey: [UInt32] = {
    let k: [UInt8] = [0xca, 0xba, 0xa5, 0xca, 0x6d, 0x8a, 0x2a, 0xbc, 0xba, 0x9e, 0x5a, 0xca, 0xca, 0x8b, 0xb8, 0x9b]
    return (0..<4).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(k[i * 4 + $1]) << (8 * UInt32($1)) } }
}()
let delta: UInt32 = 0x9E37_79B9

func word(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}
func put(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
    for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
}

func teaEncrypt(_ data: [UInt8]) -> [UInt8] {
    var b = data
    let k = teaKey
    for blk in 0..<(b.count / 8) {
        var v0 = word(b, blk * 8), v1 = word(b, blk * 8 + 4), s: UInt32 = 0
        for _ in 0..<32 {
            s = s &+ delta
            v0 = v0 &+ (((v1 << 4) &+ k[0]) ^ (v1 &+ s) ^ ((v1 >> 5) &+ k[1]))
            v1 = v1 &+ (((v0 << 4) &+ k[2]) ^ (v0 &+ s) ^ ((v0 >> 5) &+ k[3]))
        }
        put(&b, blk * 8, v0); put(&b, blk * 8 + 4, v1)
    }
    return b
}

func teaDecrypt(_ data: [UInt8]) -> [UInt8] {
    var b = data
    let k = teaKey
    for blk in 0..<(b.count / 8) {
        var v0 = word(b, blk * 8), v1 = word(b, blk * 8 + 4), s: UInt32 = delta &* 32
        for _ in 0..<32 {
            v1 = v1 &- (((v0 << 4) &+ k[2]) ^ (v0 &+ s) ^ ((v0 >> 5) &+ k[3]))
            v0 = v0 &- (((v1 << 4) &+ k[0]) ^ (v1 &+ s) ^ ((v1 >> 5) &+ k[1]))
            s = s &- delta
        }
        put(&b, blk * 8, v0); put(&b, blk * 8 + 4, v1)
    }
    return b
}

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

// Self-test from the protocol doc.
precondition(hex(teaEncrypt([UInt8](repeating: 0, count: 8))) == "38 90 c4 99 a3 60 aa ad", "TEA self-test failed")

// MARK: device

let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: 0xFFF1, kIOHIDProductIDKey: 0x00DD,
                                    kIOHIDPrimaryUsagePageKey: 0xFFFC] as CFDictionary)
guard let set = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>, let dev = set.first else {
    print("vendor interface not found"); exit(1)
}
let rc = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
guard rc == kIOReturnSuccess else { print(String(format: "IOHIDDeviceOpen failed 0x%08X", rc)); exit(1) }

let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)
IOHIDDeviceRegisterInputReportCallback(dev, buf, 128, { _, _, _, _, reportID, report, length in
    var bytes = (0..<length).map { report[$0] }
    if bytes.count == 64 && bytes.first == 0x55 { bytes.removeFirst() }  // strip report ID if present
    let n = min(56, bytes.count / 8 * 8)
    let pt = teaDecrypt(Array(bytes[0..<n]))
    if pt.count >= 4 && pt[0] == 0x0B && (pt[1] & 0x0F) == 0x0B && pt[2] == 0x7B { return }  // device heartbeat notice
    print("RX id=0x\(String(reportID, radix: 16)) len=\(length) pt: \(hex(Array(pt.prefix(24))))")
}, nil)
IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

func send(_ frame: [UInt8]) {
    let pt = Array((frame + [UInt8](repeating: 0, count: 64)).prefix(64))
    var wire: [UInt8] = [0x55] + Array(teaEncrypt(pt).prefix(63))
    let r = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x55, &wire, wire.count)
    print("TX \(hex(frame)) -> \(r == kIOReturnSuccess ? "ok" : String(format: "0x%08X", r))")
}

let args = Array(CommandLine.arguments.dropFirst())
var frames: [[UInt8]] = []
if args.first == "raw" {
    frames = [args.dropFirst().compactMap { UInt8($0, radix: 16) }]
} else {
    frames = [
        [0x06, 0x03, 0x0A, 0x01],  // online status (dongle)
        [0x01, 0x01, 0x02, 0x01],  // battery
        [0x01, 0x01, 0x2C, 0x01],  // standby time
        [0x01, 0x01, 0x42, 0x01],  // sleep time
        [0x01, 0x01, 0x0D, 0x01],  // standby status
        [0x06, 0x08, 0x02, 0x01],  // charging status (dongle?)
        [0x01, 0x08, 0x02, 0x01],  // charging status (device?)
    ]
}
for (i, f) in frames.enumerated() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 + Double(i) * 0.25) { send(f) }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 + Double(frames.count) * 0.25 + 1.5) {
    IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)); exit(0)
}
CFRunLoopRun()
