import AppKit
import CoreMediaIO
import IOKit.hid
import ServiceManagement

// MARK: - Litra USB HID driver
//
// Native port of the Litra HID protocol from timrogers/litra-rs (MIT).
// Commands are 20-byte reports: [0x11, 0xff, family, command, args...].
// Reads are a write followed by an input report echoing the command byte.

let litraVendorID = 0x046d
let litraUsagePage = 0xff43

enum LitraDeviceType {
    case glow, beam, beamLX

    init?(productID: Int) {
        switch productID {
        case 0xc900: self = .glow
        case 0xc901, 0xb901: self = .beam
        case 0xc903: self = .beamLX
        default: return nil
        }
    }

    // Byte 2 of every message: 0x04 for Glow/Beam, 0x06 for Beam LX.
    var family: UInt8 { self == .beamLX ? 0x06 : 0x04 }
    var name: String {
        switch self {
        case .glow: return "Litra Glow"
        case .beam: return "Litra Beam"
        case .beamLX: return "Litra Beam LX"
        }
    }
    var minLumen: Int { self == .glow ? 20 : 30 }
    var maxLumen: Int { self == .glow ? 250 : 400 }
    var minKelvin: Int { 2700 }
    var maxKelvin: Int { 6500 }
}

// A dedicated thread runs the CFRunLoop that delivers HID input reports,
// so reads never depend on the main run loop (which menu tracking blocks).
final class HIDRunLoopThread {
    private(set) var runLoop: CFRunLoop!

    init() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            self?.runLoop = CFRunLoopGetCurrent()
            ready.signal()
            // Keep the run loop alive with a port it can wait on.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            while true {
                RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
        thread.name = "glowbar.hid"
        thread.start()
        ready.wait()
    }
}

final class DeviceIO {
    let device: IOHIDDevice
    let type: LitraDeviceType
    let reportBuffer: UnsafeMutablePointer<UInt8>
    let reportBufferSize = 64

    private let condition = NSCondition()
    private var response: [UInt8]?

    init(device: IOHIDDevice, type: LitraDeviceType) {
        self.device = device
        self.type = type
        self.reportBuffer = .allocate(capacity: reportBufferSize)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device, reportBuffer, reportBufferSize,
            { context, result, _, _, _, report, reportLength in
                guard result == kIOReturnSuccess, let context else { return }
                let io = Unmanaged<DeviceIO>.fromOpaque(context).takeUnretainedValue()
                io.deliver(Array(UnsafeBufferPointer(start: report, count: reportLength)))
            },
            context)
    }

    private func deliver(_ bytes: [UInt8]) {
        condition.lock()
        response = bytes
        condition.signal()
        condition.unlock()
    }

    func write(_ message: [UInt8]) -> Bool {
        message.withUnsafeBufferPointer { buf in
            IOHIDDeviceSetReport(
                device, kIOHIDReportTypeOutput, CFIndex(message[0]),
                buf.baseAddress!, message.count) == kIOReturnSuccess
        }
    }

    private func message(_ command: UInt8, _ arg1: UInt8 = 0, _ arg2: UInt8 = 0) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: 20)
        m[0] = 0x11; m[1] = 0xff; m[2] = type.family; m[3] = command
        m[4] = arg1; m[5] = arg2
        return m
    }

    // Input reports may or may not include the leading report ID depending on
    // the HID stack's framing; normalize to (command, high, low).
    private func parse(_ bytes: [UInt8]) -> (command: UInt8, high: UInt8, low: UInt8)? {
        if bytes.count >= 6, bytes[0] == 0x11, bytes[1] == 0xff {
            return (bytes[3], bytes[4], bytes[5])
        }
        if bytes.count >= 5, bytes[0] == 0xff {
            return (bytes[2], bytes[3], bytes[4])
        }
        return nil
    }

    // Send a query and wait for the input report that echoes its command byte,
    // skipping unrelated reports (e.g. the device announcing a physical
    // button press).
    func query(_ command: UInt8) -> (high: UInt8, low: UInt8)? {
        condition.lock()
        defer { condition.unlock() }
        response = nil
        guard write(message(command)) else { return nil }
        let deadline = Date(timeIntervalSinceNow: 2.0)
        while true {
            if let bytes = response {
                response = nil
                if let parsed = parse(bytes), parsed.command == command {
                    return (parsed.high, parsed.low)
                }
            }
            if !condition.wait(until: deadline) { return nil }
        }
    }

    // MARK: Protocol commands

    func isOn() -> Bool? {
        query(0x01).map { $0.high == 1 }
    }

    func setOn(_ on: Bool) -> Bool {
        write(message(0x1c, on ? 1 : 0))
    }

    func brightnessLumen() -> Int? {
        query(0x31).map { Int($0.high) * 256 + Int($0.low) }
    }

    func setBrightnessLumen(_ lumen: Int) -> Bool {
        let clamped = min(type.maxLumen, max(type.minLumen, lumen))
        return write(message(0x4c, UInt8(clamped >> 8), UInt8(clamped & 0xff)))
    }

    func temperatureKelvin() -> Int? {
        query(0x81).map { Int($0.high) * 256 + Int($0.low) }
    }

    func setTemperatureKelvin(_ kelvin: Int) -> Bool {
        let snapped = min(type.maxKelvin, max(type.minKelvin, (kelvin / 100) * 100))
        return write(message(0x9c, UInt8(snapped >> 8), UInt8(snapped & 0xff)))
    }
}

final class LitraManager {
    private let manager: IOHIDManager
    private let hidThread = HIDRunLoopThread()
    private var ioCache: [ObjectIdentifier: DeviceIO] = [:]

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: litraVendorID,
            kIOHIDDeviceUsagePageKey: litraUsagePage,
        ] as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(manager, hidThread.runLoop, CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess {
            NSLog("GlowBar: IOHIDManagerOpen failed: 0x%08x", result)
        }
    }

    // First connected Litra device, opening IO for it if needed.
    func firstDevice() -> DeviceIO? {
        let devices = (IOHIDManagerCopyDevices(manager) as NSSet? ?? [])
            .compactMap { item -> IOHIDDevice? in
                let obj = item as AnyObject
                guard CFGetTypeID(obj) == IOHIDDeviceGetTypeID() else { return nil }
                return (obj as! IOHIDDevice)
            }
        var current = Set<ObjectIdentifier>()
        var found: DeviceIO?
        for device in devices {
            guard let productID = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int,
                  let type = LitraDeviceType(productID: productID) else { continue }
            let key = ObjectIdentifier(device)
            current.insert(key)
            let io = ioCache[key] ?? {
                let io = DeviceIO(device: device, type: type)
                ioCache[key] = io
                return io
            }()
            if found == nil { found = io }
        }
        ioCache = ioCache.filter { current.contains($0.key) }
        return found
    }
}

// MARK: - App state

enum LitraAvailability {
    case ok          // device present and answering
    case noDevice    // no light plugged in
    case hidError    // device present but not answering
}

struct LitraState {
    var availability = LitraAvailability.noDevice
    var deviceName = "Litra"
    var isOn = false
    var brightnessLumen = 0
    var minLumen = 20
    var maxLumen = 250
    var temperature = 2700
    var minTemp = 2700
    var maxTemp = 6500

    var brightnessPct: Int {
        guard maxLumen > minLumen else { return 0 }
        let pct = Double(brightnessLumen - minLumen) / Double(maxLumen - minLumen) * 100
        return min(100, max(0, Int(pct.rounded())))
    }
}

let litraManager = LitraManager()

func fetchState() -> LitraState {
    var s = LitraState()
    guard let io = litraManager.firstDevice() else {
        s.availability = .noDevice
        return s
    }
    s.deviceName = io.type.name
    s.minLumen = io.type.minLumen
    s.maxLumen = io.type.maxLumen
    s.minTemp = io.type.minKelvin
    s.maxTemp = io.type.maxKelvin
    guard let isOn = io.isOn(),
          let lumen = io.brightnessLumen(),
          let kelvin = io.temperatureKelvin() else {
        NSLog("GlowBar: device present but not answering queries")
        s.availability = .hidError
        return s
    }
    s.availability = .ok
    s.isOn = isOn
    s.brightnessLumen = lumen
    s.temperature = kelvin
    return s
}

// MARK: - Camera activity

func isCameraRunning() -> Bool? {
    let system = CMIOObjectID(kCMIOObjectSystemObject)
    var devicesAddress = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(system, &devicesAddress, 0, nil, &size) == noErr else {
        return nil
    }
    if size == 0 { return false }

    let deviceSize = MemoryLayout<CMIODeviceID>.stride
    guard Int(size).isMultiple(of: deviceSize) else { return nil }
    var devices = [CMIODeviceID](repeating: 0, count: Int(size) / deviceSize)
    var sizeUsed: UInt32 = 0
    let status = devices.withUnsafeMutableBytes { buffer in
        CMIOObjectGetPropertyData(system, &devicesAddress, 0, nil,
                                  UInt32(buffer.count), &sizeUsed, buffer.baseAddress!)
    }
    guard status == noErr, Int(sizeUsed).isMultiple(of: deviceSize) else { return nil }

    var inputStreams = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
        mScope: CMIOObjectPropertyScope(kCMIODevicePropertyScopeInput),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var running = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var unreadable = false
    for device in devices.prefix(Int(sizeUsed) / deviceSize) {
        guard CMIOObjectGetPropertyDataSize(device, &inputStreams, 0, nil, &size) == noErr else {
            unreadable = true
            continue
        }
        guard size > 0, CMIOObjectHasProperty(device, &running) else { continue }
        var active: UInt32 = 0
        var activeSize: UInt32 = 0
        guard CMIOObjectGetPropertyData(device, &running, 0, nil,
                                        UInt32(MemoryLayout.size(ofValue: active)), &activeSize, &active) == noErr,
              activeSize == MemoryLayout.size(ofValue: active) else {
            unreadable = true
            continue
        }
        if active != 0 { return true }
    }
    return unreadable ? nil : false
}

// MARK: - App delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var state = LitraState()
    let queue = DispatchQueue(label: "glowbar.litra")
    private let followCameraKey = "followCamera"
    // Accessed on the Litra queue alongside manual power commands.
    private var cameraTimer: DispatchSourceTimer?
    private var cameraWasRunning: Bool?
    private var pendingCameraPower: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "GlowBar: click to toggle, right-click for controls"
        }
        refresh()
        if UserDefaults.standard.bool(forKey: followCameraKey) {
            setCameraMonitoring(true)
        }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() {
        queue.async {
            let s = fetchState()
            DispatchQueue.main.async {
                self.state = s
                self.updateIcon()
            }
        }
    }

    func updateIcon() {
        let name: String
        switch state.availability {
        case .ok: name = state.isOn ? "lightbulb.fill" : "lightbulb"
        case .noDevice: name = "lightbulb.slash"
        case .hidError: name = "exclamationmark.triangle"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "GlowBar")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc func statusClicked() {
        let event = NSApp.currentEvent
        let isRight = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRight || state.availability != .ok {
            showMenu()
        } else {
            toggleLight()
        }
    }

    @objc func toggleLight() {
        queue.async {
            var ok = false
            if let io = litraManager.firstDevice(), let isOn = io.isOn() {
                ok = io.setOn(!isOn)
            }
            if ok { self.pendingCameraPower = nil }
            let s = fetchState()
            DispatchQueue.main.async {
                if !ok { NSSound.beep() }
                self.state = s
                self.updateIcon()
            }
        }
    }

    private func setCameraMonitoring(_ enabled: Bool) {
        queue.async { [self] in
            self.cameraTimer?.cancel()
            self.cameraTimer = nil
            self.cameraWasRunning = nil
            self.pendingCameraPower = nil
            guard enabled else { return }

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.checkCamera() }
            self.cameraTimer = timer
            timer.resume()
        }
    }

    private func checkCamera() {
        guard let running = isCameraRunning() else { return }
        if running != cameraWasRunning {
            // Leave an already idle camera alone when monitoring starts.
            if running || cameraWasRunning == true { pendingCameraPower = running }
            cameraWasRunning = running
        }
        guard let power = pendingCameraPower,
              let io = litraManager.firstDevice(), io.setOn(power) else { return }
        pendingCameraPower = nil
        let s = fetchState()
        DispatchQueue.main.async {
            self.state = s
            self.updateIcon()
        }
    }

    @objc func toggleFollowCamera() {
        let enabled = !UserDefaults.standard.bool(forKey: followCameraKey)
        UserDefaults.standard.set(enabled, forKey: followCameraKey)
        setCameraMonitoring(enabled)
    }

    // MARK: - Menu

    func showMenu() {
        // Build from cached state so a wedged device can't block the main
        // thread; the async refresh corrects the icon and next open.
        let menu = buildMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
        refresh()
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu()

        switch state.availability {
        case .noDevice:
            addDisabled(menu, "No Litra device found")
            addCheckAgain(menu)
        case .hidError:
            addDisabled(menu, "Light isn't answering \u{2014} try replugging it")
            addCheckAgain(menu)
        case .ok:
            let header = NSMenuItem(
                title: "\(state.deviceName) \u{2022} \(state.isOn ? "On" : "Off") \u{2022} \(state.brightnessPct)% \u{2022} \(state.temperature)K",
                action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let toggle = NSMenuItem(
                title: state.isOn ? "Turn Off" : "Turn On",
                action: #selector(toggleLight), keyEquivalent: "t")
            toggle.target = self
            menu.addItem(toggle)
        }

        let followCamera = NSMenuItem(title: "Follow Camera", action: #selector(toggleFollowCamera), keyEquivalent: "")
        followCamera.target = self
        followCamera.state = UserDefaults.standard.bool(forKey: followCameraKey) ? .on : .off
        menu.addItem(followCamera)

        if state.availability == .ok {
            menu.addItem(.separator())
            menu.addItem(sliderItem(
                label: "Brightness", valueText: "\(state.brightnessPct)%",
                min: 0, max: 100, value: Double(state.brightnessPct),
                action: #selector(brightnessChanged)))
            menu.addItem(sliderItem(
                label: "Temperature", valueText: "\(state.temperature)K",
                min: Double(state.minTemp), max: Double(state.maxTemp),
                value: Double(state.temperature),
                action: #selector(temperatureChanged)))

            menu.addItem(.separator())
            for (name, kelvin) in [("Warm", 2700), ("Neutral", 4000), ("Daylight", 5600), ("Cool", 6500)] {
                let item = NSMenuItem(title: "\(name) (\(kelvin)K)", action: #selector(presetClicked(_:)), keyEquivalent: "")
                item.target = self
                item.tag = kelvin
                if state.temperature == kelvin { item.state = .on }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let updates = NSMenuItem(title: "Check for Updates\u{2026}", action: #selector(checkForUpdates), keyEquivalent: "")
        updates.target = self
        menu.addItem(updates)

        let loginStatus = SMAppService.mainApp.status
        let login = NSMenuItem(
            title: loginStatus == .requiresApproval
                ? "Launch at Login (approve in System Settings)"
                : "Launch at Login",
            action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        switch loginStatus {
        case .enabled: login.state = .on
        case .requiresApproval: login.state = .mixed
        default: login.state = .off
        }
        menu.addItem(login)

        let quit = NSMenuItem(title: "Quit GlowBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    func addDisabled(_ menu: NSMenu, _ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    func addCheckAgain(_ menu: NSMenu) {
        let item = NSMenuItem(title: "Check Again", action: #selector(refreshClicked), keyEquivalent: "r")
        item.target = self
        menu.addItem(item)
    }

    func sliderItem(label: String, valueText: String, min: Double, max: Double,
                    value: Double, action: Selector) -> NSMenuItem {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 48))

        let title = NSTextField(labelWithString: label.uppercased())
        title.font = .systemFont(ofSize: 10, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.frame = NSRect(x: 14, y: 28, width: 140, height: 14)
        container.addSubview(title)

        let val = NSTextField(labelWithString: valueText)
        val.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        val.textColor = .secondaryLabelColor
        val.alignment = .right
        val.frame = NSRect(x: 150, y: 28, width: 86, height: 14)
        container.addSubview(val)

        let slider = NSSlider(value: value, minValue: min, maxValue: max,
                              target: self, action: action)
        slider.frame = NSRect(x: 12, y: 4, width: 226, height: 22)
        slider.isContinuous = false
        container.addSubview(slider)

        let item = NSMenuItem()
        item.view = container
        return item
    }

    // MARK: - Actions

    @objc func refreshClicked() { refresh() }

    func runAndRefresh(changesPower: Bool = false, _ operation: @escaping (DeviceIO) -> Bool) {
        queue.async {
            let ok = litraManager.firstDevice().map(operation) ?? false
            if changesPower && ok { self.pendingCameraPower = nil }
            let s = fetchState()
            DispatchQueue.main.async {
                if !ok { NSSound.beep() }
                self.state = s
                self.updateIcon()
            }
        }
    }

    @objc func brightnessChanged(_ sender: NSSlider) {
        let pct = sender.doubleValue / 100
        runAndRefresh { io in
            let lumen = io.type.minLumen + Int((Double(io.type.maxLumen - io.type.minLumen) * pct).rounded())
            return io.setBrightnessLumen(lumen)
        }
    }

    @objc func temperatureChanged(_ sender: NSSlider) {
        let kelvin = Int((sender.doubleValue / 100).rounded()) * 100
        runAndRefresh { io in io.setTemperatureKelvin(kelvin) }
    }

    @objc func presetClicked(_ sender: NSMenuItem) {
        let kelvin = sender.tag
        // Presets always ensure the light is on.
        runAndRefresh(changesPower: true) { io in
            let tempOK = io.setTemperatureKelvin(kelvin)
            let onOK = io.setOn(true)
            return tempOK && onOK
        }
    }

    @objc func checkForUpdates() {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let url = URL(string: "https://api.github.com/repos/drewburchfield/glowbar/releases/latest")!
        URLSession.shared.dataTask(with: url) { data, _, error in
            var message = "You're up to date (v\(current))."
            var downloadURL: URL?
            if let data,
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let tag = obj["tag_name"] as? String {
                let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                if latest.compare(current, options: .numeric) == .orderedDescending {
                    message = "GlowBar v\(latest) is available. You have v\(current)."
                    downloadURL = URL(string: (obj["html_url"] as? String)
                        ?? "https://github.com/drewburchfield/glowbar/releases")
                }
            } else if let error {
                message = "Couldn't check for updates: \(error.localizedDescription)"
            } else {
                message = "Couldn't check for updates."
            }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "GlowBar Update Check"
                alert.informativeText = message
                if let downloadURL {
                    alert.addButton(withTitle: "Download")
                    alert.addButton(withTitle: "Later")
                    if alert.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(downloadURL)
                    }
                } else {
                    alert.runModal()
                }
            }
        }.resume()
    }

    @objc func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                // Already registered; only the user can approve it.
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
            }
        } catch {
            NSLog("GlowBar: launch-at-login change failed: \(error)")
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = error.localizedDescription
                + "\nYou can also manage this in System Settings > General > Login Items."
            alert.runModal()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
