import AppKit
import ServiceManagement

/// The command line: this binary run with arguments talks to the monitor itself, with no menu
/// and no follower. The settings are the app's own, so the menu shows a change at its next
/// opening, and a running app follows an input switched here like one switched with the
/// monitor's buttons.
enum CLI {
    private static let defaults = UserDefaults.standard

    private static let usage = """
    Usage: monitor-handoff <command> [--json]

      list                           the monitor's inputs, numbered
      status                         input, brightness, picture mode, whether the app runs
      input [number|name|own]        switch the input: 2, personal, hdmi1, 0x13 (a code);
                                     alone in a terminal it offers the list to pick from
      brightness [N|+N|-N]           show or set the backlight
      mode [name]                    show or set the picture mode
      watch                          print the input whenever it changes
      config                         show the settings
      config name <input> [text]     rename an input; no text clears the name
      config hide <input>            hide an input from the menu
      config show <input>            show it again
      config own <input|auto>        which input is this Mac
      config on-lock <input|keep>    where the monitor goes when this Mac locks or sleeps
      config match-builtin on|off    the monitor takes the built-in screen's brightness
      config login on|off            Open at Login
      help, version

    Run with no arguments, the binary is the menu bar app.
    """

    /// The exit code: 0, 1 when the monitor or macOS refused, 2 for a misused command.
    static func run(_ arguments: [String]) -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let json = arguments.contains("--json")
        var words = arguments.filter { $0 != "--json" }
        guard !words.isEmpty else {
            fputs(usage + "\n", stderr)
            return 2
        }
        let command = words.removeFirst()
        defer { defaults.synchronize() }
        do {
            switch command {
            case "list": try list(json: json)
            case "status": try status(json: json)
            case "input": try input(words, json: json)
            case "brightness": try brightness(words, json: json)
            case "mode": try mode(words, json: json)
            case "watch": try watch(json: json)
            case "config": try config(words, json: json)
            case "help", "--help", "-h": print(usage)
            case "version", "--version", "-v": print("Monitor Handoff \(version)")
            default: throw Failure(message: "Unknown command '\(command)'; 'monitor-handoff help' lists them", code: 2)
            }
            return 0
        } catch let failure as Failure {
            fputs("monitor-handoff: \(failure.message)\n", stderr)
            return failure.code
        } catch {
            fputs("monitor-handoff: \(error)\n", stderr)
            return 1
        }
    }

    private struct Failure: Error {
        let message: String
        var code: Int32 = 1
    }

    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    // MARK: Commands

    private static func list(json: Bool) throws {
        let (ddc, capabilities) = try connect()
        let current = try currentInput(ddc)
        let own = ownInput(capabilities)
        if json {
            printJSON(capabilities.inputs.enumerated().map { number, code in
                var object = inputObject(code, own: own, current: current, hidden: true)
                object["number"] = number + 1
                return object
            })
            return
        }
        printInputs(capabilities, current: current, own: own)
    }

    /// The inputs as a table; the number is what the other commands take in place of a name.
    private static func printInputs(_ capabilities: Capabilities, current: UInt8, own: UInt8?) {
        let header = ["", "#", "Input", "Port", "Code", "Notes"]
        let rows = capabilities.inputs.enumerated().map { number, code in
            let notes = [code == own ? "this Mac" : nil, Inputs.isHidden(code) ? "hidden" : nil].compactMap { $0 }
            return [code == current ? "*" : "", String(number + 1), Inputs.name(code), Inputs.label(code), hex(code), notes.joined(separator: ", ")]
        }
        let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
        for row in [header] + rows {
            print(row.indices.map { row[$0].padding(toLength: widths[$0], withPad: " ", startingAt: 0) }
                .joined(separator: "  ").replacing(#/ +$/#, with: ""))
        }
    }

    private static func status(json: Bool) throws {
        let (ddc, capabilities) = try connect()
        let current = try currentInput(ddc)
        let own = ownInput(capabilities)
        let brightness = read(ddc, 0x10)
        let modes = PictureModes(capabilities).map { pictureModeStates($0, ddc).filter(\.on).map(\.mode.name) } ?? []
        let handedOver = defaults.integer(forKey: "removedDisplay") != 0
        if json {
            var object: [String: Any] = [
                "input": inputObject(current, own: own, current: current),
                "handedOver": handedOver,
                "pictureModes": modes,
                "appRunning": appIsRunning(),
            ]
            if let model = capabilities.model { object["model"] = model }
            if let brightness { object["brightness"] = ["value": Int(brightness.current), "max": Int(brightness.max)] }
            printJSON(object)
            return
        }
        print("Monitor:       \(capabilities.model ?? "unknown")")
        print("Input:         \(describe(current))\(current == own ? ", this Mac" : "")")
        print("Handed over:   \(handedOver ? "yes" : "no")")
        print("Brightness:    \(brightness.map { "\($0.current) of \($0.max)" } ?? "no answer")")
        print("Picture mode:  \(modes.isEmpty ? "unknown" : modes.joined(separator: ", "))")
        print("App:           \(appIsRunning() ? "running" : "not running")")
    }

    private static func input(_ words: [String], json: Bool) throws {
        let (ddc, capabilities) = try connect()
        let own = ownInput(capabilities)
        var current = try currentInput(ddc)
        var words = words
        // In a terminal, a bare `input` offers the inputs to pick from; piped, it prints the current one.
        if words.isEmpty, !json, isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 {
            printInputs(capabilities, current: current, own: own)
            print("Switch to (number or name, Enter to stay): ", terminator: "")
            fflush(stdout)
            guard let answer = readLine()?.trimmingCharacters(in: .whitespaces), !answer.isEmpty else { return }
            words = [answer]
        }
        if !words.isEmpty {
            let target = try resolve(words.joined(separator: " "), among: capabilities.inputs, own: own)
            guard ddc.write(0x60, UInt16(target)) else { throw Failure(message: "The monitor did not take the write") }
            // The monitor takes a moment: the same four seconds the app lets a switch settle.
            for _ in 0..<8 where current != target {
                usleep(500_000)
                current = try currentInput(ddc)
            }
            guard current == target else {
                throw Failure(message: "The monitor still shows \(describe(current)), not \(describe(target))")
            }
            warnIfAppIsAway(target: target, own: own)
        }
        if json {
            printJSON(inputObject(current, own: own, current: current))
        } else {
            print(describe(current))
        }
    }

    private static func brightness(_ words: [String], json: Bool) throws {
        guard words.count <= 1 else { throw Failure(message: "Usage: monitor-handoff brightness [N|+N|-N]", code: 2) }
        let (ddc, _) = try connect()
        guard let reading = read(ddc, 0x10), reading.max > 0 else {
            throw Failure(message: "The monitor does not report its brightness")
        }
        let maximum = Int(reading.max)
        var value = Int(reading.current)
        if let word = words.first {
            guard let number = Int(word) else { throw Failure(message: "Brightness is a number: 40, +10 or -10", code: 2) }
            let relative = word.hasPrefix("+") || word.hasPrefix("-")
            guard relative || (0...maximum).contains(number) else {
                throw Failure(message: "Brightness is 0 to \(maximum)", code: 2)
            }
            let target = min(max(relative ? value + number : number, 0), maximum)
            guard ddc.write(0x10, UInt16(target)) else { throw Failure(message: "The monitor did not take the write") }
            usleep(200_000)
            guard let after = read(ddc, 0x10), Int(after.current) == target else {
                throw Failure(message: "The monitor did not take brightness \(target)")
            }
            value = target
            if defaults.bool(forKey: "matchBuiltin") {
                warn("Match Built-in Display is on: the app sets the brightness again from the built-in screen")
            }
        }
        if json {
            printJSON(["value": value, "max": maximum])
        } else {
            print(value)
        }
    }

    private static func mode(_ words: [String], json: Bool) throws {
        let (ddc, capabilities) = try connect()
        guard let modes = PictureModes(capabilities) else { throw Failure(message: "The monitor declares no picture modes") }
        let states = pictureModeStates(modes, ddc)
        var shown = states
        if !words.isEmpty {
            let wanted = words.joined(separator: " ").lowercased()
            let exact = states.filter { $0.mode.name.lowercased() == wanted }
            let matches = exact.isEmpty ? states.filter { $0.mode.name.lowercased().contains(wanted) } : exact
            guard matches.count == 1, let chosen = matches.first?.mode else {
                let names = (matches.isEmpty ? states : matches).map(\.mode.name).joined(separator: ", ")
                throw Failure(message: matches.isEmpty ? "No picture mode '\(wanted)'; the monitor has: \(names)"
                                                       : "'\(wanted)' fits several modes: \(names)", code: 2)
            }
            guard ddc.write(chosen.set.code, chosen.set.value) else { throw Failure(message: "The monitor did not take the write") }
            // The monitor takes a moment to report the new mode.
            var on = false
            for _ in 0..<6 where !on {
                usleep(500_000)
                on = ddc.read(chosen.isOn.code).map { $0.current & 0xFF == chosen.isOn.value } ?? false
            }
            guard on else { throw Failure(message: "The monitor did not switch to \(chosen.name)") }
            shown = pictureModeStates(modes, ddc)
        }
        if json {
            printJSON(shown.map { ["name": $0.mode.name, "on": $0.on] as [String: Any] })
        } else {
            for state in shown { print("\(state.on ? "*" : " ") \(state.mode.name)") }
        }
    }

    /// One line per change; a monitor that stops answering is reported after three silent reads, as the menu does.
    private static func watch(json: Bool) throws {
        let (ddc, capabilities) = try connect()
        let own = ownInput(capabilities)
        var shown: UInt8?
        var printed = false
        var failures = 0
        while true {
            if let value = ddc.read(0x60) {
                failures = 0
                let input = UInt8(value.current & 0xFF)
                if !printed || shown != input {
                    emit(input, own: own, json: json)
                    shown = input
                    printed = true
                }
            } else {
                failures += 1
                if failures == 3 {
                    emit(nil, own: own, json: json)
                    shown = nil
                    printed = true
                }
            }
            sleep(2)
        }
    }

    private static func emit(_ input: UInt8?, own: UInt8?, json: Bool) {
        let time = ISO8601DateFormatter().string(from: Date())
        if json {
            var object: [String: Any] = input.map { inputObject($0, own: own, current: $0) } ?? ["code": NSNull()]
            object["time"] = time
            printJSON(object)
        } else {
            print(input.map { "\(describe($0))\($0 == own ? ", this Mac" : "")" } ?? "not responding")
        }
    }

    private static func config(_ words: [String], json: Bool) throws {
        guard let key = words.first else { return try showConfig(json: json) }
        let arguments = Array(words.dropFirst())
        switch key {
        case "name":
            guard let first = arguments.first else { throw Failure(message: "Usage: monitor-handoff config name <input> [text]", code: 2) }
            let code = try resolve(first, among: try knownCapabilities().inputs, own: nil)
            let name = arguments.dropFirst().joined(separator: " ")
            if name.isEmpty { defaults.removeObject(forKey: "name.\(code)") } else { defaults.set(name, forKey: "name.\(code)") }
        case "hide", "show":
            let code = try resolve(arguments.joined(separator: " "), among: try knownCapabilities().inputs, own: nil)
            defaults.set(key == "hide", forKey: "hidden.\(code)")
        case "own":
            let capabilities = try knownCapabilities()
            let text = arguments.joined(separator: " ")
            defaults.set(text.lowercased() == "auto" ? 0 : Int(try resolve(text, among: capabilities.inputs, own: nil)), forKey: "ownInput")
        case "on-lock":
            let capabilities = try knownCapabilities()
            let text = arguments.joined(separator: " ")
            let code = text.lowercased() == "keep" ? 0 : try resolve(text, among: capabilities.inputs, own: nil)
            guard code == 0 || code != ownInput(capabilities) else { throw Failure(message: "That is this Mac's own input; the monitor would not move") }
            defaults.set(Int(code), forKey: "onLockInput")
        case "match-builtin":
            defaults.set(try onOff(arguments), forKey: "matchBuiltin")
        case "login":
            let enable = try onOff(arguments)
            do {
                if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                throw Failure(message: "Open at Login did not change: \(error.localizedDescription)")
            }
        default:
            throw Failure(message: "Unknown setting '\(key)'; 'monitor-handoff help' lists them", code: 2)
        }
    }

    private static func showConfig(json: Bool) throws {
        let capabilities = try knownCapabilities()
        let picked = UInt8(clamping: defaults.integer(forKey: "ownInput"))
        let detected = Inputs.detectedOwn(among: capabilities.inputs, downstream: DDC.downstream() ?? defaults.string(forKey: "downstream"))
        let onLock = UInt8(clamping: defaults.integer(forKey: "onLockInput"))
        let match = defaults.bool(forKey: "matchBuiltin")
        let login = SMAppService.mainApp.status == .enabled
        if json {
            printJSON([
                "own": picked == 0 ? NSNull() : Int(picked),
                "detectedOwn": detected.map { Int($0) } ?? NSNull(),
                "onLock": onLock == 0 ? NSNull() : Int(onLock),
                "matchBuiltin": match,
                "login": login,
            ] as [String: Any])
            return
        }
        print("This Mac:       " + (picked == 0 ? "auto" + (detected.map { " (\(describe($0)))" } ?? "") : describe(picked)))
        print("On lock:        " + (onLock == 0 ? "keep the monitor" : "switch to \(describe(onLock))"))
        print("Match built-in: \(match ? "on" : "off")")
        print("Open at Login:  \(login ? "on" : "off")")
    }

    // MARK: The monitor

    /// The monitor's DDC channel and what it declares; the app handles one external monitor and so does this.
    private static func connect() throws -> (ddc: DDC, capabilities: Capabilities) {
        switch DDC.externalCount() {
        case 0: throw Failure(message: "No monitor is connected")
        case 1: break
        default: throw Failure(message: "Only one external monitor is supported")
        }
        let ddc = DDC()
        // The app caches the string once a launch: reading it takes seconds.
        if let string = defaults.string(forKey: "capabilities") { return (ddc, Capabilities(string)) }
        guard let string = ddc.capabilities() else {
            throw Failure(message: "The monitor does not answer. Is DDC/CI on in its menu?")
        }
        defaults.set(string, forKey: "capabilities")
        return (ddc, Capabilities(string))
    }

    /// For settings, which need the inputs but not a connected monitor.
    private static func knownCapabilities() throws -> Capabilities {
        if let string = defaults.string(forKey: "capabilities") { return Capabilities(string) }
        return try connect().capabilities
    }

    private static func currentInput(_ ddc: DDC) throws -> UInt8 {
        guard let value = read(ddc, 0x60) else { throw Failure(message: "The monitor does not answer") }
        return UInt8(value.current & 0xFF)
    }

    /// A read tried again for a moment: right after a write the monitor is busy and drops it.
    private static func read(_ ddc: DDC, _ code: UInt8) -> (current: UInt16, max: UInt16)? {
        for attempt in 0..<5 {
            if attempt > 0 { usleep(300_000) }
            if let value = ddc.read(code) { return value }
        }
        return nil
    }

    private static func ownInput(_ capabilities: Capabilities) -> UInt8? {
        Inputs.own(among: capabilities.inputs, downstream: DDC.downstream() ?? defaults.string(forKey: "downstream"))
    }

    /// Each mode with whether the monitor reports it on, the way the menu checks them.
    private static func pictureModeStates(_ modes: PictureModes, _ ddc: DDC) -> [(mode: PictureMode, on: Bool)] {
        var values: [UInt8: UInt16] = [:]
        for code in modes.codes {
            if let value = read(ddc, code) { values[code] = value.current & 0xFF }
        }
        return modes.sections.flatMap { $0.modes }.map { ($0, values[$0.isOn.code] == $0.isOn.value) }
    }

    // MARK: Names

    /// An input by what the menu calls it, by its port ("hdmi1", "DP 2"), by its number in `list`,
    /// by its code ("0x13"), or "own" for this Mac's.
    private static func resolve(_ text: String, among inputs: [UInt8], own: UInt8?) throws -> UInt8 {
        func squash(_ string: String) -> String { string.lowercased().filter { !$0.isWhitespace } }
        let wanted = squash(text)
        var matches = inputs.filter { Inputs.customName($0).map(squash) == wanted }
        if matches.isEmpty { matches = inputs.filter { squash(Inputs.label($0)) == wanted } }
        if matches.isEmpty, wanted == "own", let own { matches = [own] }
        if matches.isEmpty, let number = Int(wanted), number >= 1, number <= inputs.count { matches = [inputs[number - 1]] }
        if matches.isEmpty, wanted.hasPrefix("0x"), let code = UInt8(wanted.dropFirst(2), radix: 16), inputs.contains(code) {
            matches = [code]
        }
        guard matches.count == 1 else {
            let known = inputs.enumerated().map { "\($0 + 1) \(describe($1))" }.joined(separator: ", ")
            throw Failure(message: matches.isEmpty ? "No input '\(text)'; the monitor has: \(known)"
                                                   : "'\(text)' fits several inputs; use a code: \(matches.map(hex).joined(separator: ", "))", code: 2)
        }
        return matches[0]
    }

    /// The name the menu shows, with the port beside a custom one.
    private static func describe(_ code: UInt8) -> String {
        Inputs.customName(code) == nil ? Inputs.label(code) : "\(Inputs.name(code)) (\(Inputs.label(code)))"
    }

    private static func hex(_ code: UInt8) -> String {
        String(format: "0x%02X", code)
    }

    private static func inputObject(_ code: UInt8, own: UInt8?, current: UInt8, hidden: Bool = false) -> [String: Any] {
        var object: [String: Any] = ["code": Int(code), "port": Inputs.label(code), "current": code == current, "thisMac": code == own]
        if let name = Inputs.customName(code) { object["name"] = name }
        if hidden { object["hidden"] = Inputs.isHidden(code) }
        return object
    }

    // MARK: The app

    private static func appIsRunning() -> Bool {
        let id = Bundle.main.bundleIdentifier ?? "com.auvarov.monitor-handoff"
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.processIdentifier != getpid() }
    }

    /// Only the running app takes the display out of macOS and brings it back.
    private static func warnIfAppIsAway(target: UInt8, own: UInt8?) {
        guard let own, !appIsRunning() else { return }
        if target != own {
            warn("Monitor Handoff is not running: macOS keeps drawing on the display until it starts")
        } else if defaults.integer(forKey: "removedDisplay") != 0 {
            warn("Monitor Handoff is not running: the display it removed comes back when it starts")
        }
    }

    // MARK: Output

    private static func onOff(_ words: [String]) throws -> Bool {
        switch words.joined(separator: " ").lowercased() {
        case "on": return true
        case "off": return false
        default: throw Failure(message: "Say on or off", code: 2)
        }
    }

    private static func printJSON(_ object: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return }
        print(text)
    }

    private static func warn(_ message: String) {
        fputs("monitor-handoff: \(message)\n", stderr)
    }
}
