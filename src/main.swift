import AppKit
import ServiceManagement

let litraPath = "/opt/homebrew/bin/litra"

struct LitraState {
    var found = false
    var isOn = false
    var brightnessLumen = 0
    var minLumen = 20
    var maxLumen = 250
    var temperature = 2700
    var minTemp = 2700
    var maxTemp = 6500

    var brightnessPct: Int {
        guard maxLumen > minLumen else { return 0 }
        return Int((Double(brightnessLumen - minLumen) / Double(maxLumen - minLumen) * 100).rounded())
    }
}

@discardableResult
func litra(_ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: litraPath)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    do { try p.run() } catch { return nil }
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
}

func fetchState() -> LitraState {
    var s = LitraState()
    guard let json = litra(["devices", "--json"]),
          let data = json.data(using: .utf8),
          let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
          let d = arr.first else { return s }
    s.found = true
    s.isOn = d["is_on"] as? Bool ?? false
    s.brightnessLumen = d["brightness_in_lumen"] as? Int ?? 0
    s.minLumen = d["minimum_brightness_in_lumen"] as? Int ?? 20
    s.maxLumen = d["maximum_brightness_in_lumen"] as? Int ?? 250
    s.temperature = d["temperature_in_kelvin"] as? Int ?? 2700
    s.minTemp = d["minimum_temperature_in_kelvin"] as? Int ?? 2700
    s.maxTemp = d["maximum_temperature_in_kelvin"] as? Int ?? 6500
    return s
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var state = LitraState()
    let queue = DispatchQueue(label: "glowbar.litra")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "GlowBar: click to toggle, right-click for controls"
        }
        refresh()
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
        let name = state.found ? (state.isOn ? "lightbulb.fill" : "lightbulb") : "lightbulb.slash"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "GlowBar")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc func statusClicked() {
        let event = NSApp.currentEvent
        let isRight = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRight {
            showMenu()
        } else {
            toggleLight()
        }
    }

    @objc func toggleLight() {
        queue.async {
            litra(["toggle"])
            let s = fetchState()
            DispatchQueue.main.async {
                self.state = s
                self.updateIcon()
            }
        }
    }

    // MARK: - Menu

    func showMenu() {
        state = fetchState()
        updateIcon()
        let menu = buildMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu()

        if !state.found {
            let item = NSMenuItem(title: "No Litra device found", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menu.addItem(NSMenuItem(title: "Check Again", action: #selector(refreshClicked), keyEquivalent: "r"))
        } else {
            let header = NSMenuItem(
                title: "Litra Glow \u{2022} \(state.isOn ? "On" : "Off") \u{2022} \(state.brightnessPct)% \u{2022} \(state.temperature)K",
                action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let toggle = NSMenuItem(
                title: state.isOn ? "Turn Off" : "Turn On",
                action: #selector(toggleLight), keyEquivalent: "t")
            toggle.target = self
            menu.addItem(toggle)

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

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let quit = NSMenuItem(title: "Quit GlowBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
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

    @objc func brightnessChanged(_ sender: NSSlider) {
        let pct = Int(sender.doubleValue.rounded())
        queue.async {
            litra(["brightness", "--percentage", String(pct)])
            self.refresh()
        }
    }

    @objc func temperatureChanged(_ sender: NSSlider) {
        let kelvin = Int((sender.doubleValue / 100).rounded()) * 100
        queue.async {
            litra(["temperature", "--value", String(kelvin)])
            self.refresh()
        }
    }

    @objc func presetClicked(_ sender: NSMenuItem) {
        let kelvin = sender.tag
        queue.async {
            litra(["temperature", "--value", String(kelvin)])
            if !self.state.isOn { litra(["on"]) }
            self.refresh()
        }
    }

    @objc func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("GlowBar: launch-at-login change failed: \(error)")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
