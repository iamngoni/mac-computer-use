import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
import ImageIO
import ScreenCaptureKit
import Darwin

// MARK: - App resolution
// NSWorkspace's application list is notification-backed. This process blocks its main
// thread on stdio, so that list can retain a terminated app and miss its replacement.
// WindowServer data is live even without an AppKit run loop; merge its owner PIDs into
// each snapshot and reject PIDs that no longer exist.
struct RunningAppSnapshot {
    let apps: [NSRunningApplication]
    let windowOwnerPIDs: Set<pid_t>
}

func processIsAlive(_ pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

func liveExecutablePath(for pid: pid_t) -> String? {
    // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN but the macro is unavailable
    // to Swift because it contains a C expression.
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buffer))
        .resolvingSymlinksInPath()
        .standardizedFileURL.path
}

/// When the kernel started this process.
func processStartDate(_ pid: pid_t) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
}

/// The bundle identifier of the app bundle that contains an executable
/// (`<bundle>/Contents/MacOS/<executable>`), read from disk.
func bundleIdentifier(containingExecutable path: String) -> String? {
    let infoURL = URL(fileURLWithPath: path)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: infoURL),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return nil }
    return info["CFBundleIdentifier"] as? String
}

/// Whether a process is still the app AppKit reported for its PID, rather than
/// a new process that reused the PID.
///
/// A different path alone does not mean a different app. Chrome keeps hard-linked
/// clones of its bundle, and the kernel may report a clone's path. After an update
/// replaces the app on disk, a clone is the only path the running process has left.
func isSameApplicationProcess(
    reportedPath: String,
    livePath: String,
    launchDate: Date?,
    processStart: Date?,
    reportedBundleID: String?,
    liveBundleID: () -> String?
) -> Bool {
    if reportedPath == livePath { return true }
    if let launchDate, let processStart {
        return abs(launchDate.timeIntervalSince(processStart)) < 1
    }
    // Apps started straight from their executable have no launch date.
    guard let reportedBundleID, let live = liveBundleID() else { return false }
    return reportedBundleID == live
}

func applicationMatchesLiveProcess(_ app: NSRunningApplication) -> Bool {
    let pid = app.processIdentifier
    guard processIsAlive(pid),
          let reportedURL = app.executableURL,
          let livePath = liveExecutablePath(for: pid) else { return false }
    return isSameApplicationProcess(
        reportedPath: reportedURL.resolvingSymlinksInPath().standardizedFileURL.path,
        livePath: livePath,
        launchDate: app.launchDate,
        processStart: processStartDate(pid),
        reportedBundleID: app.bundleIdentifier,
        liveBundleID: { bundleIdentifier(containingExecutable: livePath) }
    )
}

func currentWindowOwnerPIDs() -> Set<pid_t> {
    let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
    return Set(windows.compactMap { info in
        guard let number = info[kCGWindowOwnerPID as String] as? NSNumber else { return nil }
        let pid = pid_t(number.int32Value)
        return processIsAlive(pid) ? pid : nil
    })
}

func refreshWorkspaceApplicationCache() {
    // NSWorkspace updates NSRunningApplication objects through the main run loop.
    // The stdio server normally blocks that loop in readLine(), so briefly drain it
    // at the boundary of each app lookup. The deadline keeps tool latency bounded.
    let deadline = Date(timeIntervalSinceNow: 0.02)
    while Date() < deadline && RunLoop.main.run(mode: .default, before: deadline) {}
}

func runningAppSnapshot() -> RunningAppSnapshot {
    refreshWorkspaceApplicationCache()
    let windowOwnerPIDs = currentWindowOwnerPIDs()
    var seenPIDs = Set<pid_t>()
    var apps: [NSRunningApplication] = []

    func appendIfLiveRegular(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard app.activationPolicy == .regular,
              applicationMatchesLiveProcess(app),
              seenPIDs.insert(pid).inserted else { return }
        apps.append(app)
    }

    // Preserve NSWorkspace's normal ordering for existing callers, then append apps
    // discovered from live windows that its stale cache omitted.
    NSWorkspace.shared.runningApplications.forEach(appendIfLiveRegular)
    for pid in windowOwnerPIDs.sorted() where !seenPIDs.contains(pid) {
        if let app = NSRunningApplication(processIdentifier: pid) {
            appendIfLiveRegular(app)
        }
    }
    return RunningAppSnapshot(apps: apps, windowOwnerPIDs: windowOwnerPIDs)
}

func runningApps() -> [NSRunningApplication] { runningAppSnapshot().apps }

func matchingApps(for spec: String) -> [NSRunningApplication] {
    guard !spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
    let apps = runningAppSnapshot().apps
    let matchers: [(NSRunningApplication) -> Bool] = [
        { $0.bundleIdentifier?.caseInsensitiveCompare(spec) == .orderedSame },
        { $0.localizedName?.caseInsensitiveCompare(spec) == .orderedSame },
        { ($0.localizedName ?? "").lowercased().contains(spec.lowercased()) },
        { $0.bundleURL?.path.caseInsensitiveCompare(spec) == .orderedSame },
    ]
    for matcher in matchers {
        let matches = apps.filter(matcher)
        if !matches.isEmpty { return matches }
    }
    return []
}

func resolveApp(_ spec: String) -> NSRunningApplication? {
    let matches = matchingApps(for: spec)
    return matches.count == 1 ? matches[0] : nil
}

func applicationTargetError(_ spec: String) -> String {
    let base = "Application target '\(spec)' did not uniquely identify one live app."
    let matches = matchingApps(for: spec)
    if matches.count > 1 {
        let pids = matches.map { "\($0.bundleIdentifier ?? "?") pid=\($0.processIdentifier)" }
        return "\(base) It matches \(matches.count): \(pids.joined(separator: ", ")). Use an exact bundle identifier from list_apps."
    }
    if let hidden = backgroundApplication(matching: spec) {
        return "\(base) \(backgroundOnlyExplanation(hidden))"
    }
    return "\(base) Use an exact bundle identifier from list_apps."
}

/// A live process that matches exactly but runs without a Dock icon, such as headless Chrome.
func backgroundApplication(matching spec: String) -> NSRunningApplication? {
    let spec = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !spec.isEmpty else { return nil }
    return NSWorkspace.shared.runningApplications.first { app in
        app.activationPolicy != .regular
            && [app.bundleIdentifier, app.localizedName, app.bundleURL?.path]
                .contains { $0?.caseInsensitiveCompare(spec) == .orderedSame }
            && applicationMatchesLiveProcess(app)
    }
}

func backgroundOnlyExplanation(_ app: NSRunningApplication) -> String {
    "\(app.localizedName ?? "It") is running (pid=\(app.processIdentifier)), but only in the background "
        + "with no Dock icon, so it can't be controlled. No Mac Computer Use setting blocks it: "
        + "it has to be opened normally."
}

/// Whether an app's Info.plist says it normally has a Dock icon.
func isDockApplication(info: [String: Any]) -> Bool {
    func isOn(_ key: String) -> Bool {
        if let flag = info[key] as? Bool { return flag }
        return ["1", "yes", "true"].contains((info[key] as? String)?.lowercased() ?? "")
    }
    return !isOn("LSUIElement") && !isOn("LSBackgroundOnly")
}

/// Dock apps that are running only in the background and have no listed copy.
/// Menu bar helpers and system agents never have a Dock icon, so they are left out.
func hiddenDockApplications(besides listed: [NSRunningApplication]) -> [NSRunningApplication] {
    let listedIDs = Set(listed.compactMap(\.bundleIdentifier))
    return NSWorkspace.shared.runningApplications.filter { app in
        guard app.activationPolicy != .regular,
              let id = app.bundleIdentifier, !listedIDs.contains(id),
              let url = app.bundleURL, url.pathExtension == "app",
              !url.path.hasPrefix("/System/"),
              let info = Bundle(url: url)?.infoDictionary else { return false }
        return isDockApplication(info: info) && applicationMatchesLiveProcess(app)
    }
}

// Bring an app to the front before synthesizing input, so keystrokes/clicks land in
// the right place. Without this, input goes to whatever app is currently frontmost.
// Launch an app if not running, otherwise just activate it. With `background`,
// a running app is left where it is and a launched one is not brought forward.
func launchOrActivate(_ spec: String, background: Bool = false) -> (ok: Bool, msg: String) {
    if let app = resolveApp(spec) {
        if background {
            return (true, "\(app.localizedName ?? spec) is already running; left in the background.")
        }
        app.activate(options: [.activateAllWindows]); usleep(150_000)
        return (true, "Activated \(app.localizedName ?? spec).")
    }
    let ws = NSWorkspace.shared
    // by bundle id
    if !background, let url = ws.urlForApplication(withBundleIdentifier: spec) {
        ws.open(url); usleep(600_000); return (true, "Launched \(spec).")
    }
    // by bundle id or app name / path via `open`; -g keeps it in the background
    let byBundleID = ws.urlForApplication(withBundleIdentifier: spec) != nil
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = (background ? ["-g"] : []) + (byBundleID ? ["-b", spec] : ["-a", spec])
    do { try p.run(); p.waitUntilExit() } catch { return (false, "Could not launch \(spec).") }
    usleep(700_000)
    return (p.terminationStatus == 0, p.terminationStatus == 0 ? "Launched \(spec)." : "App not found: \(spec).")
}

func completeOpenAppLaunch(
    spec: String,
    launchResult: (ok: Bool, msg: String),
    timeout: TimeInterval = 5,
    resolver: () -> NSRunningApplication?
) -> (app: NSRunningApplication?, result: [String: Any]) {
    guard launchResult.ok else {
        return (nil, toolText(launchResult.msg, isError: true))
    }

    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
    repeat {
        if let app = resolver() {
            return (app, toolText(launchResult.msg))
        }
        if ProcessInfo.processInfo.systemUptime >= deadline { break }
        usleep(50_000)
    } while true
    return (
        nil,
        toolText(
            "Open command completed, but '\(spec)' did not resolve to one live application.",
            isError: true
        )
    )
}

func toolOpenApp(_ args: [String: Any]) -> [String: Any] {
    guard let supplied = args["app"] as? String else {
        return toolText("open_app needs 'app'.", isError: true)
    }
    let spec = supplied.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !spec.isEmpty else { return toolText("open_app needs 'app'.", isError: true) }
    let initialMatches = matchingApps(for: spec)
    guard initialMatches.count <= 1 else {
        return toolText(applicationTargetError(spec), isError: true)
    }
    let existing = initialMatches.first
    let background = strictJSONBoolean(args["background"]) ?? false
    return controlled(
        "Opening \(existing?.localizedName ?? spec)",
        appPID: existing?.processIdentifier,
        appName: existing?.localizedName
    ) {
        let completion = completeOpenAppLaunch(
            spec: spec,
            launchResult: launchOrActivate(spec, background: background),
            resolver: { resolveApp(spec) }
        )
        if let resolved = completion.app {
            OverlayController.shared.updateControlledApplication(
                pid: resolved.processIdentifier,
                name: resolved.localizedName ?? spec
            )
        }
        return completion.result
    }
}

// Run AppleScript and return (output, error). Used for reliable browser navigation and
// other scriptable-app control. First use prompts for Automation permission.
func runAppleScript(_ script: String, timeout: TimeInterval = 30) -> (out: String, err: String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    let outPipe = Pipe(); let errPipe = Pipe()
    p.standardOutput = outPipe; p.standardError = errPipe
    do { try p.run() } catch { return ("", "Failed to run osascript: \(error)") }
    let watchdog = Thread { Thread.sleep(forTimeInterval: timeout); if p.isRunning { p.terminate() } }
    watchdog.start()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(data: outData, encoding: .utf8) ?? ""
    let err = String(data: errData, encoding: .utf8) ?? ""
    return (out.trimmingCharacters(in: .whitespacesAndNewlines), err.trimmingCharacters(in: .whitespacesAndNewlines))
}

// Set a browser's active-tab URL directly (background-safe, no keystroke/omnibox dance).
// Works for Safari and any Chromium browser (Chrome, Brave, Edge, Arc, …).
func toolNavigate(_ args: [String: Any]) -> [String: Any] {
    let appSpec: String
    if let supplied = args["app"] {
        guard let value = supplied as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return toolText("navigate 'app' must be a non-empty string when supplied.", isError: true)
        }
        appSpec = value.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
        appSpec = "Google Chrome"
    }
    let wantNewTab: Bool
    if let supplied = args["new_tab"] {
        guard let value = strictJSONBoolean(supplied) else {
            return toolText("navigate 'new_tab' must be boolean when supplied.", isError: true)
        }
        wantNewTab = value
    } else {
        wantNewTab = false
    }
    let initialMatches = matchingApps(for: appSpec)
    guard initialMatches.count <= 1 else {
        return toolText(applicationTargetError(appSpec), isError: true)
    }
    guard var url = args["url"] as? String, !url.isEmpty else {
        return toolText("navigate needs 'url'.", isError: true)
    }
    if !url.contains("://") { url = "https://" + url }

    let targetApp: NSRunningApplication
    if let existing = initialMatches.first {
        targetApp = existing
    } else {
        let completion = completeOpenAppLaunch(
            spec: appSpec,
            launchResult: launchOrActivate(appSpec),
            resolver: { resolveApp(appSpec) }
        )
        guard let resolved = completion.app else { return completion.result }
        targetApp = resolved
    }

    let appName = targetApp.localizedName ?? appSpec
    func escapedAppleScriptString(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
    let appReference: String
    if let bundleID = targetApp.bundleIdentifier,
       !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        appReference = "application id \"\(escapedAppleScriptString(bundleID))\""
    } else {
        appReference = "application \"\(escapedAppleScriptString(appName))\""
    }
    let esc = escapedAppleScriptString(url)
    let isSafari = targetApp.bundleIdentifier == "com.apple.Safari"
        || appName.lowercased().contains("safari")
    let tabExpr = isSafari ? "URL of current tab of front window" : "URL of active tab of front window"
    let newTab = isSafari
        ? "tell \(appReference) to tell front window to set current tab to (make new tab with properties {URL:\"\(esc)\"})"
        : "tell \(appReference) to tell front window to make new tab with properties {URL:\"\(esc)\"}"
    let openWin = "tell \(appReference) to make new window"
    return controlled(
        "Navigating \(appName)",
        appPID: targetApp.processIdentifier,
        appName: appName
    ) {
        let script = wantNewTab
            ? "try\n\(newTab)\non error\n\(openWin)\nend try"
            : "try\ntell \(appReference) to set \(tabExpr) to \"\(esc)\"\non error\n\(openWin)\ntell \(appReference) to set \(tabExpr) to \"\(esc)\"\nend try"
        let r = runAppleScript(script)
        if r.err.isEmpty { return toolText("Navigated \(appName) to \(url).") }
        return toolText("Navigate failed: \(r.err). (If this is an Automation-permission prompt, approve it and retry.)", isError: true)
    }
}
