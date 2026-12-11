// Wrapper over the Ulanzi/Kehwin vendor SDK (Ulanzi_Studio.dylib, plain C API, loaded via dlopen).
// Gives battery level and indicator-light control for AU05. All requests are async:
// the device answers with JSON through the message callback (see AI_INSTRUCTIONS.md).
import Foundation

struct LightSlot {
    var index: Int
    var workType: Int          // observed: 1 and 2 (meaning confirmed by experiments in the menu)
    var workTime: Int
    var breatheLevel: Int
    var breatheBrightness: Int
    var alwaysOnBrightness: Int
}

struct LightParams {
    var currentMode = -1
    var allOnBrightness = -1
    var slots: [LightSlot] = []
}

struct BatteryInfo {
    var percent = -1
    var voltage = 0
    var charging = false
    var full = false
    var low = false
}

final class VendorSDK {
    static let shared = VendorSDK()

    var onBattery: (BatteryInfo) -> Void = { _ in }
    var onLight: (LightParams) -> Void = { _ in }
    var onConnection: (Bool) -> Void = { _ in }
    var onMessage: (String, [String: Any]) -> Void = { _, _ in }
    /// Control events delivered through the SDK (index, status). With the SDK connected the firmware
    /// stops sending the knob as a HID wheel and reports it here instead: index 4/5 = rotation steps.
    var onKey: (Int, Int) -> Void = { _, _ in }

    private(set) var deviceId: String?
    private(set) var loaded = false
    private(set) var battery = BatteryInfo()
    private(set) var light = LightParams()
    /// Device power timers in seconds (factory: standby 300, sleep 3600). -1 = unknown.
    private(set) var standbyTime = -1
    private(set) var sleepTime = -1
    var onPower: () -> Void = {}
    /// Device reports its own standby state: true = asleep (lights off, no SDK replies).
    private(set) var asleep = false
    var onSleepState: (Bool) -> Void = { _ in }
    private var handle: UnsafeMutableRawPointer?

    private typealias InitFn = @convention(c) (UnsafePointer<CChar>, Bool) -> Void
    private typealias ConnCb = @convention(c) (UnsafePointer<CChar>?, Int32) -> Void
    private typealias DiscCb = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias MsgCb = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void
    private typealias RegConn = @convention(c) (ConnCb) -> Void
    private typealias RegDisc = @convention(c) (DiscCb) -> Void
    private typealias RegMsg = @convention(c) (MsgCb) -> Void
    private typealias Get = @convention(c) (UnsafePointer<CChar>) -> Bool
    private typealias Set1 = @convention(c) (UnsafePointer<CChar>, Int32) -> Bool
    private typealias Set2 = @convention(c) (UnsafePointer<CChar>, Int32, Int32) -> Bool

    /// The SDK is proprietary (Ulanzi), so it is NOT shipped with our app. On first run we copy it from an
    /// installed Ulanzi Studio into Application Support; afterwards Ulanzi Studio can be removed.
    /// Loading a foreign-team dylib needs the `com.apple.security.cs.disable-library-validation` entitlement.
    static let ulanziPath = "/Applications/Ulanzi Studio.app/Contents/Frameworks/Ulanzi_Studio.dylib"
    static let localPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AU05/Ulanzi_Studio.dylib").path

    private func ensureLocalCopy() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.ulanziPath) else { return }
        // Refresh the copy when Ulanzi Studio ships a different build.
        let src = (try? fm.attributesOfItem(atPath: Self.ulanziPath)[.size] as? Int) ?? -1
        let dst = (try? fm.attributesOfItem(atPath: Self.localPath)[.size] as? Int) ?? -2
        guard src != dst else { return }
        do {
            try fm.createDirectory(atPath: (Self.localPath as NSString).deletingLastPathComponent,
                                   withIntermediateDirectories: true)
            try? fm.removeItem(atPath: Self.localPath)
            try fm.copyItem(atPath: Self.ulanziPath, toPath: Self.localPath)
            Log.shared.write("sdk copied from Ulanzi Studio to \(Self.localPath)")
        } catch {
            Log.shared.write("sdk copy failed: \(error)")
        }
    }

    func start() {
        ensureLocalCopy()
        for p in [Self.localPath, Self.ulanziPath] where FileManager.default.fileExists(atPath: p) {
            if let h = dlopen(p, RTLD_NOW) { handle = h; Log.shared.write("sdk loaded: \(p)"); break }
            Log.shared.write("sdk dlopen failed \(p): \(String(cString: dlerror()))")
        }
        guard handle != nil,
              let regConn = fn("registerDeviceConnectedCallbackListener", RegConn.self),
              let regDisc = fn("registerDeviceDisconnectedCallbackListener", RegDisc.self),
              let regMsg = fn("registerDeviceMessageCallbackListener", RegMsg.self),
              let initFn = fn("sdkInit", InitFn.self) else {
            Log.shared.write("sdk not available")
            return
        }
        regConn { id, mode in
            let s = id.map { String(cString: $0) }
            DispatchQueue.main.async { VendorSDK.shared.connected(s, Int(mode)) }
        }
        regDisc { id in
            let s = id.map { String(cString: $0) }
            DispatchQueue.main.async { VendorSDK.shared.disconnected(s) }
        }
        regMsg { id, msg in
            guard let msg else { return }
            let data = Data(String(cString: msg).utf8)
            let s = id.map { String(cString: $0) }
            DispatchQueue.main.async { VendorSDK.shared.message(s, data) }
        }
        // Same custom code Ulanzi Studio passes; second arg is the vendor debug flag.
        initFn("BF1C7D81", false)
        loaded = true
        // Battery is also pushed by the device; poll as a safety net.
        Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in VendorSDK.shared.refreshBattery() }
    }

    // MARK: requests

    func refreshBattery() { get("getDeviceBattery") }
    func refreshLight() { get("getDeviceIndicatorLightAllParams") }
    func refreshPower() {
        get("getDeviceStandbyTime")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.get("getDeviceSleepTime") }
    }
    func setStandbyTime(_ s: Int) { set1("setDeviceStandbyTime", s); powerRefreshSoon() }
    func setSleepTime(_ s: Int) { set1("setDeviceSleepTime", s); powerRefreshSoon() }
    /// Per-slot `workTime` — how long the indicator stays lit (unit to be confirmed on device).
    func setSlotWorkTime(_ slot: Int, _ v: Int) { set2("setDeviceIndicatorLightWorkModeTime", slot, v); refreshLightSoon() }

    private func powerRefreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refreshPower() }
    }

    func setCurrentMode(_ m: Int) { set1("setDeviceIndicatorLightCurrentMode", m); refreshLightSoon() }
    func setAllOnBrightness(_ v: Int) { set1("setDeviceIndicatorLightAllOnModeBrightnessLevel", v); refreshLightSoon() }
    func setSlotType(_ slot: Int, _ t: Int) { set2("setDeviceIndicatorLightWorkModeType", slot, t); refreshLightSoon() }
    func setSlotBreatheLevel(_ slot: Int, _ v: Int) { set2("setDeviceIndicatorLightWorkModeBreatheLevel", slot, v); refreshLightSoon() }
    func setSlotBrightness(_ slot: Int, _ v: Int) {
        set2("setDeviceIndicatorLightWorkModeAlwaysOnBrightnessLevel", slot, v)
        set2("setDeviceIndicatorLightWorkModeBreatheBrightnessLevel", slot, v)
        refreshLightSoon()
    }

    // MARK: internals

    private func fn<T>(_ name: String, _: T.Type) -> T? {
        guard let h = handle, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    private func get(_ name: String) {
        guard let id = deviceId, let f = fn(name, Get.self) else { return }
        _ = f(id)
    }

    private func set1(_ name: String, _ a: Int) {
        guard let id = deviceId, let f = fn(name, Set1.self) else { return }
        Log.shared.write("sdk \(name)(\(a)) -> \(f(id, Int32(a)))")
    }

    private func set2(_ name: String, _ a: Int, _ b: Int) {
        guard let id = deviceId, let f = fn(name, Set2.self) else { return }
        Log.shared.write("sdk \(name)(\(a),\(b)) -> \(f(id, Int32(a), Int32(b)))")
    }

    private var lightRefresh: DispatchWorkItem?
    private func refreshLightSoon() {
        lightRefresh?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.refreshLight() }
        lightRefresh = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func connected(_ id: String?, _ mode: Int) {
        Log.shared.write("sdk connected id=\(id ?? "nil") mode=\(mode)")
        deviceId = id
        onConnection(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refreshBattery()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.refreshLight() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self?.refreshPower() }
        }
    }

    private func disconnected(_ id: String?) {
        Log.shared.write("sdk disconnected id=\(id ?? "nil")")
        if id == deviceId { deviceId = nil; onConnection(false) }
    }

    private func message(_ id: String?, _ data: Data) {
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = j["type"] as? String else { return }
        func i(_ k: String, _ d: [String: Any] = j) -> Int { (d[k] as? NSNumber)?.intValue ?? -1 }
        switch type {
        case "deviceBattery":
            let old = battery
            battery = BatteryInfo(percent: i("battery"), voltage: i("voltage"), charging: i("charging") == 1,
                                  full: i("chargeFull") == 1, low: i("lowbat") == 1)
            // Device pushes battery every few seconds: log only percent/charging changes.
            if old.percent != battery.percent || old.charging != battery.charging {
                Log.shared.write("sdk battery \(battery.percent)% \(battery.voltage)mV charging=\(battery.charging)")
            }
            onBattery(battery)
        case "deviceIndicatorLightAllParams":
            var p = LightParams(currentMode: i("currentMode"), allOnBrightness: i("allOnModeBrightnessLevel"))
            for s in (j["workModeDatas"] as? [[String: Any]]) ?? [] {
                p.slots.append(LightSlot(index: i("index", s), workType: i("workType", s), workTime: i("workTime", s),
                                         breatheLevel: i("breatheLevel", s),
                                         breatheBrightness: i("breatheBrightnessLevel", s),
                                         alwaysOnBrightness: i("alwaysOnBrightnessLevel", s)))
            }
            p.slots.sort { $0.index < $1.index }
            light = p
            Log.shared.write("sdk light mode=\(p.currentMode) allOn=\(p.allOnBrightness) slots=\(p.slots.map { "\($0.index):t\($0.workType)/b\($0.breatheLevel)/l\($0.alwaysOnBrightness)" })")
            onLight(p)
        case "deviceIndicatorLightCurrentMode":
            light.currentMode = i("mode")
            onLight(light)
        case "deviceStandbyTime":
            standbyTime = i("time")
            Log.shared.write("sdk standby=\(standbyTime)s")
            onPower()
        case "deviceSleepTime":
            sleepTime = i("time")
            Log.shared.write("sdk sleep=\(sleepTime)s")
            onPower()
        case "deviceStandbyStatus":
            asleep = i("status") == 1
            Log.shared.write("sdk standbyStatus asleep=\(asleep)")
            onSleepState(asleep)
        case "deviceKeyEvent":
            onKey(i("index"), i("status"))
        default:
            // Unknown messages logged to find knob/key events delivered through the SDK.
            Log.shared.write("sdk msg \(String(data: data, encoding: .utf8)?.replacingOccurrences(of: "\n", with: " ") ?? "")")
            onMessage(type, j)
        }
    }
}
