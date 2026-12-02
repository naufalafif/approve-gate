// Claude Code PermissionRequest hook: Claude's own "allow this tool?" prompts go to the phone and a
// Mac dialog as plain Yes / No, with no fingerprint. Whichever answers first decides.
// Not paired, no answer in time, or anything unexpected: print nothing, so Claude shows its own
// dialog as before. This never allows anything by itself.

import Foundation

/// Tools whose prompt is a question or a plan to read, not a yes/no permission. Claude keeps those.
let permissionSkipTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

/// "mcp__notes__create_note" reads as "notes create_note"; built-in tools keep their name.
func toolLabel(_ tool: String) -> String {
    let parts = tool.components(separatedBy: "__")
    guard parts.count >= 3, parts[0] == "mcp" else { return visible(tool) }
    return visible(parts[1] + " " + parts[2...].joined(separator: "__"))
}

/// One line saying what the tool will do, for the prompt and the log.
func permissionSummary(_ tool: String, _ input: [String: Any]) -> String {
    func s(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    func plain(_ v: Any) -> String {
        if let v = v as? String { return v }
        if v is NSNumber { return "\(v)" }
        return String(data: (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed])) ?? Data(), encoding: .utf8) ?? ""
    }
    var text = ""
    for k in ["command", "file_path", "notebook_path", "url", "pattern", "query"] {
        if let v = s(k) { text = v; break }
    }
    var v = visible(text)
    if text.isEmpty {
        // One "key: value" line per argument; each line is escaped, the line breaks are real.
        let lines: [String] = input.keys.sorted().map { k in visible("\(k): \(plain(input[k]!))") }
        v = lines.joined(separator: "\n")
    }
    return v.count > 1000 ? String(v.prefix(1000)) + " [… \(v.count - 1000) MORE CHARACTERS NOT SHOWN]" : v
}

/// The Mac's answer: a dialog with No / Yes. Returns nil when it is closed without an answer.
func macYesNo(_ title: String, _ body: String, _ seconds: Int) async -> Outcome? {
    #if APPROVE_TEST
    FileHandle.standardError.write("TESTMAC \(title) | \(body.replacingOccurrences(of: "\n", with: " | "))\n".data(using: .utf8)!)
    switch ProcessInfo.processInfo.environment["APPROVE_TEST_MAC"] {
    case "approve": return .approved("mac")
    case "deny": return .denied("mac")
    default: return nil
    }
    #else
    func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
    let script = "display dialog \(q(body)) with title \(q(title)) buttons {\"No\", \"Yes\"} default button \"Yes\" cancel button \"No\" giving up after \(seconds)"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    return await withTaskCancellationHandler {
        await withCheckedContinuation { cont in
            p.terminationHandler = { proc in
                let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if text.contains("button returned:Yes"), !text.contains("gave up:true") { cont.resume(returning: .approved("mac")) }
                else if proc.terminationStatus != 0, proc.terminationReason == .exit { cont.resume(returning: .denied("mac")) } // "No" is the cancel button
                else { cont.resume(returning: nil) }
            }
        }
    } onCancel: { p.terminate() }
    #endif
}

func runPermissionHook() async -> Never {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tool = input["tool_name"] as? String, !permissionSkipTools.contains(tool),
          let c = loadConfig(), c.phonePublicKey != nil else { exit(0) }
    let toolInput = input["tool_input"] as? [String: Any] ?? [:]
    let summary = permissionSummary(tool, toolInput)
    let label = toolLabel(tool)
    let sid = input["session_id"] as? String ?? ""
    let caller = "Claude: " + visible(String((sessionTitle(sid) ?? "session \(sid.prefix(8))").prefix(80)))
    let cwd = (input["cwd"] as? String ?? FileManager.default.currentDirectoryPath).replacingOccurrences(of: home, with: "~")
    let now = Int(Date().timeIntervalSince1970)
    let id = UUID().uuidString.lowercased()
    let req: [String: Any] = [
        "type": "request", "kind": "permission", "id": id, "cli": label, "command": summary, "target": "",
        "production": false, "caller": caller, "callerKind": "claude", "cwd": cwd,
        "host": Host.current().localizedName ?? "Mac", "createdAt": now, "expiresAt": now + Int(timeoutSeconds),
    ]
    let plain = try! JSONSerialization.data(withJSONObject: req, options: [.sortedKeys])

    let outcome: Outcome = await withTaskGroup(of: Outcome?.self) { g in
        if askOnMac {
            g.addTask { await macYesNo("Claude wants to use \(label)", "\(summary.prefix(400))\n\nFrom: \(caller)\nIn: \(cwd)", Int(timeoutSeconds)) }
        }
        g.addTask {
            let stream = subscribe(c.resTopic, since: now - 2, c)
            do { try await publishRaw(c.reqTopic, plain, c) } catch { return nil }
            for await msg in stream where msg["type"] as? String == "response" && msg["id"] as? String == id {
                // Plain yes / no: the message is sealed with the pairing key, so only the paired
                // phone can send it. No signature is needed for a Claude permission prompt.
                return msg["decision"] as? String == "approve" ? .approved("phone") : .denied("phone")
            }
            return nil
        }
        // Answered in Claude's own dialog: Claude does not stop this hook, but the tool's result shows
        // up in the session transcript. Then stop asking elsewhere and say nothing.
        if let path = input["transcript_path"] as? String, let h = FileHandle(forReadingAtPath: path) {
            let start = h.seekToEndOfFile()
            g.addTask {
                var offset = start
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    h.seek(toFileOffset: offset)
                    let new = h.readDataToEndOfFile()
                    offset += UInt64(new.count)
                    if new.range(of: Data("\"tool_result\"".utf8)) != nil { return .approved("claude") }
                }
                return nil
            }
        }
        g.addTask { try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1e9)); return .timeout }
        var result: Outcome = .timeout
        var pending = (askOnMac ? 3 : 2) + (input["transcript_path"] is String ? 1 : 0)
        while pending > 0, let r = await g.next() {
            pending -= 1
            if let r { result = r; break }
        }
        g.cancelAll()
        return result
    }
    switch outcome {
    case .approved("phone"), .denied("phone"): break
    default: try? await publish(c.reqTopic, ["type": "cancel", "id": id], c)
    }

    let logCli = "claude:\(tool)"
    switch outcome {
    case .approved("claude"):
        log(logCli, summary, "answered-in-claude", "claude", "claude")
    case .approved(let via):
        log(logCli, summary, "approved", via, "claude")
        print(String(data: encodeHook(["behavior": "allow"]), encoding: .utf8)!)
    case .denied(let via):
        log(logCli, summary, "denied", via, "claude")
        print(String(data: encodeHook(["behavior": "deny", "message": "Declined on the \(via == "mac" ? "Mac" : "phone") (Approve Gate)."]), encoding: .utf8)!)
    case .timeout:
        // No answer: say nothing, so Claude shows its own dialog.
        log(logCli, summary, "timeout", "-", "claude")
    }
    exit(0)
}

func encodeHook(_ decision: [String: Any]) -> Data {
    let o: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
    return try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
}
