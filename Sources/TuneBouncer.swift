// TuneBouncer: closes Apple Music (and old iTunes) the moment it starts.
//
// One executable, two modes:
//   - no arguments: the agent. Run at login by its LaunchAgent. Watches app
//     launches, closes Music at once, and shows a menu-bar icon if that setting is on.
//   - a verb (on, off, status, set, get, log, sweep, selftest, version): the
//     command-line tool. It reads and writes the same settings the agent uses.
//
// Settings live in one place: the preferences domain com.captaincodeau.tunebouncer
// (see `defaults read com.captaincodeau.tunebouncer`). The command-line tool writes
// them, then posts a notification so a running agent picks them up at once.
//
// Why closes are forced, at once: a polite quit lets Music start playing first.
// Why three ways to catch a start: willLaunch may not fire for every launch (for
// example one asked for by macOS's media-key service), so didLaunch and sweeps
// (at agent start, and whenever TuneBouncer is switched back on) cover a miss.

import AppKit
import Foundation
import os.log

let appID = "com.captaincodeau.tunebouncer"
let tbVersion = "0.1.0"
let changedNote = Notification.Name("com.captaincodeau.tunebouncer.settings-changed")
let showIconNote = Notification.Name("com.captaincodeau.tunebouncer.show-icon")
let sweepNote = Notification.Name("com.captaincodeau.tunebouncer.sweep")

/// The apps TuneBouncer closes.
let targetBundleIDs: Set<String> = ["com.apple.Music", "com.apple.iTunes"]

func isTarget(_ bundleID: String?) -> Bool {
    guard let id = bundleID else { return false }
    return targetBundleIDs.contains(id)
}

// MARK: - Settings

enum LogLevel: String, CaseIterable {
    case off, quits, detailed
}

/// Parses on/off style words. Returns nil for anything else.
func parseBool(_ s: String) -> Bool? {
    switch s.lowercased() {
    case "on", "true", "yes", "1", "show", "shown": return true
    case "off", "false", "no", "0", "hide", "hidden": return false
    default: return nil
    }
}

struct Settings {
    let domain: String
    init(domain: String = appID) { self.domain = domain }

    static let keys = ["enabled", "menuBarIcon", "logLevel", "replacementApp"]

    private func raw(_ key: String) -> Any? {
        CFPreferencesAppSynchronize(domain as CFString)
        return CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }

    private func write(_ key: String, _ value: Any?) {
        CFPreferencesSetAppValue(key as CFString, value as CFPropertyList?, domain as CFString)
        CFPreferencesAppSynchronize(domain as CFString)
    }

    var enabled: Bool {
        get { (raw("enabled") as? Bool) ?? true }
        nonmutating set { write("enabled", newValue) }
    }
    var menuBarIcon: Bool {
        get { (raw("menuBarIcon") as? Bool) ?? true }
        nonmutating set { write("menuBarIcon", newValue) }
    }
    var logLevel: LogLevel {
        get { LogLevel(rawValue: (raw("logLevel") as? String) ?? "") ?? .quits }
        nonmutating set { write("logLevel", newValue.rawValue) }
    }
    /// A bundle id (com.example.App) or an app path; empty means off.
    var replacementApp: String {
        get { (raw("replacementApp") as? String) ?? "" }
        nonmutating set { write("replacementApp", newValue.isEmpty ? nil : newValue) }
    }

    func get(_ key: String) -> String? {
        switch key {
        case "enabled": return enabled ? "on" : "off"
        case "menuBarIcon": return menuBarIcon ? "on" : "off"
        case "logLevel": return logLevel.rawValue
        case "replacementApp": return replacementApp
        default: return nil
        }
    }

    /// Sets a key from text. Returns an error message, or nil when it worked.
    func set(_ key: String, _ value: String) -> String? {
        switch key {
        case "enabled", "menuBarIcon":
            guard let b = parseBool(value) else { return "\(key) takes on or off, not '\(value)'" }
            if key == "enabled" { enabled = b } else { menuBarIcon = b }
        case "logLevel":
            guard let l = LogLevel(rawValue: value.lowercased()) else {
                return "logLevel takes off, quits or detailed, not '\(value)'"
            }
            logLevel = l
        case "replacementApp":
            let v = (value == "off" || value == "none") ? "" : value
            replacementApp = v
        default:
            return "unknown setting '\(key)'; settings: \(Settings.keys.joined(separator: ", "))"
        }
        return nil
    }

    /// Removes every setting (used by --uninstall --purge and the selftest).
    func purge() {
        for k in Settings.keys { write(k, nil) }
    }
}

// MARK: - Log

func logDirectory() -> URL {
    if let d = ProcessInfo.processInfo.environment["TUNEBOUNCER_LOG_DIR"], !d.isEmpty {
        return URL(fileURLWithPath: d)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/TuneBouncer")
}

final class EventLog {
    let file: URL
    let maxBytes: Int
    let oslog = OSLog(subsystem: appID, category: "events")

    init(directory: URL = logDirectory(), maxBytes: Int = 1_000_000) {
        self.file = directory.appendingPathComponent("tunebouncer.log")
        self.maxBytes = maxBytes
    }

    static func stamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
        return f.string(from: date)
    }

    /// Writes one line to the file and to the system log.
    func write(_ message: String) {
        os_log("%{public}@", log: oslog, type: .default, message)
        let line = "\(EventLog.stamp()) \(message)\n"
        let fm = FileManager.default
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > maxBytes {
            let old = file.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: file, to: old)
        }
        if !fm.fileExists(atPath: file.path) {
            fm.createFile(atPath: file.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            h.closeFile()
        }
    }

    func tail(_ n: Int) -> [String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        return Array(lines.suffix(n))
    }
}

// MARK: - Process facts (for the detailed log)

func parentPID(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}

func processName(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard n > 0 else { return "pid \(pid)" }
    return (String(cString: buf) as NSString).lastPathComponent
}

// MARK: - The bouncer

/// What happened to one target app. Kept apart from AppKit so it can be tested.
func describeClose(event: String, bundleID: String, pid: pid_t, level: LogLevel,
                   parent: String?, frontmost: String?) -> String? {
    switch level {
    case .off: return nil
    case .quits: return "closed \(bundleID) (pid \(pid))"
    case .detailed:
        return "closed \(bundleID) (pid \(pid)) on \(event); parent: \(parent ?? "unknown"); frontmost app: \(frontmost ?? "none")"
    }
}

final class Bouncer {
    let settings: Settings
    let log: EventLog

    init(settings: Settings = Settings(), log: EventLog = EventLog()) {
        self.settings = settings
        self.log = log
    }

    /// Closes one app forcibly. Returns true when it was a target.
    @discardableResult
    func bounce(_ app: NSRunningApplication?, bundleID: String?, pid: pid_t, event: String) -> Bool {
        guard isTarget(bundleID ?? app?.bundleIdentifier) else { return false }
        guard settings.enabled else { return false }
        let id = bundleID ?? app?.bundleIdentifier ?? "?"
        var done = app?.forceTerminate() ?? false
        if !done && pid > 0 {
            done = kill(pid, SIGKILL) == 0
        }
        let level = settings.logLevel
        if level != .off {
            let parent = level == .detailed ? parentPID(of: pid).map(processName) : nil
            let front = level == .detailed ? NSWorkspace.shared.frontmostApplication?.localizedName : nil
            if var msg = describeClose(event: event, bundleID: id, pid: pid, level: level,
                                       parent: parent, frontmost: front) {
                if !done { msg = "could not close \(id) (pid \(pid)) on \(event)" }
                log.write(msg)
            }
        }
        if done && event != "sweep" { openReplacement() }
        return true
    }

    /// Closes every target app already running. Returns how many it closed.
    @discardableResult
    func sweep(reason: String) -> Int {
        guard settings.enabled else { return 0 }
        var n = 0
        for id in targetBundleIDs {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                if bounce(app, bundleID: id, pid: app.processIdentifier, event: "sweep") { n += 1 }
            }
        }
        if settings.logLevel == .detailed { log.write("sweep (\(reason)): \(n) closed") }
        return n
    }

    func openReplacement() {
        let r = settings.replacementApp
        guard !r.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = r.contains("/") ? [r] : ["-b", r]
        do { try p.run() } catch { log.write("could not open replacement app \(r): \(error.localizedDescription)") }
    }
}

// MARK: - The agent

final class Agent: NSObject, NSApplicationDelegate {
    let settings = Settings()
    let bouncer = Bouncer()
    var statusItem: NSStatusItem?
    var lastEnabled = true

    func applicationDidFinishLaunching(_ n: Notification) {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(appEvent(_:)),
                       name: NSWorkspace.willLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appEvent(_:)),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(settingsChanged), name: changedNote, object: nil)
        dnc.addObserver(self, selector: #selector(showIcon), name: showIconNote, object: nil)
        dnc.addObserver(self, selector: #selector(sweepAsked), name: sweepNote, object: nil)

        lastEnabled = settings.enabled
        if settings.logLevel == .detailed {
            bouncer.log.write("agent started, version \(tbVersion), \(lastEnabled ? "on" : "off")")
        }
        bouncer.sweep(reason: "agent start")
        refreshIcon()
    }

    @objc func appEvent(_ n: Notification) {
        let info = n.userInfo ?? [:]
        let app = info[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let id = (info["NSApplicationBundleIdentifier"] as? String) ?? app?.bundleIdentifier
        let pid = app?.processIdentifier
            ?? (info["NSApplicationProcessIdentifier"] as? NSNumber)?.int32Value ?? 0
        let event = n.name == NSWorkspace.willLaunchApplicationNotification ? "willLaunch" : "didLaunch"
        bouncer.bounce(app, bundleID: id, pid: pid, event: event)
    }

    @objc func settingsChanged() {
        let now = settings.enabled
        if now && !lastEnabled { bouncer.sweep(reason: "switched on") }
        lastEnabled = now
        refreshIcon()
    }

    @objc func showIcon() {
        settings.menuBarIcon = true
        refreshIcon()
    }

    @objc func sweepAsked() { bouncer.sweep(reason: "asked from the command line") }

    // Menu bar

    func refreshIcon() {
        guard settings.menuBarIcon else {
            if let s = statusItem { NSStatusBar.system.removeStatusItem(s); statusItem = nil }
            return
        }
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        }
        let on = settings.enabled
        if let button = statusItem?.button {
            let symbol = on ? "hand.raised.fill" : "hand.raised.slash"
            if #available(macOS 11.0, *),
               let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "TuneBouncer") {
                img.isTemplate = true
                button.image = img
                button.title = ""
            } else {
                button.title = on ? "TB" : "tb"
            }
            button.toolTip = "TuneBouncer is \(on ? "on" : "off")"
        }
        statusItem?.menu = buildMenu()
    }

    func buildMenu() -> NSMenu {
        let m = NSMenu()
        let on = settings.enabled
        let head = NSMenuItem(title: "TuneBouncer \(tbVersion): \(on ? "on" : "off")", action: nil, keyEquivalent: "")
        head.isEnabled = false
        m.addItem(head)
        m.addItem(item(on ? "Turn off" : "Turn on", #selector(toggle)))
        m.addItem(.separator())
        let logMenu = NSMenu()
        for l in LogLevel.allCases {
            let i = item(l.rawValue.capitalized, #selector(pickLogLevel(_:)))
            i.representedObject = l.rawValue
            i.state = settings.logLevel == l ? .on : .off
            logMenu.addItem(i)
        }
        let logItem = NSMenuItem(title: "Log level", action: nil, keyEquivalent: "")
        logItem.submenu = logMenu
        m.addItem(logItem)
        m.addItem(item("Open log", #selector(openLog)))
        m.addItem(.separator())
        m.addItem(item("Hide this icon", #selector(hideIcon)))
        m.addItem(item("Quit until next login", #selector(quit)))
        return m
    }

    func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func toggle() { settings.enabled = !settings.enabled; settingsChanged() }
    @objc func pickLogLevel(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? String, let l = LogLevel(rawValue: v) { settings.logLevel = l }
        refreshIcon()
    }
    @objc func openLog() {
        if !FileManager.default.fileExists(atPath: bouncer.log.file.path) { bouncer.log.write("log opened") }
        NSWorkspace.shared.open(bouncer.log.file)
    }
    @objc func hideIcon() {
        settings.menuBarIcon = false
        refreshIcon()
        bouncer.log.write("menu-bar icon hidden; show it again with: tunebouncer set menuBarIcon on")
    }
    @objc func quit() { NSApp.terminate(nil) }
}

// MARK: - Command line

func say(_ s: String) { print(s) }
func fail(_ s: String) -> Never {
    FileHandle.standardError.write("tunebouncer: \(s)\n".data(using: .utf8)!)
    exit(2)
}

func notifyAgent(_ name: Notification.Name) {
    DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
}

func agentPIDs() -> [pid_t] {
    NSRunningApplication.runningApplications(withBundleIdentifier: appID)
        .map { $0.processIdentifier }
        .filter { $0 != getpid() }
}

func jsonString(_ s: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: [s], options: [])
    let text = String(data: data, encoding: .utf8)!
    return String(text.dropFirst().dropLast())
}

func usage() -> String {
    """
    TuneBouncer \(tbVersion): closes Apple Music the moment it starts.

    tunebouncer on | off          switch it on or off (stays installed)
    tunebouncer status [--json]   on or off, settings, agent running, recent closes
    tunebouncer get [KEY]         show one setting, or all
    tunebouncer set KEY VALUE     change a setting:
        enabled         on | off                     (on)
        menuBarIcon     on | off                     (on)
        logLevel        off | quits | detailed       (quits)
        replacementApp  bundle id or app path | off  (off)
    tunebouncer log [N]           the last N log lines (10)
    tunebouncer sweep             close Music now if it is running
    tunebouncer selftest          check the parts that need no running Music
    tunebouncer version

    Install, uninstall and build: bin/tunebouncer --install | --uninstall [--purge]
    """
}

func runCLI(_ args: [String]) -> Int32 {
    let s = Settings()
    let verb = args[0]
    switch verb {
    case "on", "off":
        s.enabled = verb == "on"
        notifyAgent(changedNote)
        say("tunebouncer: \(verb)")
        if agentPIDs().isEmpty { say("note: the agent is not running, so nothing is watching; run: bin/tunebouncer --install") }
    case "status":
        let pids = agentPIDs()
        let recent = EventLog().tail(5)
        if args.dropFirst().contains("--json") {
            let lines = recent.map(jsonString).joined(separator: ", ")
            say("""
            {"version": "\(tbVersion)", "enabled": \(s.enabled), "agentRunning": \(!pids.isEmpty), \
            "menuBarIcon": \(s.menuBarIcon), "logLevel": "\(s.logLevel.rawValue)", \
            "replacementApp": \(jsonString(s.replacementApp)), "logFile": \(jsonString(EventLog().file.path)), \
            "recent": [\(lines)]}
            """)
        } else {
            say("TuneBouncer \(tbVersion): \(s.enabled ? "on" : "off")")
            say("agent: \(pids.isEmpty ? "NOT running" : "running (pid \(pids.map(String.init).joined(separator: ", ")))")")
            for k in Settings.keys { say("\(k): \(s.get(k) ?? "")") }
            say("log: \(EventLog().file.path)")
            say(recent.isEmpty ? "recent: none" : "recent (newest last):")
            for l in recent { say("  \(l)") }
        }
        return pids.isEmpty ? 1 : 0
    case "get":
        if args.count > 1 {
            guard let v = s.get(args[1]) else { fail("unknown setting '\(args[1])'") }
            say(v)
        } else {
            for k in Settings.keys { say("\(k): \(s.get(k) ?? "")") }
        }
    case "set":
        guard args.count == 3 else { fail("usage: tunebouncer set KEY VALUE") }
        if let err = s.set(args[1], args[2]) { fail(err) }
        notifyAgent(changedNote)
        say("\(args[1]): \(s.get(args[1]) ?? "")")
    case "log":
        let n = args.count > 1 ? Int(args[1]) ?? 10 : 10
        for l in EventLog().tail(n) { say(l) }
    case "sweep":
        if agentPIDs().isEmpty {
            let n = Bouncer().sweep(reason: "command line")
            say("closed \(n)")
        } else {
            notifyAgent(sweepNote)
            say("asked the agent to sweep")
        }
    case "selftest":
        return selftest()
    case "version", "--version":
        say(tbVersion)
    case "help", "--help", "-h":
        say(usage())
    default:
        FileHandle.standardError.write((usage() + "\n").data(using: .utf8)!)
        return 2
    }
    return 0
}

// MARK: - Selftest

func selftest() -> Int32 {
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        say("\(ok ? "ok  " : "FAIL") \(what)")
        if !ok { failures += 1 }
    }

    check(isTarget("com.apple.Music"), "Music is a target")
    check(isTarget("com.apple.iTunes"), "iTunes is a target")
    check(!isTarget("com.spotify.client"), "Spotify is not a target")
    check(!isTarget(nil), "an app with no bundle id is not a target")

    check(parseBool("on") == true && parseBool("OFF") == false && parseBool("maybe") == nil, "on/off words parse")

    let domain = "\(appID).selftest.\(getpid())"
    let t = Settings(domain: domain)
    t.purge()
    check(t.enabled && t.menuBarIcon && t.logLevel == .quits && t.replacementApp.isEmpty, "defaults: on, icon on, quits, no replacement")
    check(t.set("enabled", "off") == nil && !t.enabled, "set enabled off")
    check(t.set("logLevel", "detailed") == nil && t.logLevel == .detailed, "set logLevel detailed")
    check(t.set("logLevel", "loud") != nil && t.logLevel == .detailed, "a bad logLevel is refused and changes nothing")
    check(t.set("menuBarIcon", "hide") == nil && !t.menuBarIcon, "set menuBarIcon hide")
    check(t.set("replacementApp", "com.example.Player") == nil && t.replacementApp == "com.example.Player", "set replacementApp")
    check(t.set("replacementApp", "off") == nil && t.replacementApp.isEmpty, "replacementApp off clears it")
    check(t.set("colour", "red") != nil, "an unknown setting is refused")
    t.purge()
    check(t.enabled && t.logLevel == .quits, "purge returns to defaults")

    check(describeClose(event: "didLaunch", bundleID: "com.apple.Music", pid: 42, level: .off, parent: nil, frontmost: nil) == nil,
          "logLevel off writes nothing")
    check(describeClose(event: "didLaunch", bundleID: "com.apple.Music", pid: 42, level: .quits, parent: "launchd", frontmost: "Mail")
          == "closed com.apple.Music (pid 42)", "logLevel quits writes one short line")
    let d = describeClose(event: "willLaunch", bundleID: "com.apple.Music", pid: 42, level: .detailed, parent: "launchd", frontmost: "Mail") ?? ""
    check(d.contains("willLaunch") && d.contains("launchd") && d.contains("Mail"), "logLevel detailed names the event, parent and frontmost app")

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tunebouncer-selftest-\(getpid())")
    let log = EventLog(directory: dir, maxBytes: 200)
    for i in 1...10 { log.write("line \(i) of the selftest log, long enough to roll the file over") }
    check(log.tail(1).first?.hasSuffix("line 10 of the selftest log, long enough to roll the file over") == true, "log keeps the newest line")
    check(FileManager.default.fileExists(atPath: log.file.appendingPathExtension("1").path), "log rolls over to .1 past its size cap")
    try? FileManager.default.removeItem(at: dir)

    check(parentPID(of: getpid()) != nil, "parent process of this one is found")
    check(processName(getpid()) != "pid \(getpid())", "this process's name is found")

    say(failures == 0 ? "selftest: all passed" : "selftest: \(failures) failed")
    return failures == 0 ? 0 : 1
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args == ["--agent"] {
    // A second copy (for example opened from Finder) shows the icon in the
    // running one and leaves.
    if !agentPIDs().isEmpty {
        notifyAgent(showIconNote)
        exit(0)
    }
    let app = NSApplication.shared
    let agent = Agent()
    app.delegate = agent
    app.setActivationPolicy(.accessory)
    app.run()
} else {
    exit(runCLI(args))
}
