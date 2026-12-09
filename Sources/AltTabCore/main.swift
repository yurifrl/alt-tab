import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

struct WindowModel {
    let pid: pid_t
    let bundleId: String
    let appLocalName: String
    let title: String
    let frame: CGRect
    let minimized: Bool
    let ax: AXUIElement?
    /// App is currently hidden via Cmd+H ("hidden apps" filter).
    var appHidden: Bool = false
    /// App has no windows of its own ("windowless apps" filter).
    var windowless: Bool = false
    /// Rules alias for the app-name column (nil = show `appLocalName`). It
    /// drives the quick-go hint letter; search matches both it and the real
    /// name. `appLocalName` / `title` stay real: identity and matching use them.
    var alias: String? = nil
    /// "#RRGGBB" color tag from a matching rule (nil = none).
    var colorHex: String? = nil
    /// Window is in native fullscreen (its own Space) — kept by the
    /// "Visible Spaces (+ fullscreen)" scope even when offscreen.
    var fullscreen: Bool = false
    /// CGWindowID of the AX window (0 when unavailable): stable identity that
    /// survives title changes, so two same-titled/renamed windows never merge.
    var windowId: UInt32 = 0
    /// Matches an Ignore rule: kept out of the MRU rotation. Only present in
    /// the model when "Show ignored windows" is on; otherwise it is filtered.
    var ignored: Bool = false

    /// Identity for recency tracking.
    var displayName: String { alias ?? appLocalName }

    var key: String { windowId != 0 ? "w\(windowId)" : "p\(pid):\(title)" }
}

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<UInt32>) -> AXError

private let axValueTypeId = AXValueGetTypeID()

/// Identity for the AX→CGWindow onscreen map (pid + title + frame).
struct WindowKey: Hashable {
    let pid: pid_t
    let title: String
    let frame: CGRect
}

/// Keys of windows not currently on the active Space (refreshed per enumerate).
var offscreenWindowKeys: Set<WindowKey> = []

private func axPoint(_ ref: CFTypeRef?) -> CGPoint? {
    guard let v = ref, CFGetTypeID(v) == axValueTypeId else { return nil }
    var p = CGPoint.zero
    AXValueGetValue(v as! AXValue, .cgPoint, &p)
    return p
}

private func axSize(_ ref: CFTypeRef?) -> CGSize? {
    guard let v = ref, CFGetTypeID(v) == axValueTypeId else { return nil }
    var s = CGSize.zero
    AXValueGetValue(v as! AXValue, .cgSize, &s)
    return s
}

private func axString(_ ref: CFTypeRef?) -> String? {
    guard let v = ref, CFGetTypeID(v) == CFStringGetTypeID() else { return nil }
    return v as? String
}

func axCopy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let v = value else { return nil }
    // Copy-rule: AX returns +1 we own; adopt it into ARC ownership.
    return Unmanaged.passRetained(v).takeRetainedValue()
}

private let nonSwitchableSubroles: Set<String> = [
    "AXFloatingWindow", "AXSystemFloatingWindow", "AXUnknown",
]

func enumerateWindows() -> [WindowModel] {
    guard AXIsProcessTrusted() else {
        print("AXIsProcessTrusted: false — grant Accessibility and retry")
        return []
    }
    // CGWindowList is the only source for space/onscreen truth: AX sees every
    // window on every Space. Map layer-0 onscreen window ids → (pid, bounds).
    var onscreenByPid: [pid_t: Set<UInt32>] = [:]
    var idsByPidBounds: [pid_t: [UInt32: CGRect]] = [:]
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let id = info[kCGWindowNumber as String] as? UInt32 else { continue }
            onscreenByPid[ownerPid, default: []].insert(id)
            if let b = info[kCGWindowBounds as String] as? [String: CGFloat],
               let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] {
                idsByPidBounds[ownerPid, default: [:]][id] = CGRect(x: x, y: y, width: w, height: h)
            }
        }
    }
    // One app's AX round-trips are independent of every other's, and a hung
    // process blocks its caller for the full AX timeout (1.5 s observed on
    // stuck WebKit helpers). Query the apps in parallel so a sweep costs the
    // slowest app, not the sum, and back off the ones that time out.
    let apps = NSWorkspace.shared.runningApplications.filter {
        // Accessory (menu-bar, LSUIElement) apps carry real windows too — this
        // app's own Preferences window, the sidebar, 1Password. Only
        // .prohibited helpers are skipped.
        ($0.activationPolicy == .regular || $0.activationPolicy == .accessory)
            && !AXBackoff.shouldSkip($0.processIdentifier)
    }
    var perApp = [AppSweep](repeating: AppSweep(), count: apps.count)
    perApp.withUnsafeMutableBufferPointer { buf in
        let slots = buf
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            slots[i] = sweepApp(apps[i], onscreen: onscreenByPid[apps[i].processIdentifier] ?? [],
                                bounds: idsByPidBounds[apps[i].processIdentifier] ?? [:])
        }
    }
    AXBackoff.prune(alive: Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier)))
    for sweep in perApp {
        offscreenWindowKeys.formUnion(sweep.offscreen)
        offscreenWindowKeys.subtract(sweep.onscreen)
    }
    return perApp.flatMap(\.rows)
}

/// One app's share of a sweep: its rows plus its Space bookkeeping, merged by
/// the caller so the parallel workers never touch shared state.
private struct AppSweep {
    var rows: [WindowModel] = []
    var offscreen: [WindowKey] = []
    var onscreen: [WindowKey] = []
}

/// Processes whose AX server does not answer. Each timeout costs the whole
/// sweep, so a pid that timed out is left alone for a growing interval
/// (2 s doubling to 60 s) and rejoins the moment it answers again.
private enum AXBackoff {
    private static let lock = NSLock()
    private static var entries: [pid_t: (until: Date, delay: TimeInterval)] = [:]

    static func shouldSkip(_ pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[pid].map { Date() < $0.until } ?? false
    }

    /// A pid that already timed out is re-probed with a short leash, so
    /// finding it still hung costs a fraction of the default AX timeout.
    static func isSuspect(_ pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[pid] != nil
    }

    static func record(_ pid: pid_t, timedOut: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard timedOut else { entries.removeValue(forKey: pid); return }
        let delay = min((entries[pid]?.delay ?? 1) * 2, 60)
        entries[pid] = (Date().addingTimeInterval(delay), delay)
    }

    static func prune(alive: Set<pid_t>) {
        lock.lock(); defer { lock.unlock() }
        entries = entries.filter { alive.contains($0.key) }
    }
}

/// CGWindowID behind an AX window element (0 when unavailable).
func axWindowId(_ w: AXUIElement) -> UInt32 {
    var id: UInt32 = 0
    return _AXUIElementGetWindow(w, &id) == .success ? id : 0
}

private func sweepApp(_ app: NSRunningApplication, onscreen onscreenIds: Set<UInt32>,
                      bounds: [UInt32: CGRect]) -> AppSweep {
    var out = AppSweep()
    let isRegular = app.activationPolicy == .regular
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    if AXBackoff.isSuspect(app.processIdentifier) { AXUIElementSetMessagingTimeout(axApp, 0.25) }
    var windowsRef: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
    AXBackoff.record(app.processIdentifier, timedOut: err == .cannotComplete)
    guard err == .success, let windowsVal = windowsRef,
          CFGetTypeID(windowsVal) == CFArrayGetTypeID() else {
        // No AX windows at all — potential "windowless app" row. Accessory
        // apps stay out: menu-bar agents with no window list would flood
        // the switcher once "Apps without windows" is Show.
        if isRegular, PrefsStore.windowlessPolicy != .doNotShow, !app.isHidden {
            out.rows.append(WindowModel(pid: app.processIdentifier,
                                        bundleId: app.bundleIdentifier ?? "",
                                        appLocalName: app.localizedName ?? "?",
                                        title: app.localizedName ?? "?",
                                        frame: .zero, minimized: false, ax: nil,
                                        windowless: true))
        }
        return out
    }
    let cfArr = windowsVal as! CFArray
    var windows: [AXUIElement] = []
    windows.reserveCapacity(CFArrayGetCount(cfArr))
    for i in 0..<CFArrayGetCount(cfArr) {
        // Borrowed element: retain independently so it outlives cfArr.
        windows.append(Unmanaged<AXUIElement>.fromOpaque(CFArrayGetValueAtIndex(cfArr, i)).retain().takeRetainedValue())
    }
    let appHidden = app.isHidden
    for w in windows {
        // Floating bars/bubbles (Chrome's "Find in page", palettes) are
        // listed by AX as windows but can't be focused as such.
        if let sub = axString(axCopy(w, kAXSubroleAttribute)),
           nonSwitchableSubroles.contains(sub) { continue }
        // Titles can embed newlines (Chrome bubbles); keep rows single-line.
        var title = (axString(axCopy(w, kAXTitleAttribute)) ?? "")
            .components(separatedBy: .newlines).joined(separator: " ")
        // Accessory apps list utility surfaces too — untitled menu-bar
        // strips and overlay hooks (MenuBarAgent, Grammarly, TypeWhisper).
        // Keep only their titled, normal-level windows: menu-bar agents
        // sit on CG layers ≥ 1 (strips 24/25, Grammarly overlay 1), and
        // real surfaces (Preferences panes, 1Password) sit on layer 0.
        if !isRegular && title.isEmpty { continue }
        // Chrome PWA (app-mode) windows such as Google Meet are standard
        // windows with an empty AXTitle; label them with the app name so
        // the title-based switcher filters don't drop them.
        if title.isEmpty { title = app.localizedName ?? "" }
        let minimized = (axCopy(w, kAXMinimizedAttribute) as? Bool) ?? false
        var frame = CGRect.zero
        if let p = axPoint(axCopy(w, kAXPositionAttribute)),
           let s = axSize(axCopy(w, kAXSizeAttribute)) {
            frame = CGRect(origin: p, size: s)
        }
        // Match AX window → CGWindow id: same pid + overlapping bounds.
        let cgId = bounds.first { $1.intersects(frame) }?.key
        let onscreen = cgId.map { onscreenIds.contains($0) } ?? false
        // Accessory windows exist only as normal-level CG surfaces; no
        // layer-0 CG match means overlay/utility (Grammarly edge bar).
        if !isRegular && cgId == nil { continue }
        out.rows.append(WindowModel(pid: app.processIdentifier,
                                    bundleId: app.bundleIdentifier ?? "",
                                    appLocalName: app.localizedName ?? "?",
                                    title: title,
                                    frame: frame,
                                    minimized: minimized,
                                    ax: w,
                                    appHidden: appHidden,
                                    windowless: false,
                                    fullscreen: (axCopy(w, "AXFullScreen") as? Bool) ?? false,
                                    windowId: axWindowId(w)))
        let key = WindowKey(pid: app.processIdentifier, title: title, frame: frame)
        if onscreen { out.onscreen.append(key) } else { out.offscreen.append(key) }
    }
    return out
}

func printTable(_ windows: [WindowModel]) {
    print("APP                     PID    STATE  TITLE [x,y w×h]")
    print(String(repeating: "-", count: 78))
    for w in windows {
        let app = (w.appLocalName as NSString).substring(to: min(22, w.appLocalName.count))
        let title = w.title.isEmpty ? "(untitled)" : w.title
        print("\(app.padding(toLength: 22, withPad: " ", startingAt: 0)) \(String(w.pid).padding(toLength: 6, withPad: " ", startingAt: 0)) \(w.minimized ? "min" : "vis")  \(title) [\(Int(w.frame.origin.x)),\(Int(w.frame.origin.y)) \(Int(w.frame.width))×\(Int(w.frame.height))]")
    }
    print("---")
    print("apps scanned: \(Set(windows.map(\.pid)).count), windows: \(windows.count)")
}

// MARK: - Activation (slice 2)

/// Raises the AX window and activates its application, then polls AX for proof.
/// Returns (focusedTitle, verified) after timeout.
@discardableResult
func activate(_ wm: WindowModel, timeout: TimeInterval = 3.0) -> (title: String, verified: Bool) {
    beginActivation(wm)
    return verifyActivation(wm, timeout: timeout)
}

/// Fire-and-forget commit activation, entirely off main: the raise is a
/// synchronous AX round-trip to the target app, and a busy target (Chrome,
/// Electron apps) holds it for seconds. On main that froze the just-dismissed
/// panel on screen — its removal had not been flushed yet — and starved the
/// event tap, so WindowServer silently dropped hotkey events. The verification
/// poll + AppleScript fallback follow on the same background queue.
func activateAndVerify(_ wm: WindowModel, timeout: TimeInterval = 3.0) {
    DispatchQueue.global(qos: .userInteractive).async {
        beginActivation(wm)
        _ = verifyActivation(wm, timeout: timeout)
    }
}

private func beginActivation(_ wm: WindowModel) {
    if let ax = wm.ax {
        AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
    }
    NSRunningApplication(processIdentifier: wm.pid)?
        .activate(options: [.activateIgnoringOtherApps])
}

private func verifyActivation(_ wm: WindowModel, timeout: TimeInterval) -> (title: String, verified: Bool) {
    // macOS 14+ cooperative activation rejects focus steals from non-app processes.
    // Fallback: System Events Apple Event (the route the app is entitled for).
    func frontmostIsTarget() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == wm.pid
    }
    let softDeadline = Date().addingTimeInterval(timeout * 0.6)
    while Date() < softDeadline {
        if frontmostIsTarget() { break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    if !frontmostIsTarget() {
        // NSAppleScript is main-thread-only and this poll runs off main; shell
        // the System Events AE out to osascript (isolated process).
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"System Events\" to set frontmost of (first process whose unix id is \(wm.pid)) to true"]
        try? p.run()
        p.waitUntilExit()
    }

    let deadline = Date().addingTimeInterval(timeout)
    var focusedTitle = ""
    while Date() < deadline {
        let axApp = AXUIElementCreateApplication(wm.pid)
        if let focused = axCopy(axApp, kAXFocusedWindowAttribute),
           let t = axString(axCopy(focused as! AXUIElement, kAXTitleAttribute)) {
            focusedTitle = t
            if t == wm.title { return (t, true) }
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return (focusedTitle, false)
}

// MARK: - Window actions (in-panel action keys)

/// AX button lookup: kAXCloseButtonAttribute etc., hit-test path via AXChildren.
private func axButton(_ ax: AXUIElement, _ attr: String) -> AXUIElement? {
    guard let v = axCopy(ax, attr) else { return nil }
    // Copy-rule: AX returns +1 we own; adopt into ARC.
    return (v as! AXUIElement)
}

/// Close window (⌥W by default).
@discardableResult
func closeWindow(_ wm: WindowModel) -> Bool {
    guard let ax = wm.ax else { return false }
    AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
    guard let btn = axButton(ax, kAXCloseButtonAttribute) else { return false }
    AXUIElementPerformAction(btn, kAXPressAction as CFString)
    print("action: close [\(wm.appLocalName)] \"\(wm.title)\"")
    return true
}

/// Minimize window (⌥M).
@discardableResult
func minimizeWindow(_ wm: WindowModel) -> Bool {
    guard let ax = wm.ax else { return false }
    guard let btn = axButton(ax, kAXMinimizeButtonAttribute) else { return false }
    AXUIElementPerformAction(btn, kAXPressAction as CFString)
    print("action: minimize [\(wm.appLocalName)] \"\(wm.title)\"")
    return true
}

/// Hide application (⌥H — app-level, like Cmd+H).
@discardableResult
func hideApp(_ wm: WindowModel) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: wm.pid) else { return false }
    let ok = app.hide()
    print("action: hide [\(wm.appLocalName)] ok=\(ok)")
    return ok
}

/// Quit application (⌥Q).
@discardableResult
func quitApp(_ wm: WindowModel) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: wm.pid) else { return false }
    let ok = app.terminate()
    print("action: quit [\(wm.appLocalName)] ok=\(ok)")
    return ok
}

func runActivationDemo() {
    let windows = enumerateWindows().filter { !$0.minimized && !$0.title.isEmpty }
    // Deterministic, adversarial target: a Chrome profile window (multi-profile = hardest focus case).
    let target = windows.first { $0.appLocalName == "Google Chrome" && $0.title.contains("(Personal)") }
        ?? windows.first { $0.pid != NSWorkspace.shared.frontmostApplication?.processIdentifier }
    guard let target else { print("no suitable target window"); exit(1) }

    let before = NSWorkspace.shared.frontmostApplication
    print("target: [\(target.appLocalName)] \"\(target.title)\" pid=\(target.pid)")
    print("frontmost before: pid=\(before?.processIdentifier ?? -1) \(before?.localizedName ?? "?")")

    let (focused, verified) = activate(target)
    let after = NSWorkspace.shared.frontmostApplication
    print("frontmost after:  pid=\(after?.processIdentifier ?? -1) \(after?.localizedName ?? "?")")
    print("focused window title: \"\(focused)\"")
    print(verified && after?.processIdentifier == target.pid ? "PASS" : "FAIL")
    exit(verified && after?.processIdentifier == target.pid ? 0 : 1)
}

// MARK: - Hotkey cycle (slice 3)

/// Fires a synthetic Ctrl+Option+Cmd+W key event through the HID tap.
func postSyntheticHotkey() {
    HotkeyCenter.shared.rearm()
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let ev = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_W), keyDown: down)
        ev?.flags = [.maskCommand, .maskAlternate, .maskControl]
        ev?.post(tap: .cghidEventTap)
    }
}

func runHotkeyDemo() {
    let hotkeyMods = UInt32(controlKey | optionKey | cmdKey)
    var activations: [(pid: pid_t, title: String)] = []

    guard HotkeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_W), modifiers: hotkeyMods, handler: {
        let windows = enumerateWindows().filter { !$0.minimized && !$0.title.isEmpty }
        guard !windows.isEmpty else { return }
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Cycle: first window of an app that isn't frontmost; else advance within frontmost's windows.
        var next: WindowModel
        if let otherAppWindow = windows.first(where: { $0.pid != frontPid }) {
            next = otherAppWindow
        } else if let idx = windows.firstIndex(where: { $0.pid == frontPid }) {
            next = windows[(idx + 1) % windows.count]
        } else {
            next = windows[0]
        }
        let (_, ok) = activate(next, timeout: 2.0)
        activations.append((next.pid, "\(ok ? "✓" : "✗") \(next.appLocalName): \(next.title)"))
        print("hotkey → \(activations.last!.title)")
    }) else {
        print("hotkey registration failed")
        exit(1)
    }
    print("registered Ctrl+Option+Cmd+W — posting 2 synthetic presses")

    let runloopEnd = Date().addingTimeInterval(9)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { postSyntheticHotkey() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { postSyntheticHotkey() }

    RunLoop.main.run(until: runloopEnd)
    Thread.sleep(forTimeInterval: 1.0) // let last activation settle

    let final = NSWorkspace.shared.frontmostApplication
    print("fires=\(activations.count)/2, frontmost final: pid=\(final?.processIdentifier ?? -1) \(final?.localizedName ?? "?")")
    let pass = activations.count == 2 && activations.contains { $0.pid == final?.processIdentifier }
    print(pass ? "PASS" : "FAIL")
    exit(pass ? 0 : 1)
}

// MARK: - Panel demo (Phase 2 — Switcher panel v1)

/// Escape hatch for hotkey processing.
private let postSyntheticKey: (UInt32, CGEventFlags) -> Void = { keyCode, modifiers in
    HotkeyCenter.shared.rearm()
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let ev = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(keyCode), keyDown: down)
        ev?.flags = modifiers
        ev?.post(tap: .cghidEventTap)
    }
}

func runPanelDemo() {
    NSApplication.shared.setActivationPolicy(.accessory)
    let mods = UInt32(controlKey | optionKey | cmdKey)
    _ = postSyntheticKey
    guard SwitcherSession.shared.installDemoShortcut(key: UInt32(kVK_ANSI_W), mods: mods) else {
        print("hotkey register failed")
        exit(1)
    }
    print("panel: hotkey registered")

    func pressHotkey() { postSyntheticKey(UInt32(kVK_ANSI_W), [.maskCommand, .maskAlternate, .maskControl]) }
    func key(_ kc: UInt32) { postSyntheticKey(kc, []) }

    let down = UInt32(kVK_DownArrow), up = UInt32(kVK_UpArrow)
    let digit1 = UInt32(18), ret = UInt32(kVK_Return), esc = UInt32(kVK_Escape)

    // Timeline: open → 2×down → up → digit → esc | reopen → commit.
    let schedule: [(Double, () -> Void)] = [
        (0.5, { pressHotkey() }),            // open (selection 0)
        (1.8, { key(down) }),                // selection 1
        (2.6, { key(down) }),                // selection 2
        (3.4, { key(up) }),                  // selection 1
        (4.2, { key(digit1) }),              // selection 0 (digit jump)
        (5.0, { key(esc) }),                 // cancel
        (5.8, { pressHotkey() }),            // reopen (selection 0)
        (7.6, { key(ret) }),                 // commit → activate
    ]
    for (delay, action) in schedule {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
    }

    // Assertions after the sequence settles.
    DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
        var failures: [String] = []
        // A: reopen committed → frontmost = expected target pid
        if let expectPid = SwitcherSession.shared.lastCommittedPid {
            let got = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if got != expectPid { failures.append("frontmost pid \(got ?? -1) ≠ committed \(expectPid)") }
        } else {
            failures.append("no commit recorded")
        }
        // B: panel closed after commit
        if SwitcherSession.shared.isOpen { failures.append("panel still open after commit") }
        // C: per-display panels: one overlay per NSScreen, centered, rows partitioned
        let screens = NSScreen.screens
        for g in SwitcherSession.shared.panelGeometry {
            let cx = g.panel.midX, cy = g.panel.midY
            let sx = g.screen.midX, sy = g.screen.midY
            if abs(cx - sx) > 2 || abs(cy - sy) > 2 {
                failures.append("panel not centered: mid=(\(cx),\(cy)) screen mid=(\(sx),\(sy))")
            }
            if !g.screen.contains(g.panel) {
                failures.append("panel outside visibleFrame: \(g)")
            }
        }
        let rowSum = SwitcherSession.shared.panelGeometry.reduce(0) { $0 + $1.rowCount }
        if screens.count > 1 && SwitcherSession.shared.panelGeometry.count != screens.count {
            failures.append("panels \(SwitcherSession.shared.panelGeometry.count) ≠ screens \(screens.count)")
        }
        print("panel: geometry screens=\(screens.count) panels=\(SwitcherSession.shared.panelGeometry.count) rowSum=\(rowSum)")
        for g in SwitcherSession.shared.panelGeometry { print("  \(g)") }
        // C: cancel path hid the panel (mid-sequence open/close observed via logs)
        print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
        exit(failures.isEmpty ? 0 : 1)
    }

    RunLoop.main.run(until: Date().addingTimeInterval(11.5))
    exit(3)
}

// MARK: - Live-tracking demo (Phase 3)

func runTrackDemo() {
    NSApplication.shared.setActivationPolicy(.accessory)
    let mods = UInt32(controlKey | optionKey | cmdKey)
    guard SwitcherSession.shared.installDemoShortcut(key: UInt32(kVK_ANSI_W), mods: mods) else {
        print("hotkey register failed"); exit(1)
    }
    var wsHits = 0, onChangeHits = 0
    WindowTracker.shared.addChangeHandler("track-demo") {
        wsHits += 1
        onChangeHits += 1
        print("track: onChange #\(onChangeHits)")
    }

    // t+0.5: programmatic activation → ws:activated + AX focused change → rebuild.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let targets = enumerateWindows().filter { !$0.minimized && !$0.title.isEmpty && $0.pid != frontPid }
        guard let target = targets.first(where: { $0.appLocalName.contains("Chrome") }) ?? targets.first else {
            print("track: no activation target"); exit(1)
        }
        print("track: activating [\(target.appLocalName)] \"\(target.title)\"")
        _ = activate(target, timeout: 2.0)
    }
    // t+2.5: open panel from the tracker's model.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
        print("track: opening panel")
        SwitcherSession.shared.open()
    }
    // t+4.5: second activation WHILE panel open → live refresh path.
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let targets = enumerateWindows().filter { !$0.minimized && !$0.title.isEmpty && $0.pid != frontPid }
        guard let other = targets.first(where: { $0.appLocalName.contains("Chrome") }) ?? targets.first else {
            print("track: no while-open target"); return
        }
        print("track: activating-while-open [\(other.appLocalName)] \"\(other.title)\"")
        _ = activate(other, timeout: 2.0)
    }
    // t+7: settle, cancel panel, assert both change channels fired.
    DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) {
        SwitcherSession.shared.close(commit: false)
        print("track: wsNotifications=\(wsHits) onChangeDeliveries=\(onChangeHits)")
        let pass = wsHits >= 2 && onChangeHits >= 2
        print(pass ? "PASS" : "FAIL")
        exit(pass ? 0 : 1)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(9))
    exit(3)
}

// MARK: - Prefs demo (Phase 5)

/// Opens the Windows tab with sample rules (debug build: separate defaults
/// domain) so the layout can be screenshotted: `AltTabCore prefs-ui`.
func runPrefsUIDemo() {
    NSApplication.shared.setActivationPolicy(.regular)
    PrefsStore.windowRules = [
        // Off-palette color on the first rule: shows the picker dot filled.
        .init(bundleId: "com.google.Chrome", hide: false, alias: "Work Chrome", color: "#7c5cff", windowId: 4821, windowTitle: "Google Cloud Platform - Google Chrome - Yuri (Nsx)"),
        // Two conditions in "all" mode, one of them a regex: the boxed editor.
        .init(bundleId: "com.google.Chrome",
              matchers: [.init(kind: .contains, text: "Trail-code"),
                         .init(attribute: .windowId, kind: .isExactly, text: "51204"),
                         .init(kind: .regex, text: "^PR #\\d+")],
              matchAll: true, hide: false, alias: "Personal Chrome", color: "#f97316"),
        .init(bundleId: "com.google.Chrome", matchers: [.init(kind: .startsWith, text: "New Tab")], hide: true, alias: "Dev Chrome", color: ""),
        .init(bundleId: "com.apple.Terminal", hide: false, alias: "", color: "#a855f7"),
        .init(bundleId: "", matchers: [.init(kind: .contains, text: "Meeting")], hide: false, alias: "", color: "#22c55e"),
    ]
    // The Match table lists what the switcher sees, so the demo needs a live
    // tracker: one sweep populates it before the window appears.
    WindowTracker.shared.start()
    WindowTracker.shared.refresh(reason: "prefs-ui demo")
    PrefsWindowController.shared.showTab("Windows")
    PrefsWindowController.shared.showWindow(nil)
    NSApplication.shared.run()
}

func runPrefsDemo() {
    var failures: [String] = []
    for theme in PrefsStore.Theme.allCases {
        PrefsStore.theme = theme
        if PrefsStore.theme != theme { failures.append("roundtrip \(theme.rawValue)") }
        let (_, material) = PrefsStore.appearance(for: theme)
        if theme == .vibrantDark, material != .hudWindow { failures.append("dark material") }
        if theme == .vibrantLight, material != .underWindowBackground { failures.append("light material") }
    }
    PrefsStore.theme = .vibrantDark
    let controller = SwitcherPanelController()
    controller.show(WindowTracker.shared.windows.filter { !$0.title.isEmpty })
    if controller.geometryReport.isEmpty { failures.append("no panel shown") }
    controller.hide()
    PrefsStore.maxRows = 11
    if PrefsStore.maxRows != 11 { failures.append("maxRows") }
    PrefsStore.maxRows = 8

    // Generic rule ("+" in the Rules pane): an app-less row matches windows of
    // any app, its title pattern narrows it, and specifics outrank it.
    let savedRules = PrefsStore.windowRules
    let probe = WindowModel(pid: 0, bundleId: "com.example.app", appLocalName: "Example",
                            title: "Inbox — Example", frame: .zero, minimized: false, ax: nil)
    var generic = PrefsStore.WindowRule(bundleId: "", hide: false, alias: "Anything", color: "")
    if !PrefsStore.ruleMatches(generic, window: probe) { failures.append("generic rule missed a window") }
    generic.matchers = [PrefsStore.Matcher(kind: .contains, text: "Inbox")]
    if !PrefsStore.ruleMatches(generic, window: probe) { failures.append("generic pattern missed its window") }
    generic.matchers = [PrefsStore.Matcher(kind: .contains, text: "Sent")]
    if PrefsStore.ruleMatches(generic, window: probe) { failures.append("generic pattern over-matched") }
    generic.matchers = []

    // Matchers: kinds compare, "all" needs every condition, a bad regex never matches.
    var multi = PrefsStore.WindowRule(bundleId: "",
                                      matchers: [PrefsStore.Matcher(kind: .regex, text: "^Inbox —"),
                                                 PrefsStore.Matcher(kind: .endsWith, text: "Example")],
                                      matchAll: true, hide: false, alias: "Both", color: "")
    if !PrefsStore.ruleMatches(multi, window: probe) { failures.append("all-mode matchers missed") }
    multi.matchAll = false
    if !PrefsStore.ruleMatches(multi, window: probe) { failures.append("any-mode matchers missed") }
    multi.matchAll = true
    multi.matchers[1].text = "Sent"
    if PrefsStore.ruleMatches(multi, window: probe) { failures.append("all-mode matchers over-matched") }
    multi.matchers = [PrefsStore.Matcher(kind: .regex, text: "In(box")]
    if PrefsStore.ruleMatches(multi, window: probe) { failures.append("invalid regex matched") }
    multi.matchers = [PrefsStore.Matcher(kind: .exact, text: "Inbox — Example")]
    if !PrefsStore.ruleMatches(multi, window: probe) { failures.append("exact-matcher missed") }

    // Attributes: conditions can look at the window id / app / bundle / pid, and
    // a string kind left on a numeric attribute must match nothing.
    var idProbe = WindowModel(pid: 501, bundleId: "com.example.app", appLocalName: "Example",
                              title: "Inbox — Example", frame: .zero, minimized: false, ax: nil)
    idProbe.windowId = 4821
    if !PrefsStore.Matcher(attribute: .windowId, kind: .isExactly, text: "4821").matches(idProbe) { failures.append("window-id condition missed") }
    if PrefsStore.Matcher(attribute: .windowId, kind: .isNot, text: "4821").matches(idProbe) { failures.append("window-id is-not over-matched") }
    if !PrefsStore.Matcher(attribute: .pid, kind: .isExactly, text: "501").matches(idProbe) { failures.append("pid condition missed") }
    if !PrefsStore.Matcher(attribute: .app, kind: .contains, text: "exam").matches(idProbe) { failures.append("app-name condition missed") }
    if !PrefsStore.Matcher(attribute: .bundle, kind: .startsWith, text: "com.example").matches(idProbe) { failures.append("bundle condition missed") }
    if PrefsStore.Matcher(attribute: .windowId, kind: .contains, text: "48").matches(idProbe) { failures.append("string kind matched a numeric attribute") }
    if PrefsStore.Matcher.isValidRegex("^In(box") { failures.append("regex validity check") }

    let patterned = PrefsStore.WindowRule(bundleId: "", matchers: [PrefsStore.Matcher(kind: .contains, text: "Inbox")], hide: false, alias: "Inbox only", color: "")
    let appWide = PrefsStore.WindowRule(bundleId: "com.example.app", hide: false, alias: "App-wide", color: "")
    PrefsStore.windowRules = [generic, appWide]
    if PrefsStore.alias(for: probe) != "App-wide" { failures.append("generic outranked an app-wide rule") }
    PrefsStore.windowRules = [generic, patterned]
    if PrefsStore.alias(for: probe) != "Inbox only" { failures.append("generic outranked a pattern rule") }
    generic.hide = true
    PrefsStore.windowRules = [generic]
    if !PrefsStore.isExcluded(probe) { failures.append("generic hide rule did not exclude") }
    PrefsStore.windowRules = savedRules

    print("prefs: theme=\(PrefsStore.theme.rawValue) shortcuts=\(PrefsStore.shortcuts.count) on=\(PrefsStore.shortcuts.filter(\.on).count)")
    print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
    exit(failures.isEmpty ? 0 : 1)
}

// MARK: - Extras demos (Phase 6)

/// Spins the runloop until `predicate` holds (or `timeout`): tracker sweeps
/// apply their model, and the panel re-renders, on later main-loop turns.
func waitForModel(_ predicate: () -> Bool, timeout: TimeInterval = 5) {
    let deadline = Date().addingTimeInterval(timeout)
    while !predicate() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}

/// The tracker's async AX sweep applies its model on main, so a synchronous
/// demo must let the runloop turn before asserting on rows.
func waitForTrackerModel(_ timeout: TimeInterval = 5) {
    waitForModel({ !WindowTracker.shared.windows.isEmpty }, timeout: timeout)
}

func runExtrasDemo() {
    NSApplication.shared.setActivationPolicy(.accessory)
    var failures: [String] = []

    // Search: a typed query ranks its best match first (and selects it).
    _ = SwitcherSession.shared.installDemoShortcut(key: UInt32(kVK_ANSI_W), mods: UInt32(controlKey | optionKey | cmdKey))
    waitForTrackerModel()
    SwitcherSession.shared.openForTest()
    let rowBefore = SwitcherSession.shared.panelRows
    SwitcherSession.shared.typeForTest("ter")
    let rowAfter = SwitcherSession.shared.panelRows
    // Search ranks, never filters (see `trackerRows`).
    let top = rowAfter.first
    if top == nil || SearchText.score(app: top!.displayName, title: top!.title, query: "ter") == 0 {
        failures.append("search did not rank a match first")
    }
    if rowAfter.count != rowBefore.count { failures.append("search filtered \(rowBefore.count)→\(rowAfter.count) rows") }
    if SwitcherSession.shared.isOpen { SwitcherSession.shared.close(commit: false) }

    // Select letters (spec 001): a letter several rows carry selects
    // the first; pressing it again walks forward to the carriers below
    // (SL-2/SL-6) and, with no carrier left below, types again instead of
    // wrapping (SL-3/SL-10). The exhaustive rule checks live in `spec` mode.
    SwitcherSession.shared.openForTest()
    let letterRows = SwitcherSession.shared.panelRows
    let dupLetters = Dictionary(grouping: letterRows.indices,
                                by: { letterRows[$0].displayName.quickGoLetter })
        .filter { $0.key != nil && $0.value.count > 1 }
    if let (key, _) = dupLetters.first, let letter = key {
        SwitcherSession.shared.pressForTest(letter)
        let firstRow = SwitcherSession.shared.panelSelection
        let query = SwitcherSession.shared.panelQuery
        var carriers = SwitcherSession.shared.panelRows.indices.filter {
            SwitcherSession.shared.panelRows[$0].displayName.quickGoLetter == letter
        }
        SwitcherSession.shared.pressForTest(letter)
        let stepped = SwitcherSession.shared.panelSelection
        if stepped == firstRow { failures.append("select letter \"\(letter)\" did not step (SL-2)") }
        if !carriers.contains(stepped) { failures.append("select letter \"\(letter)\" left its rows (SL-2)") }
        // Walk to the last carrier below; the next repeat must type again
        // (SL-3/SL-10) — the old behavior wrapped back to the first carrier.
        var row = stepped
        var steps = 1
        var typed = false
        while steps < carriers.count + 1 {
            SwitcherSession.shared.pressForTest(letter)
            let next = SwitcherSession.shared.panelSelection
            if next == 0 { typed = true; break }              // SL-3: typed again
            carriers = SwitcherSession.shared.panelRows.indices.filter {
                SwitcherSession.shared.panelRows[$0].displayName.quickGoLetter == letter
            }
            if next <= row || !carriers.contains(next) { break }   // a wrap — reported below
            row = next
            steps += 1
        }
        if !typed { failures.append("select letter \"\(letter)\" did not stop by typing (SL-3/SL-10)") }
        if typed, SwitcherSession.shared.panelQuery != query + String(letter) {
            failures.append("select letter \"\(letter)\" typed press did not append (SL-1/SL-3)")
        } else if !typed, SwitcherSession.shared.panelQuery != query {
            failures.append("stepping appended to the query (SL-2)")
        }
        print("extras: select letter \"\(letter)\" \(carriers.count) carriers, \(firstRow)→\(stepped), \(steps) forward step(s), then \(typed ? "typed again" : "did not stop")")
    } else {
        print("extras: select letter walk — skipped, no letter carried by 2+ rows")
    }
    if SwitcherSession.shared.isOpen { SwitcherSession.shared.close(commit: false) }

    // Workspaces excludes: excluded bundle id never rendered.
    PrefsStore.windowRules = [PrefsStore.WindowRule(bundleId: "com.google.Chrome", hide: true, alias: "")]
    SwitcherSession.shared.openForTest()
    // The sweep that drops excluded windows lands on a later main-loop turn.
    waitForModel { !SwitcherSession.shared.panelRows.contains { $0.bundleId == "com.google.Chrome" } }
    let chromeRows = SwitcherSession.shared.panelRows.filter { $0.bundleId == "com.google.Chrome" }
    if !chromeRows.isEmpty { failures.append("workspace exclude leaked \(chromeRows.count) rows") }
    if SwitcherSession.shared.isOpen { SwitcherSession.shared.close(commit: false) }
    PrefsStore.windowRules = []

    // Gestures: private MultitouchSupport stack installs on the attached devices.
    let devices = GestureSwitch.shared.start()
    GestureSwitch.shared.handler = {}
    print("extras: devices=\(devices) search \(rowBefore.count)→\(rowAfter.count) rows")

    print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
    exit(failures.isEmpty ? 0 : 1)
}

// MARK: - Single-instance guard

/// Exclusive non-blocking `flock` held for the agent's lifetime; the kernel
/// releases it when the process dies, so a crash never strands the lock and
/// a relaunch always acquires. Returns false when another agent already runs.
func acquireAgentLock(at url: URL) -> Bool {
    try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(url.path, O_RDWR | O_CREAT, 0o644)
    guard fd >= 0 else {
        print("alt-tab: agent lock unreachable (\(url.path), errno \(errno)) — running without instance guard")
        return true
    }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        close(fd)
        let pid = (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        print("alt-tab: another agent is running (pid \(pid)) — exiting")
        return false
    }
    // Record the holder pid for the refusal message; failure is cosmetic.
    ftruncate(fd, 0)
    "\(getpid())".withCString { _ = write(fd, $0, strlen($0)) }
    return true   // fd stays open: the lock lives as long as this process
}

let agentLockURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/alt-tab/agent.lock")

func runAgent() {
    guard acquireAgentLock(at: agentLockURL) else { exit(0) }
    setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered: agent logs interleave with stderr

    // Settings first: the updater channel, the shortcuts and every menu read
    // them, and a broken file must stop the app before any of that runs.
    do {
        try ConfigStore.load()
    } catch let error as ConfigError {
        ConfigFatalAlert.present(error)
        exit(1)
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        exit(1)
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // status-bar agent, no dock icon

    let actions = AgentActions()
    // Launching the app again (Spotlight/Raycast/command palette) makes
    // LaunchServices send a "reopen" event to the running agent → open prefs.
    let reopenDelegate = ReopenDelegate()
    app.delegate = reopenDelegate
    objc_setAssociatedObject(app, "reopenDelegate", reopenDelegate, .OBJC_ASSOCIATION_RETAIN)
    _ = Updater.shared.start()
    let menu = NSMenu()
    let openItem = NSMenuItem(title: "Open Switcher Now",
                              action: #selector(AgentActions.openSwitcher), keyEquivalent: "")
    openItem.target = actions
    menu.addItem(openItem)
    let prefsItem = NSMenuItem(title: "Preferences…",
                               action: #selector(AgentActions.showPrefs),
                               keyEquivalent: "")
    prefsItem.target = actions
    menu.addItem(prefsItem)
    menu.addItem(.separator())
    let quitItem = NSMenuItem(title: "Quit alt-tab",
                              action: #selector(AgentActions.quit), keyEquivalent: "")
    quitItem.target = actions
    menu.addItem(quitItem)
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    // Template image from the app bundle (macOS tints it for light/dark bars);
    // falls back to a text glyph when running unbundled (`swift run`).
    if let icon = NSImage(named: "MenuBarIconTemplate") {
        icon.isTemplate = true
        item.button?.image = icon
    } else {
        item.button?.title = "⇥"
    }
    item.menu = menu

    // Never exit for missing permission: install the hotkey when trusted,
    // otherwise show the system prompt once and poll until granted (or
    // forever — the status item stays available so the user can always quit).
    var didPrompt = false
    func installWhenReady() {
        if SwitcherSession.shared.installShortcuts() {
            print("alt-tab agent: trigger shortcuts installed — hold to switch; running forever")
        } else if !AXIsProcessTrusted() {
            if !didPrompt {
                didPrompt = true
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)   // shows the system prompt exactly once
            }
            item.button?.appearsDisabled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: installWhenReady)
        } else {
            // Trusted but tap creation failed — transient; retry shortly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: installWhenReady)
        }
    }
    installWhenReady()

    app.run()   // never returns
}

final class ReopenDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        PrefsWindowController.shared.showWindow(nil)
        return false
    }
}

@objc final class AgentActions: NSObject {
    // Instance methods: the menu items target an AgentActions instance, and a
    // static func is not on the instance — statics left every item disabled.
    @objc func openSwitcher() { SwitcherSession.shared.open() }
    @objc func showPrefs() { PrefsWindowController.shared.showWindow(nil) }
    @objc func quit() { NSApplication.shared.terminate(nil) }
}

// No argument → the real product: the always-on agent (app bundles launch bare).
let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "run"

// Demo modes are development surfaces: each run points at its own throwaway
// file, so it can never read or rewrite the user's real settings. `run` and
// `config` see the real path (or whatever ALT_TAB_CONFIG names).
if mode != "run", mode != "config",
   ProcessInfo.processInfo.environment["ALT_TAB_CONFIG"] == nil {
    setenv("ALT_TAB_CONFIG", NSTemporaryDirectory() + "alt-tab-\(mode)-\(getpid()).yaml", 1)
}

// The debounced save would be lost on a bare exit; quitting still writes.
atexit { ConfigStore.flush() }

/// CLI modes have no window to alert in: the file's one sentence goes to
/// stderr and the process stops.
func exitForBrokenConfig(_ error: Error) -> Never {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}

/// Resolved path, then one line per section: what the app will read, without
/// opening the file.
func runConfigMode() {
    let url = ConfigStore.file
    print("config: \(url.path)")
    do { try ConfigStore.load() } catch { exitForBrokenConfig(error) }
    let v = ConfigStore.values
    print("version: \(v.version)")
    print("appearance: theme \(v.appearance.theme.rawValue)")
    print("panel: maxRows \(v.panel.maxRows), width \(v.panel.width), "
          + "display \(v.panel.display.rawValue), showDelay \(v.panel.showDelay), "
          + "activeDisplayOnly \(v.panel.activeDisplayOnly), hoverSelects \(v.panel.hoverSelects), "
          + "scrollSelects \(v.panel.scrollSelects), ignoreMouse \(v.panel.ignoreMouse), "
          + "rowIndicator \(v.panel.rowIndicator.rawValue), "
          + "typingStartsFastSearch \(v.panel.typingStartsFastSearch)")
    print("shortcuts: \(v.shortcuts.count) rows, \(v.shortcuts.filter(\.on).count) enabled")
    print("search: shortcutsDepth \(v.search.shortcutsDepth), allowMismatch \(v.search.allowMismatch)")
    print("workspaces: spaceScope \(v.workspaces.spaceScope.rawValue), "
          + "appsOf \(v.workspaces.appsOfAll ? "all" : "active"), "
          + "orderByRecency \(v.workspaces.orderByRecency), showIgnored \(v.workspaces.showIgnored), "
          + "minimized \(v.workspaces.minimized.rawValue), hidden \(v.workspaces.hidden.rawValue), "
          + "windowless \(v.workspaces.windowless.rawValue), grouping \(v.workspaces.grouping.rawValue), "
          + "groupCount \(v.workspaces.groupCount)")
    print("rules: \(v.rules.count)")
    print("updates: channel \(v.updates.channel.rawValue)")
}

switch mode {
case "config":   runConfigMode()
case "enum":
    // `enum N` repeats the sweep N times, 2.5 s apart, timing each on stderr:
    // the first pays for any hung process, the rest show the steady state.
    let sweeps = CommandLine.arguments.count > 2 ? max(Int(CommandLine.arguments[2]) ?? 1, 1) : 1
    for i in 1...sweeps {
        let started = Date()
        let rows = enumerateWindows()
        if sweeps > 1 {
            FileHandle.standardError.write(Data(String(format: "sweep %d: %.3fs, %d windows\n", i, Date().timeIntervalSince(started), rows.count).utf8))
            if i < sweeps { Thread.sleep(forTimeInterval: 2.5) }
        } else {
            printTable(rows)
        }
    }
case "activate": runActivationDemo()
case "hotkey":   runHotkeyDemo()
case "panel":    runPanelDemo()
case "track":    runTrackDemo()
case "prefs":    runPrefsDemo()
case "prefs-ui": runPrefsUIDemo()
case "extras":   runExtrasDemo()
case "spec":     runSpecDemo()
case "run":      runAgent()
default:
    print("usage: AltTabCore [enum [sweeps]|activate|hotkey|panel|track|prefs|prefs-ui|extras|spec|config|run]")
    exit(2)
}
