import XCTest

/// Persistent, command-driven XCUITest remote controller.
///
/// Compile once with `build-for-testing`, launch `testInteractive`, and push
/// plain-text command batches into the runner's `Documents/<DRIVER_CMD_FILE>`
/// using `act.sh` (`xcrun devicectl device copy to`).
///
/// Deliberately avoids `app.snapshot()` and `app.descendants(...)` so complex
/// WKWebView screens never stall or trigger CoreDevice timeouts.
final class InteractiveDeviceDriverTests: XCTestCase {
    func testInteractive() throws {
        continueAfterFailure = true

        let env = ProcessInfo.processInfo.environment
        let cmdFileName = env["DRIVER_CMD_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFileName = (cmdFileName?.isEmpty == false) ? cmdFileName! : "device_qa_cmd"
        let timeoutSec = Double(env["DRIVER_TIMEOUT_SEC"] ?? "") ?? 1200.0
        let pollSec = max(0.05, Double(env["DRIVER_POLL_SEC"] ?? "") ?? 0.18)
        let refWidth = max(1.0, Double(env["DRIVER_REF_WIDTH"] ?? "") ?? 390.0)
        let refHeight = max(1.0, Double(env["DRIVER_REF_HEIGHT"] ?? "") ?? 844.0)

        var activeBundleId = env["TARGET_BUNDLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var app: XCUIApplication? = activeBundleId.isEmpty ? nil : XCUIApplication(bundleIdentifier: activeBundleId)
        app?.activate()

        let fm = FileManager.default
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let cmdURL = docsDir.appendingPathComponent(resolvedFileName)
        let deadline = Date().addingTimeInterval(timeoutSec)
        var lastPayload = (try? String(contentsOf: cmdURL, encoding: .utf8)) ?? ""

        func requireApp() -> XCUIApplication? {
            if let current = app { return current }
            print("DEVICE_QA_ERROR NO_BUNDLE_SET")
            return nil
        }

        func pointCoord(_ target: XCUIApplication, _ x: Double, _ y: Double) -> XCUICoordinate {
            return target.coordinate(withNormalizedOffset: CGVector(dx: x / refWidth, dy: y / refHeight))
        }

        func normCoord(_ target: XCUIApplication, _ nx: Double, _ ny: Double) -> XCUICoordinate {
            return target.coordinate(withNormalizedOffset: CGVector(dx: nx, dy: ny))
        }

        print("DEVICE_QA_DRIVER_READY file=\(resolvedFileName) bundle=\(activeBundleId) ref=\(Int(refWidth))x\(Int(refHeight))")
        fflush(stdout)

        while Date() < deadline {
            Thread.sleep(forTimeInterval: pollSec)
            guard let msg = try? String(contentsOf: cmdURL, encoding: .utf8),
                  msg != lastPayload,
                  msg.hasSuffix("\n") else {
                continue
            }
            lastPayload = msg

            let lines = msg.split(separator: "\n", omittingEmptySubsequences: true)
            guard let nonce = lines.first else { continue }

            for rawLine in lines.dropFirst() {
                let parts = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard let cmd = parts.first else { continue }
                let nums = parts.dropFirst().compactMap(Double.init)

                switch cmd {
                case "stop":
                    print("DEVICE_QA_STOP \(nonce)")
                    fflush(stdout)
                    return

                case "bundle":
                    if parts.count >= 2 {
                        activeBundleId = parts[1]
                        app = XCUIApplication(bundleIdentifier: activeBundleId)
                    }

                case "activate":
                    requireApp()?.activate()

                case "terminate":
                    requireApp()?.terminate()

                case "wait":
                    if let sec = nums.first {
                        Thread.sleep(forTimeInterval: min(max(sec, 0.0), 120.0))
                    }

                case "tap":
                    if nums.count == 2, let target = requireApp(), target.state == .runningForeground {
                        pointCoord(target, nums[0], nums[1]).tap()
                    } else if app?.state != .runningForeground {
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "tapn":
                    if nums.count == 2, let target = requireApp(), target.state == .runningForeground {
                        normCoord(target, nums[0], nums[1]).tap()
                    } else if app?.state != .runningForeground {
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "press":
                    if nums.count == 3, let target = requireApp(), target.state == .runningForeground {
                        pointCoord(target, nums[0], nums[1]).press(forDuration: max(0.05, nums[2]))
                    } else if app?.state != .runningForeground {
                        print("DEVICE_QA_NOT_FOREGROUND")
                    }

                case "pressn":
                    if nums.count == 3, let target = requireApp(), target.state == .runningForeground {
                        normCoord(target, nums[0], nums[1]).press(forDuration: max(0.05, nums[2]))
                    } else if app?.state != .runningForeground {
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
                    } else if app?.state != .runningForeground {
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
                    } else if app?.state != .runningForeground {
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
                    print("DEVICE_QA_UNKNOWN_CMD \(cmd)")
                }
            }

            print("DEVICE_QA_DONE \(nonce)")
            fflush(stdout)
        }
    }
}
