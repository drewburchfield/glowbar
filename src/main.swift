import AppKit
import ServiceManagement

// Homebrew lives at /opt/homebrew on Apple Silicon and /usr/local on Intel.
// Resolved on every use so installing litra while GlowBar runs is picked up
// by the next refresh / Check Again.
func resolveLitraPath() -> String? {
    ["/opt/homebrew/bin/litra", "/usr/local/bin/litra"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

enum LitraAvailability {
    case ok          // CLI ran, device present
    case noDevice    // CLI ran, no light plugged in
    case cliMissing  // litra binary not installed
    case cliError    // CLI present but failed or returned unusable output
}

struct LitraState {
    var availability = LitraAvailability.cliMissing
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

struct CommandResult {
    let succeeded: Bool
    let stdout: String
}

@discardableResult
func litra(_ args: [String]) -> CommandResult {
    guard let path = resolveLitraPath() else {
        return CommandResult(succeeded: false, stdout: "")
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    let err = Pipe()
    p.standardOutput = out
    p.standardError = err

    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }

    do {
        try p.run()
    } catch {
        NSLog("GlowBar: cannot run \(path): \(error)")
        return CommandResult(succeeded: false, stdout: "")
    }

    // Drain both pipes off-thread so a chatty child can't fill a pipe buffer
    // and wedge us waiting on a process that is itself blocked on write().
    final class Box { var data = Data() }
    let outBox = Box()
    let errBox = Box()
    let io = DispatchGroup()
    io.enter()
    DispatchQueue.global().async {
        outBox.data = out.fileHandleForReading.readDataToEndOfFile()
        io.leave()
    }
    io.enter()
    DispatchQueue.global().async {
        errBox.data = err.fileHandleForReading.readDataToEndOfFile()
        io.leave()
    }

    if exited.wait(timeout: .now() + 10) == .timedOut {
        NSLog("GlowBar: litra \(args.joined(separator: " ")) timed out; terminating")
        p.terminate()
        if exited.wait(timeout: .now() + 2) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 2)
        }
    }
    io.wait()

    let stdout = String(data: outBox.data, encoding: .utf8) ?? ""
    guard p.terminationStatus == 0 else {
        let stderr = String(data: errBox.data, encoding: .utf8) ?? ""
        NSLog("GlowBar: litra \(args.joined(separator: " ")) exited \(p.terminationStatus): \(stderr)")
        return CommandResult(succeeded: false, stdout: stdout)
    }
    return CommandResult(succeeded: true, stdout: stdout)
}

func fetchState() -> LitraState {
    var s = LitraState()
    guard resolveLitraPath() != nil else {
        s.availability = .cliMissing
        return s
    }
    let result = litra(["devices", "--json"])
    guard result.succeeded,
          let data = result.stdout.data(using: .utf8),
          let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
        s.availability = .cliError
        return s
    }
    guard let d = arr.first else {
        s.availability = .noDevice
        return s
    }
    guard let isOn = d["is_on"] as? Bool,
          let lumen = d["brightness_in_lumen"] as? Int,
          let kelvin = d["temperature_in_kelvin"] as? Int else {
        NSLog("GlowBar: unexpected litra JSON shape: \(result.stdout)")
        s.availability = .cliError
        return s
    }
    s.availability = .ok
    s.isOn = isOn
    s.brightnessLumen = lumen
    s.temperature = kelvin
    s.minLumen = d["minimum_brightness_in_lumen"] as? Int ?? 20
    s.maxLumen = d["maximum_brightness_in_lumen"] as? Int ?? 250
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
        let name: String
        switch state.availability {
        case .ok: name = state.isOn ? "lightbulb.fill" : "lightbulb"
        case .noDevice: name = "lightbulb.slash"
        case .cliMissing, .cliError: name = "exclamationmark.triangle"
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
            let result = litra(["toggle"])
            let s = fetchState()
            DispatchQueue.main.async {
                if !result.succeeded { NSSound.beep() }
                self.state = s
                self.updateIcon()
            }
        }
    }

    // MARK: - Menu

    func showMenu() {
        // Build from cached state so a slow/hung CLI can't block the main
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
        case .cliMissing:
            addDisabled(menu, "litra CLI not found")
            addDisabled(menu, "Install it with: brew install litra")
            addCheckAgain(menu)
        case .cliError:
            addDisabled(menu, "litra CLI failed \u{2014} see Console logs")
            addCheckAgain(menu)
        case .noDevice:
            addDisabled(menu, "No Litra device found")
            addCheckAgain(menu)
        case .ok:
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

    func runAndRefresh(_ args: [String]) {
        queue.async {
            let result = litra(args)
            let s = fetchState()
            DispatchQueue.main.async {
                if !result.succeeded { NSSound.beep() }
                self.state = s
                self.updateIcon()
            }
        }
    }

    @objc func brightnessChanged(_ sender: NSSlider) {
        let pct = Int(sender.doubleValue.rounded())
        runAndRefresh(["brightness", "--percentage", String(pct)])
    }

    @objc func temperatureChanged(_ sender: NSSlider) {
        let kelvin = Int((sender.doubleValue / 100).rounded()) * 100
        runAndRefresh(["temperature", "--value", String(kelvin)])
    }

    @objc func presetClicked(_ sender: NSMenuItem) {
        let kelvin = sender.tag
        queue.async {
            let tempResult = litra(["temperature", "--value", String(kelvin)])
            // Presets always ensure the light is on; `litra on` is idempotent.
            let onResult = litra(["on"])
            let s = fetchState()
            DispatchQueue.main.async {
                if !tempResult.succeeded || !onResult.succeeded { NSSound.beep() }
                self.state = s
                self.updateIcon()
            }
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
