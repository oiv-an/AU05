// Probe: load Ulanzi's vendor SDK (Kehwin) dylib and query battery / LED params of AU05.
// Run: swiftc -O probes/sdk_probe.swift -o /tmp/au05_sdk_probe && /tmp/au05_sdk_probe [cmd...]
import Foundation

let path = "/Applications/Ulanzi Studio.app/Contents/Frameworks/Ulanzi_Studio.dylib"
guard let h = dlopen(path, RTLD_NOW) else { print("dlopen failed: \(String(cString: dlerror()))"); exit(1) }

func sym<T>(_ name: String, _: T.Type) -> T {
    guard let p = dlsym(h, name) else { fatalError("no symbol \(name)") }
    return unsafeBitCast(p, to: T.self)
}

typealias InitFn = @convention(c) (UnsafePointer<CChar>, Bool) -> Void
typealias ConnCb = @convention(c) (UnsafePointer<CChar>?, Int32) -> Void
typealias DiscCb = @convention(c) (UnsafePointer<CChar>?) -> Void
typealias MsgCb = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void
typealias RegConn = @convention(c) (ConnCb) -> Void
typealias RegDisc = @convention(c) (DiscCb) -> Void
typealias RegMsg = @convention(c) (MsgCb) -> Void
typealias Get = @convention(c) (UnsafePointer<CChar>) -> Bool
typealias Set1 = @convention(c) (UnsafePointer<CChar>, Int32) -> Bool
typealias Set2 = @convention(c) (UnsafePointer<CChar>, Int32, Int32) -> Bool

var deviceId: String?

sym("registerDeviceConnectedCallbackListener", RegConn.self)({ id, mode in
    let s = id.map { String(cString: $0) } ?? "nil"
    print("CONNECTED id=\(s) mode=\(mode)")
    deviceId = s
})
sym("registerDeviceDisconnectedCallbackListener", RegDisc.self)({ id in
    print("DISCONNECTED id=\(id.map { String(cString: $0) } ?? "nil")")
})
sym("registerDeviceMessageCallbackListener", RegMsg.self)({ id, msg in
    print("MSG id=\(id.map { String(cString: $0) } ?? "nil") \(msg.map { String(cString: $0) } ?? "nil")")
})
sym("sdkInit", InitFn.self)("BF1C7D81", true)

let args = Array(CommandLine.arguments.dropFirst())

DispatchQueue.global().async {
    for _ in 0..<50 where deviceId == nil { usleep(100_000) }
    guard let id = deviceId else { print("no device"); exit(2) }
    func get(_ n: String) { print("call \(n) ->", sym(n, Get.self)(id)); usleep(400_000) }
    get("getDeviceName"); get("getDeviceVersion"); get("getDongleVersion")
    get("getDeviceBattery"); get("getDeviceChargingStatus")
    get("getDeviceIndicatorLightAllParams")
    get("getDeviceSupportLedEffect"); get("getDeviceLedEffect")
    // Optional getter: sdk_probe getXxx ; setter: sdk_probe <fn> <a> [b]
    if args.count == 1 { get(args[0]) }
    if args.count >= 2 {
        let a = Int32(args[1])!
        if args.count >= 3 {
            print("call \(args[0])(\(a),\(args[2])) ->", sym(args[0], Set2.self)(id, a, Int32(args[2])!))
        } else {
            print("call \(args[0])(\(a)) ->", sym(args[0], Set1.self)(id, a))
        }
        usleep(500_000)
        get("getDeviceIndicatorLightAllParams")
    }
    sleep(2)
    exit(0)
}
RunLoop.main.run(until: Date().addingTimeInterval(20))
