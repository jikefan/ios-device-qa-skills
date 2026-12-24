import Darwin
import Foundation
import XCTest

/// Persistent, tri-transport XCUITest remote controller with JSON ack receipts.
///
/// Transport modes (all feed MainThread consumer so XCUI* APIs stay strictly thread-safe):
/// 1. Direct USB loopback HTTP server (`127.0.0.1:<DRIVER_USB_PORT>`, default `18766`; set `0` to disable),
///    reached directly from macOS over `/var/run/usbmuxd` (zero Wi-Fi dependency).
/// 2. Low-latency Wi-Fi HTTP long-poll fallback (`DRIVER_BRIDGE_URL` + `DRIVER_BRIDGE_TOKEN`).
/// 3. Sandbox file polling fallback (`Documents/<DRIVER_CMD_FILE>`).
///
/// Deliberately avoids `app.snapshot()` and `app.descendants(...)` so complex
/// WKWebView screens never stall or trigger CoreDevice timeouts.
final class InteractiveDeviceDriverTests: XCTestCase {
    private final class PendingBatch {
        let nonce: String
        let commands: [String]
        let completion: ((Data) -> Void)?

        init(nonce: String, commands: [String], completion: ((Data) -> Void)?) {
            self.nonce = nonce
            self.commands = commands
            self.completion = completion
        }
    }

    func testInteractive() throws {
        continueAfterFailure = true
        signal(SIGPIPE, SIG_IGN)

        let env = ProcessInfo.processInfo.environment
        let cmdFileRaw = env["DRIVER_CMD_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cmdFileName = cmdFileRaw.isEmpty ? "device_qa_cmd" : cmdFileRaw
        let ackFileRaw = env["DRIVER_ACK_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ackFileName = ackFileRaw.isEmpty ? "device_qa_ack" : ackFileRaw
        let bridgeURLRaw = env["DRIVER_BRIDGE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bridgeToken = env["DRIVER_BRIDGE_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usbPortVal: Int = {
            if let raw = env["DRIVER_USB_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int(raw), parsed >= 0 && parsed <= 65535 {
                return parsed
            }
            return 18766
        }()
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
        let useBridge = !bridgeURLRaw.isEmpty
        let trimmedBridge = bridgeURLRaw.hasSuffix("/") ? String(bridgeURLRaw.dropLast()) : bridgeURLRaw

        // Thread-safe queue + stop flag + idempotent ack cache
        let cond = NSCondition()
        var pendingQueue: [PendingBatch] = []
        var stopRequested = false
        var ackOrder: [String] = []
        var ackCache: [String: Data] = [:]
        var lastBridgeNonce = ""
        var usbListenFd: Int32 = -1
        var currentBundleSnapshot = activeBundleId

        func enqueueBatch(_ batch: PendingBatch) {
            cond.lock()
            pendingQueue.append(batch)
            cond.signal()
            cond.unlock()
        }

        func requestStop() {
            cond.lock()
            stopRequested = true
            let fd = usbListenFd
            usbListenFd = -1
            cond.broadcast()
            cond.unlock()
            if fd >= 0 {
                close(fd)
            }
        }

        func isStopped() -> Bool {
            cond.lock()
            defer { cond.unlock() }
            return stopRequested
        }

        func cachedAck(for nonce: String) -> Data? {
            cond.lock()
            defer { cond.unlock() }
            return ackCache[nonce]
        }

        func storeAck(_ data: Data, for nonce: String) {
            cond.lock()
            if ackCache[nonce] == nil {
                ackOrder.append(nonce)
                if ackOrder.count > 64 {
                    let dropped = ackOrder.removeFirst()
                    ackCache.removeValue(forKey: dropped)
                }
            }
            ackCache[nonce] = data
            cond.unlock()
        }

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

        func postBridgeAck(_ data: Data) {
            guard useBridge,
                  var comps = URLComponents(string: "\(trimmedBridge)/ack") else { return }
            comps.queryItems = [URLQueryItem(name: "token", value: bridgeToken)]
            guard let url = comps.url else { return }
            var req = URLRequest(url: url, timeoutInterval: 5.0)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 5.0)
        }

        func writeHttpResponse(fd: Int32, status: Int, reason: String, body: Data) {
            let hdr = "HTTP/1.1 \(status) \(reason)\r\n" +
                "Content-Type: application/json; charset=utf-8\r\n" +
                "Content-Length: \(body.count)\r\n" +
                "Connection: close\r\n\r\n"
            let full = Data(hdr.utf8) + body
            full.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var sent = 0
                while sent < rawBuf.count {
                    let n = send(fd, base.advanced(by: sent), rawBuf.count - sent, 0)
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        func readHttpRequest(fd: Int32) -> (method: String, target: String, headers: [String: String], body: Data)? {
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            let sep = Data("\r\n\r\n".utf8)
            var headerRange: Range<Data.Index>? = nil

            while headerRange == nil && buf.count < 65536 {
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { break }
                buf.append(chunk, count: n)
                headerRange = buf.range(of: sep)
            }
            guard let range = headerRange,
                  let headerStr = String(data: buf.subdata(in: 0..<range.lowerBound), encoding: .utf8) else {
                return nil
            }
            let lines = headerStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { return nil }
            let method = String(parts[0]).uppercased()
            let target = String(parts[1])

            var headers: [String: String] = [:]
            var contentLength = 0
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                    if key == "content-length" {
                        contentLength = max(0, Int(val) ?? 0)
                    }
                }
            }
            let start = range.upperBound
            var body = start < buf.count ? buf.subdata(in: start..<buf.count) : Data()
            while body.count < contentLength && body.count < 1_048_576 {
                let n = recv(fd, &chunk, min(chunk.count, contentLength - body.count), 0)
                if n <= 0 { break }
                body.append(chunk, count: n)
            }
            if body.count > contentLength {
                body = body.subdata(in: 0..<contentLength)
            }
            return (method, target, headers, body)
        }

        // Producer 1: Direct USB Loopback HTTP Server (127.0.0.1:<usbPort>)
        if usbPortVal > 0 {
            let usbPort = UInt16(usbPortVal)
            let serverQueue = DispatchQueue(label: "dev.iosqa.usb.server")
            let clientQueue = DispatchQueue(label: "dev.iosqa.usb.client", attributes: .concurrent)
            serverQueue.async {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else {
                    print("DEVICE_QA_USB_ERROR socket errno=\(errno)")
                    fflush(stdout)
                    return
                }
                var reuse: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = usbPort.bigEndian
                addr.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)

                let bindRc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindRc == 0, listen(fd, 16) == 0 else {
                    print("DEVICE_QA_USB_ERROR bind_or_listen port=\(usbPort) errno=\(errno)")
                    fflush(stdout)
                    close(fd)
                    return
                }

                cond.lock()
                if stopRequested {
                    cond.unlock()
                    close(fd)
                    return
                }
                usbListenFd = fd
                cond.unlock()

                while !isStopped() {
                    var clientAddr = sockaddr_in()
                    var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            accept(fd, $0, &clientLen)
                        }
                    }
                    if cfd < 0 {
                        if isStopped() { break }
                        Thread.sleep(forTimeInterval: 0.02)
                        continue
                    }
                    var noSigPipe: Int32 = 1
                    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                    clientQueue.async {
                        defer { close(cfd) }
                        guard let req = readHttpRequest(fd: cfd) else { return }
                        let comps = URLComponents(string: "http://127.0.0.1\(req.target)")
                        let pathname = comps?.path ?? req.target
                        var tokenParam = ""
                        for item in comps?.queryItems ?? [] where item.name == "token" {
                            tokenParam = item.value ?? ""
                        }
                        if !bridgeToken.isEmpty {
                            let provided = req.headers["x-bridge-token"] ?? tokenParam
                            if provided != bridgeToken {
                                writeHttpResponse(fd: cfd, status: 401, reason: "Unauthorized", body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8))
                                return
                            }
                        }

                        if pathname == "/health" && req.method == "GET" {
                            cond.lock()
                            let bundleNow = currentBundleSnapshot
                            cond.unlock()
                            let payload: [String: Any] = [
                                "ok": true,
                                "transport": "usb",
                                "port": Int(usbPort),
                                "bundle": bundleNow,
                            ]
                            let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
                            writeHttpResponse(fd: cfd, status: 200, reason: "OK", body: body)
                            return
                        }

                        if pathname == "/cmd" && req.method == "POST" {
                            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                                  let nonce = obj["nonce"] as? String,
                                  let cmds = obj["commands"] as? [String],
                                  !cmds.isEmpty else {
                                writeHttpResponse(fd: cfd, status: 400, reason: "Bad Request", body: Data("{\"ok\":false,\"error\":\"bad_payload\"}".utf8))
                                return
                            }
                            if let cached = cachedAck(for: nonce) {
                                writeHttpResponse(fd: cfd, status: 200, reason: "OK", body: cached)
                                return
                            }
                            let sem = DispatchSemaphore(value: 0)
                            var replyData: Data?
                            enqueueBatch(PendingBatch(nonce: nonce, commands: cmds) { ackData in
                                replyData = ackData
                                sem.signal()
                            })
                            let waited = sem.wait(timeout: .now() + 60.0)
                            if waited == .success, let data = replyData {
                                writeHttpResponse(fd: cfd, status: 200, reason: "OK", body: data)
                            } else {
                                writeHttpResponse(fd: cfd, status: 504, reason: "Gateway Timeout", body: Data("{\"ok\":false,\"error\":\"ack_timeout\"}".utf8))
                            }
                            return
                        }

                        writeHttpResponse(fd: cfd, status: 404, reason: "Not Found", body: Data("{\"ok\":false,\"error\":\"not_found\"}".utf8))
                    }
                }
            }
        }

        // Producer 2: Wi-Fi HTTP Long-Poll Fallback Worker
        if useBridge {
            let pollQueue = DispatchQueue(label: "dev.iosqa.wifi.poll")
            pollQueue.async {
                var backoffSec = 0.5
                while Date() < deadline && !isStopped() {
                    guard var comps = URLComponents(string: "\(trimmedBridge)/poll") else {
                        Thread.sleep(forTimeInterval: 1.0)
                        continue
                    }
                    cond.lock()
                    let afterNonce = lastBridgeNonce
                    cond.unlock()
                    comps.queryItems = [
                        URLQueryItem(name: "token", value: bridgeToken),
                        URLQueryItem(name: "after", value: afterNonce),
                        URLQueryItem(name: "timeoutMs", value: "3500"),
                    ]
                    guard let url = comps.url else {
                        Thread.sleep(forTimeInterval: 1.0)
                        continue
                    }
                    var req = URLRequest(url: url, timeoutInterval: 6.0)
                    req.httpMethod = "GET"
                    let sem = DispatchSemaphore(value: 0)
                    var resultData: Data?
                    var statusCode = 0
                    var netErr: Error?
                    URLSession.shared.dataTask(with: req) { data, resp, err in
                        statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        resultData = data
                        netErr = err
                        sem.signal()
                    }.resume()
                    _ = sem.wait(timeout: .now() + 6.5)

                    if netErr != nil || statusCode == 0 {
                        Thread.sleep(forTimeInterval: backoffSec)
                        backoffSec = min(2.0, backoffSec * 1.5)
                        continue
                    }
                    backoffSec = 0.5

                    guard statusCode == 200,
                          let data = resultData,
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let nonce = obj["nonce"] as? String,
                          let cmds = obj["commands"] as? [String] else {
                        continue
                    }

                    cond.lock()
                    lastBridgeNonce = nonce
                    cond.unlock()

                    let ackSem = DispatchSemaphore(value: 0)
                    enqueueBatch(PendingBatch(nonce: nonce, commands: cmds) { ackData in
                        postBridgeAck(ackData)
                        ackSem.signal()
                    })
                    _ = ackSem.wait(timeout: .now() + 65.0)
                }
            }
        }

        func makeAckData(nonce: String, status: String, startedMs: Int64, commands: [String]) -> Data {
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
            return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        }

        func pointCoord(_ target: XCUIApplication, _ x: Double, _ y: Double) -> XCUICoordinate {
            return target.coordinate(withNormalizedOffset: CGVector(dx: x / refWidth, dy: y / refHeight))
        }

        func normCoord(_ target: XCUIApplication, _ nx: Double, _ ny: Double) -> XCUICoordinate {
            return target.coordinate(withNormalizedOffset: CGVector(dx: nx, dy: ny))
        }

        func executeBatch(_ batch: PendingBatch) -> Bool {
            if let cached = cachedAck(for: batch.nonce) {
                batch.completion?(cached)
                return false
            }

            let startedMs = nowEpochMs()
            var status = "ok"
            let rawCommands = batch.commands

            for rawLine in rawCommands {
                let parts = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard let cmd = parts.first else { continue }
                let nums = parts.dropFirst().compactMap(Double.init)

                switch cmd {
                case "stop":
                    let data = makeAckData(nonce: batch.nonce, status: "stopped", startedMs: startedMs, commands: rawCommands)
                    storeAck(data, for: batch.nonce)
                    try? data.write(to: ackURL, options: .atomic)
                    batch.completion?(data)
                    requestStop()
                    print("DEVICE_QA_STOP \(batch.nonce)")
                    fflush(stdout)
                    return true

                case "bundle":
                    if parts.count >= 2 {
                        activeBundleId = parts[1]
                        app = XCUIApplication(bundleIdentifier: activeBundleId)
                        cond.lock()
                        currentBundleSnapshot = activeBundleId
                        cond.unlock()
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

            let data = makeAckData(nonce: batch.nonce, status: status, startedMs: startedMs, commands: rawCommands)
            storeAck(data, for: batch.nonce)
            try? data.write(to: ackURL, options: .atomic)
            batch.completion?(data)
            print("DEVICE_QA_DONE \(batch.nonce) status=\(status)")
            fflush(stdout)
            return false
        }

        let modeLabel: String
        if usbPortVal > 0 && useBridge {
            modeLabel = "usb+http_bridge"
        } else if usbPortVal > 0 {
            modeLabel = "usb+file_poll"
        } else if useBridge {
            modeLabel = "http_bridge"
        } else {
            modeLabel = "file_poll"
        }
        print("DEVICE_QA_DRIVER_READY mode=\(modeLabel) usb_port=\(usbPortVal) file=\(cmdFileName) ack=\(ackFileName) bundle=\(activeBundleId) ref=\(Int(refWidth))x\(Int(refHeight))")
        fflush(stdout)

        // MainThread Consumer Loop
        while Date() < deadline {
            var nextBatch: PendingBatch? = nil
            cond.lock()
            if pendingQueue.isEmpty && !stopRequested {
                _ = cond.wait(until: Date().addingTimeInterval(pollSec))
            }
            if !pendingQueue.isEmpty {
                nextBatch = pendingQueue.removeFirst()
            }
            let stopped = stopRequested
            cond.unlock()

            if stopped { return }
            if let batch = nextBatch {
                if executeBatch(batch) { return }
                continue
            }

            // File-poll fallback when idle
            guard let msg = try? String(contentsOf: cmdURL, encoding: .utf8),
                  msg != lastPayload,
                  msg.hasSuffix("\n") else {
                continue
            }
            lastPayload = msg
            let lines = msg.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let nonce = lines.first else { continue }
            if executeBatch(PendingBatch(nonce: nonce, commands: Array(lines.dropFirst()), completion: nil)) {
                return
            }
        }
        requestStop()
    }
}
