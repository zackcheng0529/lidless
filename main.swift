import Cocoa
import Darwin
import IOKit
import IOKit.ps
import ServiceManagement

// Lidless keeps a MacBook running with the lid shut so coding agents (Claude Code, Codex, Gemini CLI, aider…)
// can finish their work. In "While agents are working" mode it watches the agents' process trees and lets the
// Mac sleep once they've been idle for a while, so a finished job doesn't leave the Mac awake in a bag.
//
// Staying awake through a lid close needs `pmset disablesleep`, which needs root. A sudoers rule lets this user
// run exactly the pmset commands in `privilegedCommands` and nothing else.

let appName = "Lidless"
let sudoersPath = "/etc/sudoers.d/lidless"
// Bundled in Contents/Library/LaunchAgents. Turns lid-close sleep back on within a minute if Lidless dies.
let watchdog = SMAppService.agent(plistName: "com.appxtream.lidless.watchdog.plist")
let args = CommandLine.arguments
// Dry run: log every pmset call instead of making it, to try the state machine without touching power settings.
let dryRun = args.contains("--dry-run") || ProcessInfo.processInfo.environment["LIDLESS_DRY_RUN"] == "1"

// MARK: - Shell

@discardableResult
func run(_ path: String, _ arguments: [String]) -> (status: Int32, out: String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func log(_ s: String) { NSLog("\(appName): \(s)") }

// Low Power Mode is "lowpowermode" on older macOS / models and "powermode" (0 auto, 1 low, 2 high) on newer ones.
let powerKeys = ["powermode", "lowpowermode"]
let privilegedCommands: [String] = ["-a disablesleep 0", "-a disablesleep 1"] +
    powerKeys.flatMap { key in ["-a", "-b", "-c"].flatMap { src in (0...2).map { "\(src) \(key) \($0)" } } }

// Root pmset through the sudoers rule. -n never prompts; the call fails quietly if the helper isn't installed.
func pmsetRoot(_ cmd: String) {
    precondition(privilegedCommands.contains(cmd), "not in sudoers allowlist: \(cmd)")
    if dryRun { return log("[dry-run] sudo pmset \(cmd)") }
    let r = run("/usr/bin/sudo", ["-n", "/usr/bin/pmset"] + cmd.split(separator: " ").map(String.init))
    if r.status != 0 { log("sudo pmset \(cmd) failed: \(r.out.trimmingCharacters(in: .whitespacesAndNewlines))") }
}

// sleepnow and displaysleepnow don't need root.
func pmsetUser(_ cmd: String) {
    if dryRun { return log("[dry-run] pmset \(cmd)") }
    run("/usr/bin/pmset", [cmd])
}

// MARK: - Hardware state

// nil on Macs without a lid. In a dry run, LIDLESS_FAKE_LID names a file holding "closed" or "open" to stand in
// for the real lid, so the whole close → hold → sleep path can be exercised from a terminal.
func lidClosed() -> Bool? {
    if dryRun, let path = ProcessInfo.processInfo.environment["LIDLESS_FAKE_LID"],
       let s = try? String(contentsOfFile: path, encoding: .utf8) {
        return s.trimmingCharacters(in: .whitespacesAndNewlines) == "closed"
    }
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return nil }
    defer { IOObjectRelease(root) }
    return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? Bool
}
let hasLid = lidClosed() != nil

// Lid shut with an external display on is ordinary clamshell desk use; Lidless stays out of the way.
func externalDisplayActive() -> Bool {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return false }
    return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
}

// Battery percent while running on battery; nil on AC or without a battery.
func batteryPercent() -> Int? {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    guard IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String == kIOPSBatteryPowerValue else { return nil }
    for src in IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef] {
        if let d = IOPSGetPowerSourceDescription(info, src).takeUnretainedValue() as? [String: Any],
           let pct = d[kIOPSCurrentCapacityKey] as? Int { return pct }
    }
    return nil
}

// Low Power setting per power source from `pmset -g custom`, e.g. ("powermode", ["-b": 1, "-c": 0]).
struct PowerMode: Equatable {
    let key: String
    let values: [String: Int]

    static func parse(_ text: String) -> PowerMode? {
        var key: String?, source = "-c", values: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Battery Power") { source = "-b"; continue }
            if line.hasPrefix("AC Power") { source = "-c"; continue }
            let f = line.split(separator: " ")
            if f.count == 2, powerKeys.contains(String(f[0])), let v = Int(f[1]) {
                key = String(f[0])
                values[source] = v
            }
        }
        return key.map { PowerMode(key: $0, values: values) }
    }

    static func current() -> PowerMode? { parse(run("/usr/bin/pmset", ["-g", "custom"]).out) }
}

// MARK: - Agent activity

// Process names treated as coding agents. Override with:
//   defaults write com.appxtream.lidless agentNames -array claude codex …
let defaultAgentNames = ["claude", "codex", "gemini", "aider", "opencode", "cursor-agent", "amp", "goose", "qwen", "crush"]
let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "ruby"]

func basename(_ s: String) -> String { (s as NSString).lastPathComponent }

// Which agent a process is, from its executable path and first arguments. Native installs match on argv[0]
// (Claude Code's binary is named after its version, but argv[0] is "claude") or the executable; script
// installs ("node …/bin/gemini", "python3 …/bin/aider") match on the script after the interpreter.
func agentName(exe: String, argv: [String], names: Set<String>) -> String? {
    let a0 = basename(argv.first ?? ""), e = basename(exe)
    var candidates = [a0, e]
    let isInterpreter = { (n: String) in interpreters.contains(n) || n.lowercased().hasPrefix("python") }
    if (isInterpreter(a0) || isInterpreter(e)), argv.count > 1 { candidates.append(basename(argv[1])) }
    return candidates.first { names.contains($0) }
}

func allPIDs() -> [pid_t] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(n) + 64)
    let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return pids.prefix(Int(max(got, 0))).filter { $0 > 0 }
}

func parentPID(_ pid: pid_t) -> pid_t? {
    var info = proc_bsdshortinfo()
    let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
    return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size ? pid_t(info.pbsi_ppid) : nil
}

func executablePath(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
}

// The first few argv entries, from KERN_PROCARGS2 (argc, exec path, padding, argv…). Only works for our own processes.
func arguments(_ pid: pid_t, limit: Int = 3) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
    let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
    var i = 4
    while i < size && buf[i] != 0 { i += 1 } // exec path
    while i < size && buf[i] == 0 { i += 1 } // padding
    var out: [String] = []
    while out.count < min(argc, limit) && i < size {
        let start = i
        while i < size && buf[i] != 0 { i += 1 }
        out.append(String(decoding: buf[start..<i], as: UTF8.self))
        i += 1
    }
    return out
}

// CPU time in nanoseconds. Task times are in Mach ticks on Apple silicon, so convert with the timebase.
let ticksToNs: Double = { var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return Double(tb.numer) / Double(tb.denom) }()
func cpuNanoseconds(_ pid: pid_t) -> UInt64? {
    var t = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, size) == size else { return nil }
    return UInt64(Double(t.pti_total_user + t.pti_total_system) * ticksToNs)
}

// Every agent process plus all its descendants (shells, compilers, test runners), with their CPU time.
struct AgentSnapshot {
    var agents: [String: Int] = [:] // agent name → number of running instances
    var cpu: [pid_t: UInt64] = [:] // every pid in the agent trees
    var taken = Date()

    static func take(names: Set<String>) -> AgentSnapshot {
        var snap = AgentSnapshot()
        let me = getuid()
        var children: [pid_t: [pid_t]] = [:], roots: [pid_t] = []
        for pid in allPIDs() {
            if let pp = parentPID(pid) { children[pp, default: []].append(pid) }
            // Other users' processes are none of our business (and their argv is unreadable anyway).
            var info = proc_bsdshortinfo()
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdshortinfo>.size)) > 0,
                  info.pbsi_uid == me,
                  let name = agentName(exe: executablePath(pid), argv: arguments(pid), names: names) else { continue }
            snap.agents[name, default: 0] += 1
            roots.append(pid)
        }
        var queue = roots
        while let pid = queue.popLast() {
            guard snap.cpu[pid] == nil else { continue }
            snap.cpu[pid] = cpuNanoseconds(pid) ?? 0
            queue += children[pid] ?? []
        }
        return snap
    }

    // Average share of one core used by the agent trees since `earlier`. Processes that appeared since then count
    // in full; ones that exited are lost, which only ever under-reports.
    func load(since earlier: AgentSnapshot) -> Double {
        let elapsed = taken.timeIntervalSince(earlier.taken)
        guard elapsed > 0 else { return 0 }
        let ns = cpu.reduce(0.0) { sum, e in
            let before = earlier.cpu[e.key] ?? 0
            return sum + Double(e.value >= before ? e.value - before : e.value)
        }
        return ns / 1e9 / elapsed
    }

    var summary: String {
        agents.isEmpty ? "none running" : agents.sorted { $0.key < $1.key }.map { $0.value > 1 ? "\($0.key) ×\($0.value)" : $0.key }.joined(separator: ", ")
    }
}

// MARK: - Policy

enum StayAwake: String { case always, agents }

struct Settings {
    let d = UserDefaults.standard
    // integer/double/bool(forKey:) also accept strings, as set by `defaults write … -string` or `-key value` arguments.
    func int(_ k: String, _ fallback: Int) -> Int { d.object(forKey: k) == nil ? fallback : d.integer(forKey: k) }
    func bool(_ k: String, _ fallback: Bool) -> Bool { d.object(forKey: k) == nil ? fallback : d.bool(forKey: k) }
    var enabled: Bool { bool("enabled", true) }
    var mode: StayAwake { StayAwake(rawValue: d.string(forKey: "mode") ?? "") ?? .agents }
    var idleMinutes: Int { max(1, int("idleMinutes", 5)) }
    var busyLoad: Double { d.object(forKey: "busyLoad") == nil ? 0.03 : d.double(forKey: "busyLoad") } // 3% of one core
    var minBattery: Int { int("minBattery", 15) }
    var lowPower: Bool { bool("lowPower", true) }
    var awakeWhenLocked: Bool { bool("awakeWhenLocked", true) }
    var agentNames: Set<String> { Set(d.stringArray(forKey: "agentNames") ?? defaultAgentNames) }
}

// Why a lid-closed Mac should go to sleep now, or nil to keep it running.
func sleepReason(thermal: ProcessInfo.ThermalState, battery: Int?, minBattery: Int,
                 mode: StayAwake, idleFor: TimeInterval, idleMinutes: Int) -> String? {
    if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return "too hot" }
    if let b = battery, minBattery > 0, b < minBattery { return "battery at \(b)%" }
    if mode == .agents, idleFor >= TimeInterval(idleMinutes * 60) { return "agents idle \(idleMinutes) min" }
    return nil
}

// MARK: - Menu bar glyphs

// 18 pt template images: a closed laptop seen side-on, with the "awake" light above it.
let lidBody = "<rect x='2' y='12.25' width='14' height='2.5' rx='1.25'/><rect x='3.5' y='9.5' width='11' height='1.75' rx='0.85'/>"
let glyphSVG: [String: String] = [
    "on": "<g fill='black'>\(lidBody)<circle cx='9' cy='4.75' r='2.4'/></g>",
    "off": "<g fill='none' stroke='black' stroke-width='1.2'>\(lidBody)</g>",
    "setup": "<g fill='none' stroke='black' stroke-width='1.2'>\(lidBody)<circle cx='9' cy='4.75' r='2'/></g>",
]
let glyphs: [String: NSImage] = glyphSVG.mapValues { body in
    let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 18 18' width='18' height='18'>\(body)</svg>"
    let img = NSImage(data: Data(svg.utf8)) ?? NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil)!
    img.size = NSSize(width: 18, height: 18)
    img.isTemplate = true
    return img
}

// MARK: - Restore

// Puts back the Low Power setting saved when the lid closed. Saved in defaults so it survives a crash.
func restorePowerMode() {
    guard let saved = UserDefaults.standard.dictionary(forKey: "savedPowerMode") as? [String: Int],
          let key = PowerMode.current()?.key else { return }
    for (source, value) in saved.sorted(by: { $0.key < $1.key }) { pmsetRoot("\(source) \(key) \(value)") }
    UserDefaults.standard.removeObject(forKey: "savedPowerMode")
}

func restoreAll() {
    pmsetRoot("-a disablesleep 0")
    restorePowerMode()
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = Settings()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let agentsLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let installItem = NSMenuItem(title: "Install helper (admin)…", action: #selector(installHelper), keyEquivalent: "")
    let enabledItem = NSMenuItem(title: "Keep running when lid closed", action: #selector(toggleEnabled), keyEquivalent: "")
    let modeItem = NSMenuItem(title: "Stay awake", action: nil, keyEquivalent: "")
    let idleItem = NSMenuItem(title: "Sleep when agents idle for", action: nil, keyEquivalent: "")
    let lowPowerItem = NSMenuItem(title: "Low Power Mode when lid closed", action: #selector(toggleLowPower), keyEquivalent: "")
    let lockedItem = NSMenuItem(title: "Keep running when screen locked", action: #selector(toggleLocked), keyEquivalent: "")
    let batteryItem = NSMenuItem(title: "Sleep when battery below", action: nil, keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")
    let removeItem = NSMenuItem(title: "Remove helper…", action: #selector(removeHelper), keyEquivalent: "")

    var helperInstalled = FileManager.default.fileExists(atPath: sudoersPath)
    let powerKey = PowerMode.current()?.key
    var sessionActive = true, screenLocked = false
    var closed = false, deskMode = false
    var sleptFor: String? // set when Lidless put the Mac to sleep; cleared when the lid opens
    var snapshot: AgentSnapshot?
    var lastBusy = Date()
    var signalSources: [DispatchSourceSignal] = []

    var armed: Bool { settings.enabled && hasLid && sessionActive && !(screenLocked && !settings.awakeWhenLocked) }
    var holding: Bool { armed && closed && !deskMode && sleptFor == nil }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        observeSession()
        // `kill` and launchctl send SIGTERM, which skips applicationWillTerminate. Catch it so sleep comes back.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { restoreAll(); exit(0) }
            src.resume()
            signalSources.append(src)
        }
        restorePowerMode() // left over from a crash with the lid closed
        if helperInstalled && !dryRun { try? watchdog.register() }
        if dryRun { log("dry run: pmset changes are logged, not made") }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.sampleAgents() }
        sampleAgents()
        apply()
    }

    func applicationWillTerminate(_ n: Notification) { restoreAll() }

    func observeSession() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = false; self?.apply()
        }
        ws.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = true; self?.apply()
        }
        ws.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in restoreAll() }
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = true; self?.apply()
        }
        dn.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = false; self?.apply()
        }
    }

    // Lid-close sleeps instantly, so disablesleep has to be on before the lid closes. While armed that also stops
    // idle sleep with the lid open; display sleep still works.
    func apply() {
        // After Lidless slept the Mac, sleep stays allowed until the lid or display setup changes.
        pmsetRoot(armed && sleptFor == nil ? "-a disablesleep 1" : "-a disablesleep 0")
        if !armed {
            restorePowerMode()
            // Re-enabling sleep with the lid already shut doesn't sleep the Mac by itself.
            if closed && !deskMode && sleptFor == nil { pmsetUser("sleepnow") }
        }
        refreshUI()
    }

    func tick() {
        let nowClosed = lidClosed() ?? false
        let nowDesk = nowClosed && externalDisplayActive()
        if nowClosed != closed || nowDesk != deskMode {
            closed = nowClosed
            deskMode = nowDesk
            // Re-arm after any sleep Lidless triggered. Covers an external display being plugged in and removed with
            // the lid still shut: the next hold starts fresh, with its cutoffs and idle countdown running again.
            sleptFor = nil
            if holding {
                lastBusy = Date() // the idle countdown starts when the lid closes
                if settings.lowPower { lowPowerOn() }
                pmsetUser("displaysleepnow")
                log("lid closed, holding awake (\(settings.mode == .agents ? "while agents work" : "always"))")
            } else if armed {
                restorePowerMode()
                apply()
            }
            refreshUI()
        }
        guard holding else { return }
        let idleFor = Date().timeIntervalSince(lastBusy)
        if let why = sleepReason(thermal: ProcessInfo.processInfo.thermalState, battery: batteryPercent(),
                                 minBattery: settings.minBattery, mode: settings.mode,
                                 idleFor: idleFor, idleMinutes: settings.idleMinutes) {
            log("sleeping: \(why)")
            sleptFor = why
            pmsetRoot("-a disablesleep 0")
            pmsetUser("sleepnow")
            refreshUI()
        }
    }

    func sampleAgents() {
        let now = AgentSnapshot.take(names: settings.agentNames)
        if let before = snapshot, now.load(since: before) >= settings.busyLoad { lastBusy = now.taken }
        snapshot = now
        agentsLine.title = "Agents: \(now.summary)"
    }

    // Saves the per-source Low Power setting once, then turns Low Power on everywhere.
    func lowPowerOn() {
        guard let cur = PowerMode.current(), UserDefaults.standard.dictionary(forKey: "savedPowerMode") == nil else { return }
        UserDefaults.standard.set(cur.values, forKey: "savedPowerMode")
        pmsetRoot("-a \(cur.key) 1")
    }

    // MARK: Menu

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        agentsLine.isEnabled = false
        modeItem.submenu = choices([("Always", StayAwake.always.rawValue), ("While agents are working", StayAwake.agents.rawValue)],
                                   action: #selector(setMode))
        idleItem.submenu = choices([2, 5, 10, 20, 30].map { ("\($0) minutes", $0) }, action: #selector(setIdle))
        batteryItem.submenu = choices([("Off", 0), ("10%", 10), ("15%", 15), ("20%", 20), ("30%", 30)], action: #selector(setBattery))
        for i in [statusLine, agentsLine] { menu.addItem(i) }
        menu.addItem(.separator())
        for i in [installItem, enabledItem, modeItem, idleItem] { i.target = self; menu.addItem(i) }
        menu.addItem(.separator())
        for i in [lowPowerItem, lockedItem, batteryItem, loginItem] { i.target = self; menu.addItem(i) }
        menu.addItem(.separator())
        removeItem.target = self
        menu.addItem(removeItem)
        menu.addItem(NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
    }

    func choices<T>(_ options: [(String, T)], action: Selector) -> NSMenu {
        let m = NSMenu()
        for (title, value) in options {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.representedObject = value
            i.target = self
            m.addItem(i)
        }
        return m
    }

    func menuWillOpen(_ menu: NSMenu) {
        sampleAgents()
        refreshUI()
    }

    func refreshUI() {
        let ready = helperInstalled || !hasLid
        let s = settings
        statusLine.title = !hasLid ? "This Mac has no lid — nothing to do"
            : !ready ? "Setup needed: install the helper"
            : !s.enabled ? "Off: closing the lid sleeps the Mac"
            : !armed ? "Paused: screen locked"
            : s.mode == .agents ? "On: closing the lid keeps agents running" : "On: closing the lid keeps the Mac running"
        if dryRun { statusLine.title += " (dry run)" }
        installItem.isHidden = ready
        removeItem.isHidden = !helperInstalled
        enabledItem.state = s.enabled ? .on : .off
        for i in [enabledItem, modeItem, idleItem, lowPowerItem, lockedItem, batteryItem] { i.isEnabled = hasLid }
        idleItem.isHidden = s.mode != .agents
        lowPowerItem.isHidden = powerKey == nil
        lowPowerItem.state = s.lowPower ? .on : .off
        lockedItem.state = s.awakeWhenLocked ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        mark(modeItem, s.mode.rawValue)
        mark(idleItem, s.idleMinutes)
        mark(batteryItem, s.minBattery)
        let glyph = !ready ? "setup" : armed ? "on" : "off"
        item.button?.image = glyphs[glyph]
        item.button?.setAccessibilityLabel("\(appName): \(statusLine.title)")
        item.button?.toolTip = sleptFor.map { "Slept the Mac: \($0)" } ?? statusLine.title
    }

    func mark<T: Equatable>(_ parent: NSMenuItem, _ value: T) {
        parent.submenu?.items.forEach { $0.state = ($0.representedObject as? T) == value ? .on : .off }
    }

    // MARK: Actions

    @objc func toggleEnabled() { settings.d.set(!settings.enabled, forKey: "enabled"); apply() }
    @objc func toggleLowPower() { settings.d.set(!settings.lowPower, forKey: "lowPower"); refreshUI() }
    @objc func toggleLocked() { settings.d.set(!settings.awakeWhenLocked, forKey: "awakeWhenLocked"); apply() }
    @objc func setMode(_ sender: NSMenuItem) { settings.d.set(sender.representedObject, forKey: "mode"); refreshUI() }
    @objc func setIdle(_ sender: NSMenuItem) { settings.d.set(sender.representedObject, forKey: "idleMinutes"); refreshUI() }
    @objc func setBattery(_ sender: NSMenuItem) { settings.d.set(sender.representedObject, forKey: "minBattery"); refreshUI() }

    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        do { try svc.status == .enabled ? svc.unregister() : svc.register() } catch { log("launch at login: \(error)") }
        if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        refreshUI()
    }

    func confirm(_ title: String, _ detail: String, _ button: String) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true) // accessory apps aren't frontmost; the alert would open behind
        return a.runModal() == .alertFirstButtonReturn
    }

    func admin(_ shell: String) -> Bool {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&err)
        if let err { log("admin command failed: \(err)") }
        return err == nil
    }

    @objc func installHelper() {
        guard confirm("Install the \(appName) helper?",
                      "Adds \(sudoersPath), letting \(NSUserName()) run only these commands without a password:\n\n" +
                      "pmset disablesleep 0|1\npmset powermode / lowpowermode 0–2",
                      "Install") else { return }
        let rule = "\(NSUserName()) ALL=(root) NOPASSWD: " + privilegedCommands.map { "/usr/bin/pmset \($0)" }.joined(separator: ", ") + "\n"
        let tmp = NSTemporaryDirectory() + "lidless.sudoers"
        do { try rule.write(toFile: tmp, atomically: true, encoding: .utf8) } catch { return log("write sudoers: \(error)") }
        // visudo validates before install; a broken sudoers file would lock the user out of sudo.
        _ = admin("/usr/sbin/visudo -cf '\(tmp)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp)' '\(sudoersPath)'")
        try? FileManager.default.removeItem(atPath: tmp)
        helperInstalled = FileManager.default.fileExists(atPath: sudoersPath)
        if helperInstalled { try? watchdog.register() }
        apply()
    }

    @objc func removeHelper() {
        guard confirm("Remove the \(appName) helper?",
                      "Closing the lid will sleep the Mac again. You can reinstall the helper from this menu.",
                      "Remove") else { return }
        restoreAll() // while sudo still allows it
        guard admin("/bin/rm -f '\(sudoersPath)'") else { return }
        try? watchdog.unregister()
        helperInstalled = FileManager.default.fileExists(atPath: sudoersPath)
        refreshUI()
    }
}

// MARK: - Command line

if args.contains("--selftest") {
    precondition(sleepReason(thermal: .nominal, battery: nil, minBattery: 15, mode: .always, idleFor: 9999, idleMinutes: 5) == nil)
    precondition(sleepReason(thermal: .serious, battery: nil, minBattery: 15, mode: .always, idleFor: 0, idleMinutes: 5) == "too hot")
    precondition(sleepReason(thermal: .fair, battery: 14, minBattery: 15, mode: .always, idleFor: 0, idleMinutes: 5) == "battery at 14%")
    precondition(sleepReason(thermal: .fair, battery: 15, minBattery: 15, mode: .always, idleFor: 0, idleMinutes: 5) == nil)
    precondition(sleepReason(thermal: .nominal, battery: 3, minBattery: 0, mode: .always, idleFor: 0, idleMinutes: 5) == nil)
    precondition(sleepReason(thermal: .nominal, battery: nil, minBattery: 15, mode: .agents, idleFor: 299, idleMinutes: 5) == nil)
    precondition(sleepReason(thermal: .nominal, battery: nil, minBattery: 15, mode: .agents, idleFor: 300, idleMinutes: 5) == "agents idle 5 min")
    precondition(sleepReason(thermal: .critical, battery: 5, minBattery: 15, mode: .agents, idleFor: 999, idleMinutes: 5) == "too hot")

    precondition(PowerMode.parse("Battery Power:\n lowpowermode         1\nAC Power:\n lowpowermode         0\n") == PowerMode(key: "lowpowermode", values: ["-b": 1, "-c": 0]))
    precondition(PowerMode.parse("AC Power:\n powermode 2\n") == PowerMode(key: "powermode", values: ["-c": 2]))
    precondition(PowerMode.parse("AC Power:\n sleep 1\n") == nil)
    precondition(privilegedCommands.contains("-b powermode 2") && privilegedCommands.contains("-a disablesleep 1"))
    precondition(!privilegedCommands.contains { $0.contains("sleepnow") })

    let names = Set(defaultAgentNames)
    precondition(agentName(exe: "/Users/x/.local/share/claude/versions/2.1.310", argv: ["claude"], names: names) == "claude")
    precondition(agentName(exe: "/opt/homebrew/bin/codex", argv: ["codex", "exec"], names: names) == "codex")
    precondition(agentName(exe: "/opt/homebrew/bin/node", argv: ["node", "/opt/homebrew/bin/gemini"], names: names) == "gemini")
    precondition(agentName(exe: "/Library/Python.framework/Python.app/Contents/MacOS/Python", argv: ["/usr/local/bin/python3.12", "/usr/local/bin/aider"], names: names) == "aider")
    precondition(agentName(exe: "/opt/homebrew/bin/node", argv: ["node", "server.js"], names: names) == nil)
    precondition(agentName(exe: "/Applications/Claude.app/Contents/MacOS/Claude", argv: ["/Applications/Claude.app/Contents/MacOS/Claude"], names: names) == nil)

    var a = AgentSnapshot(), b = AgentSnapshot()
    a.cpu = [1: 1_000_000_000, 2: 0]
    b.cpu = [1: 1_500_000_000, 3: 250_000_000] // pid 1 used 0.5 s, pid 3 is new with 0.25 s, pid 2 exited
    a.taken = b.taken.addingTimeInterval(-1)
    precondition(abs(b.load(since: a) - 0.75) < 1e-9)
    precondition(Set(glyphs.keys) == ["on", "off", "setup"])
    print("Self-test passed.")
    print("This Mac: lid \(hasLid ? (lidClosed() == true ? "closed" : "open") : "none"), external display \(externalDisplayActive() ? "yes" : "no"), " +
          "power setting \(PowerMode.current()?.key ?? "none"), battery \(batteryPercent().map { "\($0)%" } ?? "on AC"), " +
          "helper \(FileManager.default.fileExists(atPath: sudoersPath) ? "installed" : "not installed")")
    exit(0)
}

// `Lidless --agents [seconds]`: show which agents are running and how busy their process trees are.
if let i = args.firstIndex(of: "--agents") {
    let seconds = (i + 1 < args.count ? Double(args[i + 1]) : nil) ?? 10
    let names = Settings().agentNames
    let first = AgentSnapshot.take(names: names)
    print("Agents: \(first.summary) (\(first.cpu.count) processes in their trees). Measuring for \(Int(seconds)) s…")
    Thread.sleep(forTimeInterval: seconds)
    let second = AgentSnapshot.take(names: names)
    let load = second.load(since: first)
    print(String(format: "Load: %.1f%% of one core → %@ (busy threshold %.1f%%)", load * 100,
                 load >= Settings().busyLoad ? "busy" : "idle", Settings().busyLoad * 100))
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
