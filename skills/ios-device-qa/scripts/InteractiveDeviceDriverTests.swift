import Foundation
import XCTest

/// Persistent, command-driven XCUITest remote controller with JSON ack receipts.
///
/// Compile once with `build-for-testing`, launch `testInteractive`, and push
/// plain-text command batches into `Documents/<DRIVER_CMD_FILE>` using `act.sh`.
/// Each batch writes a JSON receipt to `Documents/<DRIVER_ACK_FILE>` so callers
/// never need blind `sleep` loops and can record exact click timestamps.
///
/// Deliberately avoids `app.snapshot()` and `app.descendants(...)` so complex
/// WKWebView screens never stall or trigger CoreDevice timeouts.
final class InteractiveDeviceDriverTests: XCTestCase {
    func testInteractive() throws {
        continueAfterFailure = true

        let env = ProcessInfo.processInfo.environment
        let cmdFileRaw = env["DRIVER_CMD_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cmdFileName = cmdFileRaw.isEmpty ? "device_qa_cmd" : cmdFileRaw
        let ackFileRaw = env["DRIVER_ACK_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ackFileName = ackFileRaw.isEmpty ? "device_qa_ack" : ackFileRaw
        let timeoutSec = Double(env["DRIVER_TIMEOUT_SEC"] ?? "") ?? 1200.0
        let pollSec = max(0.05, Double(env["DRIVER_POLL_SEC"] ?? "") ?? 0.18)
        let refWidth = max(1.0, Double(env["DRIVER_REF_WIDTH"] ?? "") ?? 390.0)
        let refHeight = max(1.0, Double(env["DRIVER_REF_HEIGHT"] ?? "") ?? 844.0)

        var activeBundleId = env["TARGET_BUNDLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var app: XCUIApplication? = activeBundleId.isEmpty ? nil : XCUIApplication(bundleIdentifier: activeBundleId)
        app?.activate()

        let fm = FileManager.default
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let cmdURL = docsDir.appendingPathComponent(cmdFileName)
        let ackURL = docsDir.appendingPathComponent(ackFileName)
        let deadline = Date().addingTimeInterval(timeoutSec)
        var lastPayload = (try? String(contentsOf: cmdURL, encoding: .utf8)) ?? ""

        func nowEpochMs() -> Int64 {
            return Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        }

        func requireApp() -> XCUIApplication? {
            if let current = app { return current }
            print("DEVICE_QA_ERROR NO_BUNDLE_SET")
            return nil
        }

        func currentScreenSize(_ target: XCUIApplication?) -> [Int] {
            guard let target = target, target.state == .runningForeground else { return [0, 0] }
            let frame = target.windows.firstMatch.frame
            if frame.width > 1 && frame.height > 1 {
                return [Int(frame.width.rounded()), Int(frame.height.rounded())]
            }
            return [0, 0]
        }

        func writeAck(nonce: String, status: String, startedMs: Int64, commands: [String]) {
            let finishedMs = nowEpochMs()
            let payload: [String: Any] = [
                "nonce": nonce,
                "status": status,
                "started_ms": startedMs,
                "finished_ms": finishedMs,
                "duration_ms": max(0, finishedMs - startedMs),
                "bundle": activeBundleId,
                "foreground": (app?.state == .runningForeground),
                "screen": currentScreenSize(app),
                "commands": commands,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                try? data.write(to: ackURL, options: .atomic)
            }
        }

        func pointCoord(_ target: XCUIApplication, _ x: Double, _ y: Double) -> XCUICoordinate {
            return target.coordinate(withNormalizedOffset: CGVector(dx: x / refWidth, dy: y / refHeight))
        }

        func normCoord(_ target: XCUIApplication, _ nx: Double, _ ny: Double) -> XCUICoordinate {
            return target.coordinate(withNormalizedOffset: CGVector(dx: nx, dy: ny))
        }

        print("DEVICE_QA_DRIVER_READY file=\(cmdFileName) ack=\(ackFileName) bundle=\(activeBundleId) ref=\(Int(refWidth))x\(Int(refHeight))")
        fflush(stdout)

        while Date() < deadline {
            Thread.sleep(forTimeInterval: pollSec)
            guard let msg = try? String(contentsOf: cmdURL, encoding: .utf8),
                  msg != lastPayload,
                  msg.hasSuffix("\n") else {
                continue
            }
            lastPayload = msg

            let lines = msg.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let nonce = lines.first else { continue }
            let rawCommands = Array(lines.dropFirst())
            let startedMs = nowEpochMs()
            var status = "ok"

            for rawLine in rawCommands {
                let parts = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard let cmd = parts.first else { continue }
                let nums = parts.dropFirst().compactMap(Double.init)

                switch cmd {
                case "stop":
                    writeAck(nonce: nonce, status: "stopped", startedMs: startedMs, commands: rawCommands)
                    print("DEVICE_QA_STOP \(nonce)")
                    fflush(stdout)
                    return

                case "bundle":
                    if parts.count >= 2 {
                        activeBundleId = parts[1]
                        app = XCUIApplication(bundleIdentifier: activeBundleId)
                    } else {
                        status = "bad_args"
                    }

                case "activate":
                    requireApp()?.activate()

                case "terminate":
                    requireApp()?.terminate()

                case "home":
                    XCUIDevice.shared.press(.home)

                case "openurl":
                    if parts.count >= 2, let url = URL(string: parts[1]), let target = requireApp() {
                        if #available(iOS 16.4, *) {
                            target.open(url)
                        } else {
                            status = "unsupported_ios_version"
                        }
                    } else {
                        status = "bad_args"
                    }

                case "info":
                    let size = currentScreenSize(app)
                    print("DEVICE_QA_INFO bundle=\(activeBundleId) fg=\(app?.state == .runningForeground) screen=\(size[0])x\(size[1])")

                case "type":
                    let text = rawLine.dropFirst(4).trimmingCharacters(in: .whitespaces)
                    if !text.isEmpty, let target = requireApp(), target.state == .runningForeground {
                        target.typeText(text)
                    } else {
                        status = "not_foreground_or_empty"
                    }

                case "wait":
                    if let sec = nums.first {
                        Thread.sleep(forTimeInterval: min(max(sec, 0.0), 120.0))
                    }

                case "tap":
                    if nums.count == 2, let target = requireApp(), target.state == .runningForeground {
                        pointCoord(target, nums[0], nums[1]).tap()
                    } else {
                        status = "not_foreground"
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "tapn":
                    if nums.count == 2, let target = requireApp(), target.state == .runningForeground {
                        normCoord(target, nums[0], nums[1]).tap()
                    } else {
                        status = "not_foreground"
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "press":
                    if nums.count == 3, let target = requireApp(), target.state == .runningForeground {
                        pointCoord(target, nums[0], nums[1]).press(forDuration: max(0.05, nums[2]))
                    } else {
                        status = "not_foreground"
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "pressn":
                    if nums.count == 3, let target = requireApp(), target.state == .runningForeground {
                        normCoord(target, nums[0], nums[1]).press(forDuration: max(0.05, nums[2]))
                    } else {
                        status = "not_foreground"
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "drag":
                    if nums.count == 5, let target = requireApp(), target.state == .runningForeground {
                        let start = pointCoord(target, nums[0], nums[1])
                        let end = pointCoord(target, nums[2], nums[3])
                        start.press(
                            forDuration: 0.06,
                            thenDragTo: end,
                            withVelocity: XCUIGestureVelocity(rawValue: max(50.0, nums[4])),
                            thenHoldForDuration: 0.04
                        )
                    } else {
                        status = "not_foreground"
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "dragn":
                    if nums.count == 5, let target = requireApp(), target.state == .runningForeground {
                        let start = normCoord(target, nums[0], nums[1])
                        let end = normCoord(target, nums[2], nums[3])
                        start.press(
                            forDuration: 0.06,
                            thenDragTo: end,
                            withVelocity: XCUIGestureVelocity(rawValue: max(50.0, nums[4])),
                            thenHoldForDuration: 0.04
                        )
                    } else {
                        status = "not_foreground"
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "shot":
                    if parts.count >= 2 {
                        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                        attachment.name = parts[1]
                        attachment.lifetime = .keepAlways
                        add(attachment)
                    }

                default:
                    status = "unknown_cmd"
                    print("DEVICE_QA_UNKNOWN_CMD \(cmd)")
                }
            }

            writeAck(nonce: nonce, status: status, startedMs: startedMs, commands: rawCommands)
            print("DEVICE_QA_DONE \(nonce) status=\(status)")
            fflush(stdout)
        }
    }
}
