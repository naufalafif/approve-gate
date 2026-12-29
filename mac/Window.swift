// Timed approvals: with "approval": {"windowSeconds": N} in the rules, approving one gated command
// also lets every other gated command run for the next N seconds. Without it, every one asks.
//
// The open window lives only in the settings helper's memory, never in a file: a program running as
// you could write a file and approve itself. The helper takes "open" only from the root-owned approve
// binary, which sends it only after a Touch ID or signed phone approval that said so. Without the
// helper (user mode) there is no window and every gated command asks.

import Foundation

let windowRange = 5...3600

/// The window length in the rules, or nil when every gated command asks. Out of range counts as nil.
func windowSeconds(_ rules: Rules?) -> Int? {
    rules?.approval?.windowSeconds.flatMap { windowRange.contains($0) ? $0 : nil }
}

/// "30 s", "5 min", "1 min 30 s".
func durationText(_ s: Int) -> String {
    let m = s / 60, r = s % 60
    return m == 0 ? "\(s) s" : r == 0 ? "\(m) min" : "\(m) min \(r) s"
}

/// The line both prompts show, so whoever approves sees that it covers more than this command.
func windowNotice(_ seconds: Int) -> String { "Also allows every gated command for the next \(durationText(seconds))" }

/// The window this call can use or open. nil when prompts are not timed, the helper is not running, or
/// the call could send a stored secret elsewhere (a CLI with broker secrets and an always-ask argument).
func usableWindow(_ rule: CLIRule?, _ args: [String], _ rules: Rules?) -> Int? {
    guard let seconds = windowSeconds(rules), systemMode, helperAvailable else { return nil }
    if rule?.hasSecrets == true, hasGatedArg(rule, args) { return nil }
    return seconds
}

// MARK: - Client

func windowIsOpen() -> Bool { (try? helperRequest(["op": "window-check"])) == "open" }

func openWindow(_ seconds: Int) {
    do { _ = try helperRequest(["op": "window-open", "seconds": seconds]) } catch {
        FileHandle.standardError.write("approve: the next command will ask again (\(error.localizedDescription))\n".data(using: .utf8)!)
    }
}

// MARK: - Helper side

/// One window per user: when it opened and how long the approver was told it lasts.
private var windows: [uid_t: (opened: UInt64, seconds: Int)] = [:]

/// Nanoseconds that keep counting during sleep and do not follow changes to the clock.
private func ticks() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

/// Any settings change closes every window.
func closeWindows() { windows = [:] }

func serveWindow(_ op: String, _ msg: [String: Any], uid: uid_t) -> String {
    // Read the rules each time, so nothing but the root-owned file decides whether windows exist.
    guard let configured = windowSeconds(loadRules()) else { windows[uid] = nil; return "ok closed" }
    switch op {
    case "window-open":
        guard let shown = msg["seconds"] as? Int, windowRange.contains(shown) else { return "error: bad request" }
        windows[uid] = (ticks(), min(shown, configured))
        return "ok open"
    case "window-check":
        guard let w = windows[uid], ticks() - w.opened < UInt64(w.seconds) * 1_000_000_000 else {
            windows[uid] = nil
            return "ok closed"
        }
        return "ok open"
    default:
        return "error: bad request"
    }
}
