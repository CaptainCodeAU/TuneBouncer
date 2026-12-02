// TuneBouncer: closes Apple Music (and old iTunes) the moment it starts.
//
// One executable, two modes:
//   - no arguments: the agent. Run at login by its LaunchAgent. Watches app
//     launches, closes Music at once, and shows a menu-bar icon if that setting is on.
//   - a verb (on, off, allow, status, doctor, set, get, log, sweep, selftest,
//     version): the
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
let tbVersion = "0.2.0"
let changedNote = Notification.Name("com.captaincodeau.tunebouncer.settings-changed")
let showIconNote = Notification.Name("com.captaincodeau.tunebouncer.show-icon")
let sweepNote = Notification.Name("com.captaincodeau.tunebouncer.sweep")

/// The apps TuneBouncer closes.
let targetBundleIDs: Set<String> = ["com.apple.Music", "com.apple.iTunes"]

let musicBundleID = "com.apple.Music"

/// True when this app should be closed. `exempt` is the replacement app's bundle
/// id: the replacement is never closed, even when it is Music or iTunes.
func isTarget(_ bundleID: String?, exempt: String? = nil) -> Bool {
    guard let id = bundleID else { return false }
    if let e = exempt, e.caseInsensitiveCompare(id) == .orderedSame { return false }
    return targetBundleIDs.contains(id)
}

/// The bundle id of the replacement app: the setting itself when it is a bundle
/// id, or the id read from the app's bundle when it is a path. Nil when unset
/// or when the path has no readable bundle.
func replacementBundleID(_ replacement: String) -> String? {
    guard !replacement.isEmpty else { return nil }
    if replacement.contains("/") {
        return Bundle(path: (replacement as NSString).expandingTildeInPath)?.bundleIdentifier
    }
    return replacement
}

/// Parses an allowance length: 90, 90s, 10m or 1h. At most 24 hours.
func parseDuration(_ text: String) -> TimeInterval? {
    let t = text.lowercased().trimmingCharacters(in: .whitespaces)
    var mult: Double = 1
    var num = Substring(t)
    if t.hasSuffix("h") { mult = 3600; num = num.dropLast() }
    else if t.hasSuffix("m") { mult = 60; num = num.dropLast() }
    else if t.hasSuffix("s") { num = num.dropLast() }
    guard let n = Double(num), n > 0, n * mult <= 86_400 else { return nil }
    return n * mult
}

/// Music allowed to run on purpose (`tunebouncer allow`, or Open Music in the menu).
struct Allowance: Equatable {
    /// The end of a timed allowance; for an until-quit one, the end of the
    /// window in which Music must start.
    var until: Date?
    /// Allowed until Music quits.
    var untilQuit = false
    /// Music has started under an until-quit allowance.
    var seen = false

    static let launchWindow: TimeInterval = 120

    var isSet: Bool { until != nil || untilQuit }

    func active(at now: Date) -> Bool {
        if untilQuit && seen { return true }
        if let u = until { return now < u }
        return false
    }

    /// The allowance has run out at `now` (an until-quit one ends at Music's quit instead).
    func expired(at now: Date) -> Bool {
        guard isSet, !(untilQuit && seen), let u = until else { return false }
        return now >= u
    }

    func describe(at now: Date = Date()) -> String {
        guard isSet else { return "none" }
        if untilQuit { return seen ? "Music allowed until it quits" : "the next Music start allowed (until \(clock(until ?? now))), until it quits" }
        return "Music allowed until \(clock(until ?? now))"
    }
}

func clock(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "h:mm a"
    return f.string(from: d)
}

/// The launch-loop guard: over `cap` closes in `window` seconds, keep closing,
/// but log the loop once and then one summary line a minute; and open the
/// replacement app at most once a minute.
struct LoopGuard {
    enum Action: Equatable {
        case log                 // write the usual line
        case loopStarted(Int)    // closes in the window
        case quiet
        case summary(Int)        // closes since the last loop line
        case loopEnded(Int)      // quiet closes not yet reported; then the usual line
    }

    let cap: Int
    let window: TimeInterval
    private(set) var closes: [Date] = []
    private(set) var inLoop = false
    private var lastLoopLine: Date?
    private var quietCount = 0
    private var lastReplacement: Date?

    init(cap: Int = 5, window: TimeInterval = 60) { self.cap = cap; self.window = window }

    mutating func record(_ now: Date) -> Action {
        closes = closes.filter { now.timeIntervalSince($0) < window }
        if inLoop && closes.isEmpty {
            inLoop = false
            let n = quietCount
            quietCount = 0
            closes.append(now)
            return .loopEnded(n)
        }
        closes.append(now)
        if !inLoop {
            guard closes.count > cap else { return .log }
            inLoop = true
            lastLoopLine = now
            quietCount = 0
            return .loopStarted(closes.count)
        }
        quietCount += 1
        if let l = lastLoopLine, now.timeIntervalSince(l) >= window {
            let n = quietCount
            quietCount = 0
            lastLoopLine = now
            return .summary(n)
        }
        return .quiet
    }

    mutating func mayOpenReplacement(_ now: Date) -> Bool {
        if let l = lastReplacement, now.timeIntervalSince(l) < window { return false }
        lastReplacement = now
        return true
    }
}

/// Today's close count, given the stored day and count.
func closesToday(today: String, storedDay: String?, storedCount: Int) -> Int {
    storedDay == today ? storedCount : 0
}

func dayStamp(_ d: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: d)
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

    /// Kept by TuneBouncer itself, not set by hand.
    static let stateKeys = ["allowUntil", "allowUntilQuit", "allowSeen", "closesDay", "closesToday"]

    var allowance: Allowance {
        get {
            Allowance(until: raw("allowUntil") as? Date,
                      untilQuit: (raw("allowUntilQuit") as? Bool) ?? false,
                      seen: (raw("allowSeen") as? Bool) ?? false)
        }
        nonmutating set {
            write("allowUntil", newValue.until)
            write("allowUntilQuit", newValue.untilQuit ? true : nil)
            write("allowSeen", newValue.seen ? true : nil)
        }
    }

    var closedToday: Int {
        closesToday(today: dayStamp(), storedDay: raw("closesDay") as? String,
                    storedCount: (raw("closesToday") as? Int) ?? 0)
    }

    func countClose() {
        let n = closedToday + 1
        write("closesDay", dayStamp())
        write("closesToday", n)
    }

    /// Removes every setting (used by --uninstall --purge and the selftest).
    func purge() {
        for k in Settings.keys + Settings.stateKeys { write(k, nil) }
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
    var loop = LoopGuard()
    private var exemptLogged = Set<String>()
    private var allowedPIDs = Set<pid_t>()

    init(settings: Settings = Settings(), log: EventLog = EventLog()) {
        self.settings = settings
        self.log = log
    }

    /// Writes a line unless the log level is off.
    func note(_ message: String) {
        if settings.logLevel != .off { log.write(message) }
    }

    /// Closes one app forcibly. Returns true when it was closed (or tried).
    @discardableResult
    func bounce(_ app: NSRunningApplication?, bundleID: String?, pid: pid_t, event: String) -> Bool {
        let id = bundleID ?? app?.bundleIdentifier
        guard isTarget(id) else { return false }
        guard settings.enabled else { return false }
        let exempt = replacementBundleID(settings.replacementApp)
        if !isTarget(id, exempt: exempt) {
            if let e = exempt, !exemptLogged.contains(e) {
                exemptLogged.insert(e)
                note("not closing \(e): it is the replacement app")
            }
            return false
        }
        var allowance = settings.allowance
        if allowance.active(at: Date()) {
            if allowance.untilQuit && !allowance.seen {
                allowance.seen = true
                settings.allowance = allowance
            }
            if !allowedPIDs.contains(pid) {
                allowedPIDs.insert(pid)
                note("allowed \(id ?? "?") (pid \(pid)) to run: \(allowance.describe())")
            }
            return false
        }
        let shownID = id ?? "?"
        var done = app?.forceTerminate() ?? false
        if !done && pid > 0 {
            done = kill(pid, SIGKILL) == 0
        }
        if done { settings.countClose() }
        let now = Date()
        let action = done ? loop.record(now) : .log
        let level = settings.logLevel
        if level != .off {
            var line: String?
            switch action {
            case .log, .loopEnded:
                if case .loopEnded(let n) = action {
                    log.write("loop over: \(n) more closes were not logged one by one")
                }
                let parent = level == .detailed ? parentPID(of: pid).map(processName) : nil
                let front = level == .detailed ? NSWorkspace.shared.frontmostApplication?.localizedName : nil
                line = describeClose(event: event, bundleID: shownID, pid: pid, level: level,
                                     parent: parent, frontmost: front)
                if !done { line = "could not close \(shownID) (pid \(pid)) on \(event)" }
            case .loopStarted(let n):
                line = "loop: \(shownID) started \(n) times in a minute; still closing it every time, logging once a minute"
            case .summary(let n):
                line = "loop: closed \(shownID) \(n) more times in the last minute"
            case .quiet:
                line = nil
            }
            if let l = line { log.write(l) }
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

    /// Forgets the pids it let run (so a new allowance logs them again).
    func forgetAllowed() { allowedPIDs.removeAll() }

    func openReplacement() {
        let r = settings.replacementApp
        guard !r.isEmpty, loop.mayOpenReplacement(Date()) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = r.contains("/") ? [r] : ["-b", r]
        do { try p.run() } catch { log.write("could not open replacement app \(r): \(error.localizedDescription)") }
    }
}

/// The replacement app's name, for the menu and doctor.
func replacementName(_ r: String) -> String {
    guard !r.isEmpty else { return "none" }
    if r.contains("/") {
        let path = (r as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { return "\(r) (not found)" }
        return FileManager.default.displayName(atPath: path)
    }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: r) else { return "\(r) (not found)" }
    return FileManager.default.displayName(atPath: url.path)
}

/// Starts Music on purpose: `open -b com.apple.Music`.
func launchMusic() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-b", musicBundleID]
    try? p.run()
}

// MARK: - The agent

final class Agent: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = Settings()
    let bouncer = Bouncer()
    var statusItem: NSStatusItem?
    var lastEnabled = true
    var lastAllowSet = false
    var allowTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(appEvent(_:)),
                       name: NSWorkspace.willLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appEvent(_:)),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appQuit(_:)),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(settingsChanged), name: changedNote, object: nil)
        dnc.addObserver(self, selector: #selector(showIcon), name: showIconNote, object: nil)
        dnc.addObserver(self, selector: #selector(sweepAsked), name: sweepNote, object: nil)

        lastEnabled = settings.enabled
        lastAllowSet = settings.allowance.isSet
        if settings.logLevel == .detailed {
            bouncer.log.write("agent started, version \(tbVersion), \(lastEnabled ? "on" : "off")")
        }
        bouncer.sweep(reason: "agent start")
        watchAllowance()
        refreshIcon()
    }

    /// Opening the app again (double-click, `open`) while it runs shows the icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !settings.menuBarIcon { bouncer.note("menu-bar icon shown: TuneBouncer was opened again") }
        showIcon()
        return false
    }

    @objc func appEvent(_ n: Notification) {
        let info = n.userInfo ?? [:]
        let app = info[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let id = (info["NSApplicationBundleIdentifier"] as? String) ?? app?.bundleIdentifier
        let pid = app?.processIdentifier
            ?? (info["NSApplicationProcessIdentifier"] as? NSNumber)?.int32Value ?? 0
        let event = n.name == NSWorkspace.willLaunchApplicationNotification ? "willLaunch" : "didLaunch"
        if bouncer.bounce(app, bundleID: id, pid: pid, event: event) { refreshIcon() }
    }

    /// An until-quit allowance ends when the allowed Music quits.
    @objc func appQuit(_ n: Notification) {
        let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard isTarget(app?.bundleIdentifier) else { return }
        let a = settings.allowance
        guard a.untilQuit && a.seen else { return }
        let stillRunning = targetBundleIDs.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0)
            .filter { $0.processIdentifier != app?.processIdentifier }.isEmpty }
        guard !stillRunning else { return }
        endAllowance("allowance ended: Music quit; closing it again from now on", sweep: false)
    }

    func endAllowance(_ message: String, sweep: Bool) {
        settings.allowance = Allowance()
        lastAllowSet = false
        bouncer.forgetAllowed()
        bouncer.note(message)
        if sweep { bouncer.sweep(reason: "allowance ended") }
        watchAllowance()
        refreshIcon()
    }

    /// Checks a set allowance every 2 seconds, and ends it when its time is up.
    func watchAllowance() {
        if settings.allowance.isSet {
            if allowTimer == nil {
                allowTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkAllowance() }
            }
        } else {
            allowTimer?.invalidate()
            allowTimer = nil
        }
    }

    func checkAllowance() {
        let a = settings.allowance
        guard a.isSet else { lastAllowSet = false; watchAllowance(); refreshIcon(); return }
        guard a.expired(at: Date()) else { return }
        if a.untilQuit {
            endAllowance("allowance ended: Music was not opened within 2 minutes", sweep: false)
        } else {
            endAllowance("allowance ended: its time is up; closing Music again", sweep: true)
        }
    }

    @objc func settingsChanged() {
        let now = settings.enabled
        if now && !lastEnabled { bouncer.sweep(reason: "switched on") }
        lastEnabled = now
        let allowSet = settings.allowance.isSet
        if lastAllowSet && !allowSet {
            bouncer.forgetAllowed()
            bouncer.sweep(reason: "allowance ended")
        }
        lastAllowSet = allowSet
        watchAllowance()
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
            let m = NSMenu()
            m.delegate = self
            statusItem?.menu = m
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
        if let m = statusItem?.menu { fillMenu(m) }
    }

    /// The menu is filled again each time it opens, so its counts are current.
    func menuNeedsUpdate(_ menu: NSMenu) { fillMenu(menu) }

    func fillMenu(_ m: NSMenu) {
        m.removeAllItems()
        let on = settings.enabled
        m.addItem(info("TuneBouncer \(tbVersion): \(on ? "on" : "off")"))
        m.addItem(info("Replacement app: \(replacementName(settings.replacementApp))"))
        let n = settings.closedToday
        m.addItem(info("Closed Music \(n) \(n == 1 ? "time" : "times") today"))
        let a = settings.allowance
        if a.isSet { m.addItem(info(a.describe())) }
        m.addItem(item(on ? "Turn off" : "Turn on", #selector(toggle)))
        if a.isSet {
            m.addItem(item("Close Music again", #selector(endAllowFromMenu)))
        } else {
            m.addItem(item("Open Music", #selector(openMusic)))
        }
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
    }

    func info(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func toggle() { settings.enabled = !settings.enabled; settingsChanged() }

    /// Allows Music until it quits, and opens it, in one click.
    @objc func openMusic() {
        if settings.enabled {
            settings.allowance = Allowance(until: Date().addingTimeInterval(Allowance.launchWindow), untilQuit: true)
            lastAllowSet = true
            bouncer.forgetAllowed()
            bouncer.note("allowance started from the menu: Music may run until it quits")
            watchAllowance()
        }
        launchMusic()
        refreshIcon()
    }

    @objc func endAllowFromMenu() {
        endAllowance("allowance ended from the menu; closing Music again", sweep: true)
    }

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
        bouncer.log.write("menu-bar icon hidden; show it again by opening TuneBouncer.app, or: tunebouncer set menuBarIcon on")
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
    tunebouncer allow [TIME|off]  let Music run on purpose: with no TIME, the next
                                  start (within 2 minutes) until Music quits; with
                                  TIME (90s, 10m, 1h), until then; off ends it
    tunebouncer status [--json]   on or off, settings, agent running, recent closes
    tunebouncer doctor            check it is working; exit 1 if something is wrong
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

// MARK: - Doctor

let launchAgentPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/\(appID).plist").path

/// What doctor found, kept apart from the system so its verdict can be tested.
struct DoctorFacts {
    var plistExists = false
    var plistProgram: String?
    var programExists = false
    var loaded = false
    var running = false
    var enabled = true
    var replacementApp = ""
    var replacementFound = true
}

/// The problems in `f`, each one line with what to do. Off is not a problem.
func doctorProblems(_ f: DoctorFacts) -> [String] {
    var p: [String] = []
    let reinstall = "reinstall: bin/tunebouncer --install"
    if !f.plistExists {
        p.append("the LaunchAgent is missing, so TuneBouncer will not start at login; \(reinstall)")
    } else if f.plistProgram == nil || !f.programExists {
        p.append("the LaunchAgent points at an app that is not there (\(f.plistProgram ?? "no program")); \(reinstall)")
    }
    if f.plistExists && !f.loaded {
        p.append("the LaunchAgent is not loaded; \(reinstall)")
    }
    if !f.running {
        p.append("the agent is not running, so nothing closes Music; \(reinstall)")
    }
    if !f.replacementApp.isEmpty && !f.replacementFound {
        p.append("the replacement app \(f.replacementApp) is not found; fix it: tunebouncer set replacementApp off")
    }
    return p
}

func runTool(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

func tilde(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

func doctor() -> Int32 {
    let s = Settings()
    var f = DoctorFacts()
    f.plistExists = FileManager.default.fileExists(atPath: launchAgentPath)
    if f.plistExists, let d = NSDictionary(contentsOfFile: launchAgentPath),
       let prog = (d["ProgramArguments"] as? [String])?.first {
        f.plistProgram = prog
        f.programExists = FileManager.default.isExecutableFile(atPath: prog)
    }
    f.loaded = runTool("/bin/launchctl", ["print", "gui/\(getuid())/\(appID)"]) == 0
    let pids = agentPIDs()
    f.running = !pids.isEmpty
    f.enabled = s.enabled
    f.replacementApp = s.replacementApp
    f.replacementFound = s.replacementApp.isEmpty || !replacementName(s.replacementApp).hasSuffix("(not found)")

    let v = ProcessInfo.processInfo.operatingSystemVersion
    say("TuneBouncer \(tbVersion) doctor")
    say("macOS: \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
    say("LaunchAgent: \(f.plistExists ? tilde(launchAgentPath) : "missing")\(f.loaded ? ", loaded" : ", not loaded")")
    if let prog = f.plistProgram { say("app: \(tilde(prog))\(f.programExists ? "" : " (missing)")") }
    say("agent: \(f.running ? "running (pid \(pids.map(String.init).joined(separator: ", ")))" : "NOT running")")
    say("closing Music: \(s.enabled ? "on" : "off")")
    say("menu-bar icon: \(s.menuBarIcon ? "shown" : "hidden (open TuneBouncer.app to show it)")")
    say("log level: \(s.logLevel.rawValue)")
    say("replacement app: \(replacementName(s.replacementApp))")
    say("allowance: \(s.allowance.describe())")
    say("closed today: \(s.closedToday)")
    let closes = EventLog().tail(1000).filter { $0.contains(" closed ") }.suffix(5)
    say(closes.isEmpty ? "last closes: none in the log" : "last closes (newest last):")
    for l in closes { say("  \(l)") }
    let problems = doctorProblems(f)
    if !s.enabled { say("note: TuneBouncer is off, so Music is not closed; switch it on: tunebouncer on") }
    for p in problems { say("problem: \(p)") }
    say(problems.isEmpty ? "doctor: all good" : "doctor: \(problems.count) problem\(problems.count == 1 ? "" : "s")")
    return problems.isEmpty ? 0 : 1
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
    case "allow":
        guard s.enabled else {
            say("TuneBouncer is off, so Music is not being closed; nothing to allow. Changed nothing.")
            return 0
        }
        let log = EventLog()
        func note(_ m: String) { if s.logLevel != .off { log.write(m) } }
        if args.count > 1 && ["off", "end", "stop", "none"].contains(args[1].lowercased()) {
            s.allowance = Allowance()
            note("allowance ended from the command line; closing Music again")
            notifyAgent(changedNote)
            say("allowance ended; Music is closed again")
            return 0
        }
        if args.count > 1 {
            guard let secs = parseDuration(args[1]) else { fail("allow takes a time like 90s, 10m or 1h (at most 24h), or off; not '\(args[1])'") }
            s.allowance = Allowance(until: Date().addingTimeInterval(secs))
        } else {
            s.allowance = Allowance(until: Date().addingTimeInterval(Allowance.launchWindow), untilQuit: true)
        }
        let what = s.allowance.describe()
        note("allowance started from the command line: \(what)")
        notifyAgent(changedNote)
        say("allowed: \(what)")
        if agentPIDs().isEmpty { say("note: the agent is not running, so nothing closes Music anyway") }
    case "doctor":
        return doctor()
    case "status":
        let pids = agentPIDs()
        let recent = EventLog().tail(5)
        if args.dropFirst().contains("--json") {
            let lines = recent.map(jsonString).joined(separator: ", ")
            say("""
            {"version": "\(tbVersion)", "enabled": \(s.enabled), "agentRunning": \(!pids.isEmpty), \
            "menuBarIcon": \(s.menuBarIcon), "logLevel": "\(s.logLevel.rawValue)", \
            "replacementApp": \(jsonString(s.replacementApp)), "allowance": \(jsonString(s.allowance.describe())), \
            "closedToday": \(s.closedToday), "logFile": \(jsonString(EventLog().file.path)), \
            "recent": [\(lines)]}
            """)
        } else {
            say("TuneBouncer \(tbVersion): \(s.enabled ? "on" : "off")")
            say("agent: \(pids.isEmpty ? "NOT running" : "running (pid \(pids.map(String.init).joined(separator: ", ")))")")
            for k in Settings.keys { say("\(k): \(s.get(k) ?? "")") }
            say("allowance: \(s.allowance.describe())")
            say("closed today: \(s.closedToday)")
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

    // Idea 2: the replacement app is never closed.
    check(!isTarget("com.apple.Music", exempt: "com.apple.Music"), "Music set as the replacement is not closed")
    check(!isTarget("com.apple.iTunes", exempt: "COM.APPLE.ITUNES"), "iTunes set as the replacement is not closed (any case)")
    check(isTarget("com.apple.Music", exempt: "com.apple.iTunes"), "iTunes as the replacement still closes Music")
    check(isTarget("com.apple.Music", exempt: "com.spotify.client"), "another replacement still closes Music")
    check(replacementBundleID("com.spotify.client") == "com.spotify.client" && replacementBundleID("") == nil,
          "a replacement bundle id is used as it is; none is nil")
    if let musicURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: musicBundleID) {
        check(replacementBundleID(musicURL.path) == musicBundleID, "a replacement given as Music's path is read as com.apple.Music")
    } else {
        say("skip a replacement given as Music's path (Music.app is not on this Mac)")
    }
    check(replacementBundleID("/no/such/App.app") == nil, "a replacement path with no app gives no exemption")

    // Idea 3: the loop guard.
    var lg = LoopGuard(cap: 5, window: 60)
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var acts: [LoopGuard.Action] = []
    for i in 0..<8 { acts.append(lg.record(t0.addingTimeInterval(Double(i)))) }
    check(acts.prefix(5).allSatisfy { $0 == .log }, "the first 5 closes in a minute are logged one by one")
    check(acts[5] == .loopStarted(6), "the 6th close in a minute logs the loop once")
    check(acts[6] == .quiet && acts[7] == .quiet, "closes in a loop are not logged one by one")
    check(lg.record(t0.addingTimeInterval(65)) == .summary(3), "a loop writes one summary line a minute")
    check(lg.record(t0.addingTimeInterval(200)) == .loopEnded(0), "a quiet minute ends the loop")
    check(lg.record(t0.addingTimeInterval(201)) == .log, "after the loop, closes are logged again")
    var rg = LoopGuard()
    check(rg.mayOpenReplacement(t0) && !rg.mayOpenReplacement(t0.addingTimeInterval(10))
          && rg.mayOpenReplacement(t0.addingTimeInterval(61)), "the replacement app is opened at most once a minute")

    // Idea 1: allowing Music on purpose.
    check(parseDuration("90") == 90 && parseDuration("90s") == 90 && parseDuration("10m") == 600 && parseDuration("1h") == 3600,
          "allow times parse: 90, 90s, 10m, 1h")
    check(parseDuration("0") == nil && parseDuration("25h") == nil && parseDuration("soon") == nil,
          "allow refuses 0, over 24h, and words")
    let timed = Allowance(until: t0.addingTimeInterval(600))
    check(timed.active(at: t0) && !timed.active(at: t0.addingTimeInterval(600)), "a timed allowance lasts its time")
    check(!timed.expired(at: t0) && timed.expired(at: t0.addingTimeInterval(601)), "a timed allowance expires after its time")
    var uq = Allowance(until: t0.addingTimeInterval(Allowance.launchWindow), untilQuit: true)
    check(uq.active(at: t0) && uq.expired(at: t0.addingTimeInterval(121)), "an until-quit allowance waits 2 minutes for Music to start")
    uq.seen = true
    check(uq.active(at: t0.addingTimeInterval(3600)) && !uq.expired(at: t0.addingTimeInterval(3600)),
          "once Music started, an until-quit allowance lasts until it quits")
    check(!Allowance().isSet && !Allowance().active(at: t0), "no allowance allows nothing")

    // Idea 5: the count of closes today.
    check(closesToday(today: "2026-12-02", storedDay: "2026-12-02", storedCount: 4) == 4
          && closesToday(today: "2026-12-03", storedDay: "2026-12-02", storedCount: 4) == 0,
          "the close count is today's, and starts again each day")

    // Idea 8: doctor's verdict.
    var good = DoctorFacts(plistExists: true, plistProgram: "/x/TuneBouncer", programExists: true, loaded: true, running: true)
    check(doctorProblems(good).isEmpty, "doctor: an installed, loaded, running agent is all good")
    good.enabled = false
    check(doctorProblems(good).isEmpty, "doctor: switched off is a note, not a problem")
    check(doctorProblems(DoctorFacts()).count == 2, "doctor: no LaunchAgent and no agent are 2 problems")
    check(doctorProblems(DoctorFacts(plistExists: true, plistProgram: "/gone", programExists: false, loaded: true, running: false)).count == 2,
          "doctor: a LaunchAgent pointing at a missing app is a problem")
    check(doctorProblems(DoctorFacts(plistExists: true, plistProgram: "/x", programExists: true, loaded: true, running: true,
                                     replacementApp: "com.example.Gone", replacementFound: false)).count == 1,
          "doctor: a replacement app that is not found is a problem")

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
    let a = Allowance(until: Date(timeIntervalSince1970: 2_000_000), untilQuit: true, seen: true)
    t.allowance = a
    check(t.allowance == a, "an allowance is stored and read back")
    t.allowance = Allowance()
    check(!t.allowance.isSet, "an ended allowance is cleared")
    t.countClose(); t.countClose()
    check(t.closedToday == 2, "closes today are counted")
    t.allowance = a
    t.purge()
    check(t.enabled && t.logLevel == .quits, "purge returns to defaults")
    check(!t.allowance.isSet && t.closedToday == 0, "purge clears the allowance and the count")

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
