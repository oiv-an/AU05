// AU05 — menu-bar companion for Ulanzi Vibe Key AU05 (USB dongle vendor 0xFFF1 / product 0x00DD).
// v1: shows which control was pressed in the menu bar and logs raw HID reports.
// The device already works as a plain HID keyboard without Ulanzi Studio:
//   K1 (mic) = LCtrl+LCmd held while pressed, K2 = Return, K3 = Esc,
//   knob rotate = wheel (-1 right / +1 left), knob press = vendor report id 0x55 (64 bytes, page 0xFFFC).
//   Unknown keyboard usage 0x01 (ErrorRollOver) also arrives with down/up — shown as "Key 0x01" to identify.
import AppKit
import IOKit.hid
import ServiceManagement

let vendorID = 0xFFF1
let productID = 0x00DD
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/AU05/events.log")

// MARK: - Log

final class Log {
    static let shared = Log()
    private let fh: FileHandle?
    private let df: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    init() {
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        fh = try? FileHandle(forWritingTo: logURL)
        fh?.seekToEndOfFile()
    }

    func write(_ s: String) {
        let line = "\(df.string(from: Date())) \(s)\n"
        fh?.write(line.data(using: .utf8)!)
    }
}

// MARK: - Controls

enum Control: String {
    case k1 = "K1 🎙"
    case k2 = "K2 ✓"
    case k3 = "K3 ✕"
    case knobRight = "Knob ↻"
    case knobLeft = "Knob ↺"
    case knobPress = "Knob ●"
    case key01 = "Key 0x01"
}

// MARK: - HID watcher

final class AU05Watcher {
    var onEvent: (Control, Bool) -> Void = { _, _ in }  // control, isDown
    var onConnection: (Bool) -> Void = { _ in }

    private let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var ctrlDown = false
    private var cmdDown = false
    private var k1Down = false
    private var reportBuffers: [UnsafeMutablePointer<UInt8>] = []
    private var devices = 0

    func start() {
        IOHIDManagerSetDeviceMatching(
            mgr, [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID] as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { ctx, _, _, device in
            let me = Unmanaged<AU05Watcher>.fromOpaque(ctx!).takeUnretainedValue()
            me.attach(device)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { ctx, _, _, _ in
            let me = Unmanaged<AU05Watcher>.fromOpaque(ctx!).takeUnretainedValue()
            me.devices = max(0, me.devices - 1)
            Log.shared.write("device removed, interfaces left=\(me.devices)")
            if me.devices == 0 { me.onConnection(false) }
        }, ctx)
        IOHIDManagerRegisterInputValueCallback(mgr, { ctx, _, _, value in
            let me = Unmanaged<AU05Watcher>.fromOpaque(ctx!).takeUnretainedValue()
            me.handle(value)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        Log.shared.write("IOHIDManagerOpen=\(r)")
    }

    private func attach(_ device: IOHIDDevice) {
        devices += 1
        let page = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        let usage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
        let size = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 64
        Log.shared.write("device attached: page=0x\(String(page, radix: 16)) usage=0x\(String(usage, radix: 16)) maxInput=\(size)")
        onConnection(true)

        // Raw reports: needed to decode vendor-page events (knob press etc.).
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: max(size, 64))
        reportBuffers.append(buf)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buf, max(size, 64), { ctx, _, _, _, reportID, report, length in
            let me = Unmanaged<AU05Watcher>.fromOpaque(ctx!).takeUnretainedValue()
            let bytes = (0..<length).map { String(format: "%02x", report[$0]) }.joined(separator: " ")
            if reportID != 0x55 { Log.shared.write("RAW id=\(reportID) len=\(length) \(bytes)") }
            me.handleRaw(reportID: reportID, report: report, length: length)
        }, ctx)
    }

    private func handle(_ value: IOHIDValue) {
        let el = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(el)
        let usage = IOHIDElementGetUsage(el)
        let v = IOHIDValueGetIntegerValue(value)

        switch (page, usage) {
        case (0x07, 0xE0): ctrlDown = v != 0; updateK1()
        case (0x07, 0xE3): cmdDown = v != 0; updateK1()
        case (0x07, 0x28): onEvent(.k2, v != 0)
        case (0x07, 0x29): onEvent(.k3, v != 0)
        case (0x07, 0x01): onEvent(.key01, v != 0)
        case (0x01, 0x38) where v != 0:
            onEvent(v < 0 ? .knobRight : .knobLeft, true)
        default: break
        }
    }

    private func updateK1() {
        let down = ctrlDown && cmdDown
        if down != k1Down {
            k1Down = down
            onEvent(.k1, down)
        }
    }

    /// Report id 0x55 is the vendor SDK's encrypted channel: since v0.3.0 the SDK polls the device and
    /// replies arrive here every ~1 s, so 0x55 is NOT a knob press. Knob press comes via SDK message (see log).
    /// Old note: the dongle sends a 64-byte vendor report with id 0x55
    /// (payload looks scrambled, differs every time). Measured: it appears only on knob press.
    private func handleRaw(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: Int) {
        _ = (reportID, report, length)
    }
}

// MARK: - Menu bar app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let watcher = AU05Watcher()
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "AU05: waiting…", action: nil, keyEquivalent: "")
    private var history: [String] = []
    private var resetWork: DispatchWorkItem?
    private var connected = false
    private let tf: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private let sdk = VendorSDK.shared
    private var breatheOnTalk: Bool {
        get { UserDefaults.standard.bool(forKey: "breatheOnTalk") }
        set { UserDefaults.standard.set(newValue, forKey: "breatheOnTalk") }
    }
    private var savedSlotTypes: [Int: Int] = [:]  // slot types before K1 press, restored on release

    /// Idle menu-bar text next to the icon: battery percent (⚡ while charging, ⚠︎ when low).
    private var baseTitle: String {
        if !connected { return "" }
        let b = sdk.battery
        guard b.percent >= 0 else { return "" }
        if sdk.asleep { return "💤\(b.percent)%" }
        if b.charging { return "⚡\(b.percent)%" }
        if b.low || b.percent <= 20 { return "⚠︎\(b.percent)%" }
        return "\(b.percent)%"
    }

    /// Ivan (2026-12-10): «если провод подключён, то микрофон не должен засыпать».
    /// While charging we push long standby/sleep timers; on unplug the user's timers are restored.
    private var stayAwakeOnUSB: Bool {
        get { UserDefaults.standard.object(forKey: "stayAwakeOnUSB") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "stayAwakeOnUSB") }
    }
    /// User-chosen timers (seconds), what the device gets on battery.
    private var userStandby: Int {
        get { UserDefaults.standard.object(forKey: "userStandby") as? Int ?? 60 }
        set { UserDefaults.standard.set(newValue, forKey: "userStandby") }
    }
    private var userSleep: Int {
        get { UserDefaults.standard.object(forKey: "userSleep") as? Int ?? 3600 }
        set { UserDefaults.standard.set(newValue, forKey: "userSleep") }
    }
    static let chargingStandby = 65535  // device max (uint16 seconds ≈ 18 h)
    private var appliedCharging: Bool?

    private func applyPowerPolicy() {
        guard sdk.deviceId != nil, sdk.battery.percent >= 0 else { return }
        let charging = sdk.battery.charging && stayAwakeOnUSB
        guard appliedCharging != charging else { return }
        appliedCharging = charging
        if charging {
            sdk.setStandbyTime(Self.chargingStandby)
            sdk.setSleepTime(Self.chargingStandby)
        } else {
            sdk.setStandbyTime(userStandby)
            sdk.setSleepTime(userSleep)
        }
        Log.shared.write("power policy: charging=\(charging)")
    }

    /// Ivan (2026-12-10): indicator light should be minimal. Applied once on first SDK connection.
    private func applyDefaultLightOnce() {
        let key = "minBrightnessApplied"
        guard !UserDefaults.standard.bool(forKey: key), !sdk.light.slots.isEmpty else { return }
        UserDefaults.standard.set(true, forKey: key)
        sdk.setAllOnBrightness(1)
        for s in sdk.light.slots { sdk.setSlotBrightness(s.index, 1) }
        Log.shared.write("default light: brightness 1 applied")
    }

    private var invertKnob: Bool {
        get { UserDefaults.standard.bool(forKey: "invertKnob") }
        set { UserDefaults.standard.set(newValue, forKey: "invertKnob") }
    }

    /// Knob rotation arrives via the SDK (firmware stops sending the HID wheel once the SDK is connected),
    /// so re-create the scroll ourselves. Default: index 4 = clockwise = scroll down.
    private func sdkKey(_ index: Int, _ status: Int) {
        switch index {
        case 4, 5:
            let cw = (index == 4) != invertKnob
            postScroll(cw ? -1 : 1)
            show(cw ? .knobRight : .knobLeft, true)
        default:
            Log.shared.write("sdk key index=\(index) status=\(status)")
            if status == 1 { show(.knobPress, true) }
        }
    }

    private func postScroll(_ lines: Int32) {
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                              wheel1: lines, wheel2: 0, wheel3: 0) else { return }
        e.post(tap: .cghidEventTap)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.image = Self.remoteIcon
        item.button?.imagePosition = .imageLeft
        setTitle("")
        sdk.onKey = { [weak self] i, s in self?.sdkKey(i, s) }
        // Posting scroll events needs Accessibility / "post events" access.
        if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
        Log.shared.write("post event access=\(CGPreflightPostEventAccess())")
        sdk.onBattery = { [weak self] _ in self?.applyPowerPolicy(); self?.refreshIdle() }
        sdk.onSleepState = { [weak self] _ in self?.refreshIdle() }
        sdk.onLight = { [weak self] _ in self?.applyDefaultLightOnce(); self?.rebuildHistory() }
        sdk.onPower = { [weak self] in self?.rebuildHistory() }
        sdk.onConnection = { [weak self] _ in self?.refreshIdle() }
        sdk.start()
        Updater.shared.log = { Log.shared.write($0) }
        Updater.shared.onChange = { [weak self] in self?.rebuildHistory() }
        Updater.shared.start()
        menu.addItem(statusLine)
        menu.addItem(.separator())
        rebuildHistory()
        item.menu = menu

        watcher.onConnection = { [weak self] on in
            guard let self else { return }
            self.connected = on
            self.statusLine.title = on ? "AU05: connected" : "AU05: disconnected"
            self.setTitle(self.baseTitle)
        }
        watcher.onEvent = { [weak self] c, down in self?.show(c, down) }
        // Input Monitoring permission is required to read keyboard-class HID devices.
        let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        Log.shared.write("input monitoring granted=\(granted)")
        if !granted {
            statusLine.title = "AU05: allow Input Monitoring, then restart"
            setTitle("⚠︎")
        }
        watcher.start()
        // Enable launch at login once by default; the user can turn it off in the menu.
        if !UserDefaults.standard.bool(forKey: "loginItemInitialized") {
            UserDefaults.standard.set(true, forKey: "loginItemInitialized")
            try? SMAppService.mainApp.register()
            rebuildHistory()
        } else if SMAppService.mainApp.status == .enabled {
            // Re-register so the login item points to the current bundle path (moved to /Applications in 0.4.0).
            try? SMAppService.mainApp.unregister()
            try? SMAppService.mainApp.register()
        }
        Log.shared.write("app started, login item status=\(SMAppService.mainApp.status.rawValue)")
    }

    private func setTitle(_ s: String) {
        item.button?.title = s.isEmpty ? "" : " " + s
        item.button?.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        item.button?.appearsDisabled = !connected
    }

    /// Menu-bar template icon: the AU05 remote — rounded body, knob on top, three keys below.
    static let remoteIcon: NSImage = {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let body = NSBezierPath(roundedRect: NSRect(x: 4.5, y: 0.75, width: 9, height: 16.5), xRadius: 3.2, yRadius: 3.2)
            body.lineWidth = 1.4
            body.stroke()
            // Knob: ring with a pointer notch.
            let knob = NSBezierPath(ovalIn: NSRect(x: 6.3, y: 10.3, width: 5.4, height: 5.4))
            knob.lineWidth = 1.3
            knob.stroke()
            NSBezierPath(rect: NSRect(x: 8.4, y: 13.6, width: 1.2, height: 2.1)).fill()
            // Keys: mic (K1) + two small keys.
            NSBezierPath(roundedRect: NSRect(x: 6.6, y: 5.6, width: 4.8, height: 3.0), xRadius: 1, yRadius: 1).fill()
            NSBezierPath(roundedRect: NSRect(x: 6.6, y: 2.6, width: 2.0, height: 2.0), xRadius: 0.6, yRadius: 0.6).fill()
            NSBezierPath(roundedRect: NSRect(x: 9.4, y: 2.6, width: 2.0, height: 2.0), xRadius: 0.6, yRadius: 0.6).fill()
            return true
        }
        img.isTemplate = true
        return img
    }()

    private var titleIdle = true  // false while a pressed control is shown in the menu bar

    private func refreshIdle() {
        if titleIdle { setTitle(baseTitle) }
        rebuildHistory()
    }

    /// Variant 3: LEDs breathe while K1 (talk) is held, previous slot types restored on release.
    private func talkLight(_ down: Bool) {
        guard breatheOnTalk, sdk.deviceId != nil, !sdk.light.slots.isEmpty else { return }
        if down {
            savedSlotTypes = Dictionary(uniqueKeysWithValues: sdk.light.slots.map { ($0.index, $0.workType) })
            for s in sdk.light.slots where s.workType != 2 { sdk.setSlotType(s.index, 2) }
        } else {
            for (i, t) in savedSlotTypes where t != 2 { sdk.setSlotType(i, t) }
            savedSlotTypes = [:]
        }
    }

    private func show(_ c: Control, _ down: Bool) {
        Log.shared.write("EVENT \(c.rawValue) \(down ? "down" : "up")")
        if c == .k1 { talkLight(down) }
        resetWork?.cancel()
        if down {
            titleIdle = false
            setTitle(c.rawValue)
            history.insert("\(tf.string(from: Date()))  \(c.rawValue)", at: 0)
            if history.count > 15 { history.removeLast() }
            rebuildHistory()
        }
        // K1 stays visible while held; everything else fades back after 1.5 s.
        if c == .k1 && down { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.titleIdle = true
            self.setTitle(self.baseTitle)
        }
        resetWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    private func rebuildHistory() {
        while menu.items.count > 2 { menu.removeItem(at: 2) }
        if history.isEmpty {
            menu.addItem(NSMenuItem(title: "No events yet", action: nil, keyEquivalent: ""))
        } else {
            for h in history { menu.addItem(NSMenuItem(title: h, action: nil, keyEquivalent: "")) }
        }
        menu.addItem(.separator())
        addDeviceItems()
        menu.addItem(.separator())
        let upd = NSMenuItem(
            title: Updater.shared.available.map { "Update to \($0.version)…" } ?? "Check for updates…",
            action: #selector(checkUpdates), keyEquivalent: "")
        upd.target = self
        menu.addItem(upd)
        menu.addItem(NSMenuItem(title: "Version \(Updater.currentVersion)", action: nil, keyEquivalent: ""))
        let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let log = NSMenuItem(title: "Open log", action: #selector(openLog), keyEquivalent: "l")
        log.target = self
        menu.addItem(log)
        let quit = NSMenuItem(title: "Quit AU05", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            Log.shared.write("login item error: \(error)")
        }
        Log.shared.write("login item status=\(svc.status.rawValue)")
        rebuildHistory()
    }

    // MARK: battery + light menu

    private func addDeviceItems() {
        let b = sdk.battery
        let batTitle: String
        if !sdk.loaded {
            batTitle = "Battery: SDK not found"
        } else if b.percent < 0 {
            batTitle = "Battery: —"
        } else {
            var s = "Battery: \(b.percent)%  (\(String(format: "%.2f", Double(b.voltage) / 1000)) V)"
            if b.charging { s += "  ⚡ charging" }
            if b.full { s += "  full" }
            if b.low { s += "  low!" }
            batTitle = s
        }
        menu.addItem(NSMenuItem(title: batTitle, action: nil, keyEquivalent: ""))

        let lightItem = NSMenuItem(title: "Light", action: nil, keyEquivalent: "")
        let lm = NSMenu()
        lightItem.submenu = lm
        menu.addItem(lightItem)

        let inv = NSMenuItem(title: "Invert knob scroll direction", action: #selector(toggleInvertKnob), keyEquivalent: "")
        inv.target = self
        inv.state = invertKnob ? .on : .off
        menu.addItem(inv)

        let talk = action("Breathe while K1 held", #selector(toggleBreatheOnTalk), 0)
        talk.state = breatheOnTalk ? .on : .off
        lm.addItem(talk)
        lm.addItem(.separator())

        let p = sdk.light
        lm.addItem(NSMenuItem(title: "All slots:", action: nil, keyEquivalent: ""))
        // Type values observed: 1, 2. Labels are a guess until verified on the device; 0 tried as "off".
        for (t, name) in [(1, "  Steady (type 1)"), (2, "  Breathe (type 2)"), (0, "  Off? (type 0)")] {
            let it = action(name, #selector(setAllTypes(_:)), t)
            if !p.slots.isEmpty && p.slots.allSatisfy({ $0.workType == t }) { it.state = .on }
            lm.addItem(it)
        }
        lm.addItem(sub("All brightness", values: Array(1...7), current: p.slots.first?.alwaysOnBrightness ?? -1,
                       sel: #selector(setAllBrightness(_:)), base: 0))
        lm.addItem(sub("All breathe speed", values: Array(1...5), current: p.slots.first?.breatheLevel ?? -1,
                       sel: #selector(setAllBreathe(_:)), base: 0))
        lm.addItem(sub("All light time (workTime)", values: [3, 5, 10, 20, 30, 60], current: p.slots.first?.workTime ?? -1,
                       sel: #selector(setAllWorkTime(_:)), base: 0))
        lm.addItem(.separator())

        for s in p.slots {
            let si = NSMenuItem(title: "Slot \(s.index): type \(s.workType), bright \(s.alwaysOnBrightness), breathe \(s.breatheLevel)",
                                action: nil, keyEquivalent: "")
            let sm = NSMenu()
            sm.addItem(sub("Type", values: [0, 1, 2, 3], current: s.workType, sel: #selector(setSlotType(_:)), base: s.index * 1000))
            sm.addItem(sub("Brightness", values: Array(1...7), current: s.alwaysOnBrightness, sel: #selector(setSlotBright(_:)), base: s.index * 1000))
            sm.addItem(sub("Breathe speed", values: Array(1...5), current: s.breatheLevel, sel: #selector(setSlotBreathe(_:)), base: s.index * 1000))
            si.submenu = sm
            lm.addItem(si)
        }
        lm.addItem(sub("Current mode (raw)", values: [0, 1, 2, 3], current: p.currentMode, sel: #selector(setMode(_:)), base: 0))

        // Power: device timers (seconds). Standby = lights off, sleep = deep sleep.
        let pwItem = NSMenuItem(title: "Sleep", action: nil, keyEquivalent: "")
        let pw = NSMenu()
        pwItem.submenu = pw
        menu.addItem(pwItem)
        pw.addItem(NSMenuItem(title: sdk.asleep ? "Remote is asleep (press any key to wake)" : "Remote is awake",
                              action: nil, keyEquivalent: ""))
        let usb = NSMenuItem(title: "Never sleep while charging (USB cable)", action: #selector(toggleStayAwake), keyEquivalent: "")
        usb.target = self
        usb.state = stayAwakeOnUSB ? .on : .off
        pw.addItem(usb)
        pw.addItem(.separator())
        pw.addItem(timeSub("Sleep (lights off) after", values: [15, 30, 60, 120, 300, 600],
                           current: userStandby, sel: #selector(setStandby(_:))))
        pw.addItem(timeSub("Deep sleep after", values: [300, 600, 1800, 3600, 7200],
                           current: userSleep, sel: #selector(setSleep(_:))))
        if sdk.standbyTime >= 0 {
            pw.addItem(NSMenuItem(title: "Device now: sleep \(fmt(sdk.standbyTime)), deep \(fmt(sdk.sleepTime))",
                                  action: nil, keyEquivalent: ""))
        }
        lm.addItem(.separator())
        lm.addItem(action("Refresh", #selector(refreshDevice), 0))
    }

    private func action(_ title: String, _ sel: Selector, _ tag: Int) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        it.tag = tag
        it.isEnabled = sdk.deviceId != nil
        return it
    }

    /// Submenu of integer values; tag = base + value (base encodes slot index * 1000).
    private func sub(_ title: String, values: [Int], current: Int, sel: Selector, base: Int) -> NSMenuItem {
        let it = NSMenuItem(title: "\(title): \(current >= 0 ? String(current) : "—")", action: nil, keyEquivalent: "")
        let m = NSMenu()
        for v in values {
            let x = action("\(v)", sel, base + v)
            if v == current { x.state = .on }
            m.addItem(x)
        }
        it.submenu = m
        return it
    }

    private func fmt(_ s: Int) -> String { s < 0 ? "—" : (s < 60 ? "\(s) s" : (s % 60 == 0 ? "\(s / 60) min" : "\(s) s")) }

    private func timeSub(_ title: String, values: [Int], current: Int, sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: "\(title): \(fmt(current))", action: nil, keyEquivalent: "")
        let m = NSMenu()
        for v in values {
            let x = action(fmt(v), sel, v)
            if v == current { x.state = .on }
            m.addItem(x)
        }
        it.submenu = m
        return it
    }

    @objc private func setStandby(_ i: NSMenuItem) {
        userStandby = i.tag
        if !(sdk.battery.charging && stayAwakeOnUSB) { sdk.setStandbyTime(i.tag) }
        rebuildHistory()
    }
    @objc private func setSleep(_ i: NSMenuItem) {
        userSleep = i.tag
        if !(sdk.battery.charging && stayAwakeOnUSB) { sdk.setSleepTime(i.tag) }
        rebuildHistory()
    }
    @objc private func toggleStayAwake() {
        stayAwakeOnUSB.toggle()
        appliedCharging = nil
        applyPowerPolicy()
        rebuildHistory()
    }
    @objc private func setAllWorkTime(_ i: NSMenuItem) { for s in sdk.light.slots { sdk.setSlotWorkTime(s.index, i.tag) } }
    @objc private func toggleBreatheOnTalk() { breatheOnTalk.toggle(); rebuildHistory() }
    @objc private func toggleInvertKnob() { invertKnob.toggle(); rebuildHistory() }
    @objc private func refreshDevice() { sdk.refreshBattery(); sdk.refreshLight() }
    @objc private func setMode(_ i: NSMenuItem) { sdk.setCurrentMode(i.tag) }
    @objc private func setAllTypes(_ i: NSMenuItem) { for s in sdk.light.slots { sdk.setSlotType(s.index, i.tag) } }
    @objc private func setAllBrightness(_ i: NSMenuItem) {
        sdk.setAllOnBrightness(i.tag)
        for s in sdk.light.slots { sdk.setSlotBrightness(s.index, i.tag) }
    }
    @objc private func setAllBreathe(_ i: NSMenuItem) { for s in sdk.light.slots { sdk.setSlotBreatheLevel(s.index, i.tag) } }
    @objc private func setSlotType(_ i: NSMenuItem) { sdk.setSlotType(i.tag / 1000, i.tag % 1000) }
    @objc private func setSlotBright(_ i: NSMenuItem) { sdk.setSlotBrightness(i.tag / 1000, i.tag % 1000) }
    @objc private func setSlotBreathe(_ i: NSMenuItem) { sdk.setSlotBreatheLevel(i.tag / 1000, i.tag % 1000) }

    @objc private func checkUpdates() { Updater.shared.openAvailable() }
    @objc private func openLog() { NSWorkspace.shared.open(logURL) }
    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
