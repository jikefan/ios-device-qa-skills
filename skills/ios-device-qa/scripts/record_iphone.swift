import AVFoundation
import CoreImage
import CoreMedia
import CoreMediaIO
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Compile on macOS:
//   swiftc -O record_iphone.swift -o record_iphone
//
// List connected CoreMediaIO iOS capture devices:
//   ./record_iphone --list
//
// Capture an instant single frame (~0.8s, zero Python/pymobiledevice3 deps):
//   ./record_iphone --snapshot frame.jpg [--name MyPhone | --device-id <uniqueID>]
//
// Record 60fps H.264 MP4 from a USB-connected iPhone (timer starts on first frame):
//   ./record_iphone --output demo.mp4 --seconds 45 [--name MyPhone | --device-id <uniqueID>]
//
// Persistent hot-stream daemon (loopback HTTP on 127.0.0.1:<port>, <80ms /snapshot, 0ms cold-start /record/start):
//   ./record_iphone --daemon [--port 4191] [--idle-timeout 1800] [--state-file path] [--name MyPhone | --device-id <uniqueID>]

var outputPath = ""
var snapshotPath = ""
var durationSec: Double = 60
var firstFrameTimeoutSec: Double = 8.0
var matchName = ""
var deviceID = ""
var bitrate = 1_500_000
var bitrateExplicit = false
var maxHeight = 1280
var hdMode = false
var listOnly = false
var daemonMode = false
var daemonPort: UInt16 = 4191
var idleTimeoutSec: Double = 1800.0
var stateFilePath = ""

func computeEncodedSize(srcWidth: Int, srcHeight: Int, maxHeight: Int) -> (Int, Int) {
    let even: (Int) -> Int = { max(2, ($0 / 2) * 2) }
    guard maxHeight > 0, srcHeight > maxHeight, srcWidth > 0, srcHeight > 0 else {
        return (even(srcWidth), even(srcHeight))
    }
    let scale = Double(maxHeight) / Double(srcHeight)
    let scaledW = Int((Double(srcWidth) * scale).rounded())
    return (even(scaledW), even(maxHeight))
}

let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--list":
        listOnly = true
    case "--daemon":
        daemonMode = true
    case "--port":
        if i + 1 < args.count, let v = Int(args[i + 1]), v >= 0 && v <= 65535 { daemonPort = UInt16(v); i += 1 }
    case "--idle-timeout":
        if i + 1 < args.count, let v = Double(args[i + 1]) { idleTimeoutSec = max(0.0, v); i += 1 }
    case "--state-file":
        if i + 1 < args.count { stateFilePath = args[i + 1]; i += 1 }
    case "--output", "-o":
        if i + 1 < args.count { outputPath = args[i + 1]; i += 1 }
    case "--snapshot":
        if i + 1 < args.count { snapshotPath = args[i + 1]; i += 1 }
    case "--seconds", "-s":
        if i + 1 < args.count, let v = Double(args[i + 1]) { durationSec = max(0.5, v); i += 1 }
    case "--first-frame-timeout":
        if i + 1 < args.count, let v = Double(args[i + 1]) { firstFrameTimeoutSec = max(1.0, v); i += 1 }
    case "--name", "-n":
        if i + 1 < args.count { matchName = args[i + 1]; i += 1 }
    case "--device-id", "-d":
        if i + 1 < args.count { deviceID = args[i + 1]; i += 1 }
    case "--bitrate", "-b":
        if i + 1 < args.count, let v = Int(args[i + 1]) { bitrate = max(500_000, v); bitrateExplicit = true; i += 1 }
    case "--max-height":
        if i + 1 < args.count, let v = Int(args[i + 1]) { maxHeight = max(0, v); i += 1 }
    case "--hd":
        hdMode = true
    case "--help", "-h":
        fputs("Usage: record_iphone [--list] [--snapshot <out.png|jpg>] [--output <file.mp4>] [--seconds N] [--first-frame-timeout N] [--name substr] [--device-id id] [--bitrate bps] [--max-height N] [--hd] [--daemon] [--port N] [--idle-timeout N] [--state-file path]\n", stderr)
        exit(0)
    default:
        break
    }
    i += 1
}

if hdMode {
    maxHeight = 0
    if !bitrateExplicit {
        bitrate = 3_500_000
    }
}

signal(SIGPIPE, SIG_IGN)

// Enable CoreMediaIO screen capture devices (USB iOS devices appear here).
var prop = CMIOObjectPropertyAddress(
    mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
    mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
    mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
)
var allow: UInt32 = 1
CMIOObjectSetPropertyData(
    CMIOObjectID(kCMIOObjectSystemObject),
    &prop,
    0,
    nil,
    UInt32(MemoryLayout<UInt32>.size),
    &allow
)

func discoverExternalDevices() -> [AVCaptureDevice] {
    return AVCaptureDevice.DiscoverySession(
        deviceTypes: [.external],
        mediaType: nil,
        position: .unspecified
    ).devices
}

if listOnly {
    RunLoop.current.run(until: Date().addingTimeInterval(1.0))
    let devices = discoverExternalDevices()
    if devices.isEmpty {
        print("No external CoreMediaIO capture devices found.")
    } else {
        for d in devices {
            print("\(d.localizedName)\t\(d.uniqueID)\tmodel=\(d.modelID)")
        }
    }
    exit(0)
}

guard daemonMode || !outputPath.isEmpty || !snapshotPath.isEmpty else {
    fputs("Error: provide --daemon, --output <file.mp4>, or --snapshot <out.png|jpg>.\n", stderr)
    exit(2)
}

var foundDevice: AVCaptureDevice?
let discoveryDeadline = Date().addingTimeInterval(6.0)
while Date() < discoveryDeadline && foundDevice == nil {
    let devices = discoverExternalDevices()
    if !deviceID.isEmpty, let exact = devices.first(where: { $0.uniqueID == deviceID }) {
        foundDevice = exact
    } else if !matchName.isEmpty, let byName = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains(matchName) }) {
        foundDevice = byName
    } else if deviceID.isEmpty && matchName.isEmpty, let iosDev = devices.first(where: { $0.modelID == "iOS Device" && $0.hasMediaType(.muxed) }) {
        foundDevice = iosDev
    } else {
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }
}

guard let device = foundDevice else {
    fputs("Error: iOS screen capture device not found. Run `record_iphone --list` to inspect available devices.\n", stderr)
    exit(1)
}
print("Using capture device: \(device.localizedName) (\(device.uniqueID))")
fflush(stdout)

// MARK: - Persistent Hot-Stream Daemon

final class DaemonCapturer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let deviceName: String
    let deviceUniqueID: String
    let startMonotonic = ProcessInfo.processInfo.systemUptime
    let defaultBitrate: Int
    let ciContext = CIContext(options: nil)
    let lock = NSLock()

    private var latestPixelBuffer: CVPixelBuffer?
    private var frameWidth = 0
    private var frameHeight = 0
    private var totalFrames = 0

    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var recording = false
    private var currentOutputPath = ""
    private var recordStartMonotonic: Double = 0
    private var recordStartEpochMs: Int64 = 0
    private var recordMaxSeconds: Double = 0
    private var recordWidth = 0
    private var recordHeight = 0
    private var recordedFrames = 0
    private var lastPtsSec: Double = -1.0

    var onMaxDurationReached: (() -> Void)?

    init(deviceName: String, deviceUniqueID: String, defaultBitrate: Int) {
        self.deviceName = deviceName
        self.deviceUniqueID = deviceUniqueID
        self.defaultBitrate = defaultBitrate
    }

    private func makeCopy(of src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        var dst: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, attrs as CFDictionary, &dst) == kCVReturnSuccess,
              let outBuf = dst else {
            return nil
        }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(outBuf, [])
        defer {
            CVPixelBufferUnlockBaseAddress(outBuf, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        let planeCount = CVPixelBufferGetPlaneCount(src)
        if planeCount == 0 {
            guard let srcBase = CVPixelBufferGetBaseAddress(src),
                  let dstBase = CVPixelBufferGetBaseAddress(outBuf) else { return nil }
            let srcBpr = CVPixelBufferGetBytesPerRow(src)
            let dstBpr = CVPixelBufferGetBytesPerRow(outBuf)
            let copyBytes = min(srcBpr, dstBpr)
            for row in 0..<h {
                memcpy(dstBase.advanced(by: row * dstBpr), srcBase.advanced(by: row * srcBpr), copyBytes)
            }
        } else {
            for plane in 0..<planeCount {
                guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                      let dstBase = CVPixelBufferGetBaseAddressOfPlane(outBuf, plane) else { return nil }
                let srcBpr = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
                let dstBpr = CVPixelBufferGetBytesPerRowOfPlane(outBuf, plane)
                let planeH = CVPixelBufferGetHeightOfPlane(src, plane)
                let copyBytes = min(srcBpr, dstBpr)
                for row in 0..<planeH {
                    memcpy(dstBase.advanced(by: row * dstBpr), srcBase.advanced(by: row * srcBpr), copyBytes)
                }
            }
        }
        return outBuf
    }

    private func appendSampleBufferLocked(_ sb: CMSampleBuffer, ptsSec: Double) -> Bool {
        guard let input = writerInput,
              let aw = writer, aw.status == .writing,
              input.isReadyForMoreMediaData else {
            return false
        }
        let safePts = lastPtsSec < 0 ? max(0.0, ptsSec) : max(lastPtsSec + 0.001, ptsSec)
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: safePts, preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var retimed: CMSampleBuffer?
        let rc = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sb,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &retimed
        )
        guard rc == noErr, let outSb = retimed else { return false }
        if input.append(outSb) {
            lastPtsSec = safePts
            recordedFrames += 1
            return true
        }
        return false
    }

    private func appendPixelBufferLocked(_ pb: CVPixelBuffer, ptsSec: Double) -> Bool {
        var fmtDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &fmtDesc
        ) == noErr, let desc = fmtDesc else {
            return false
        }
        let safePts = lastPtsSec < 0 ? max(0.0, ptsSec) : max(lastPtsSec + 0.001, ptsSec)
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: safePts, preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sb
        ) == noErr, let outSb = sb else {
            return false
        }
        guard let input = writerInput,
              let aw = writer, aw.status == .writing,
              input.isReadyForMoreMediaData else {
            return false
        }
        if input.append(outSb) {
            lastPtsSec = safePts
            recordedFrames += 1
            return true
        }
        return false
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let copied = makeCopy(of: pb)
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        var hitMaxDuration = false

        lock.lock()
        if let copied = copied {
            latestPixelBuffer = copied
        } else {
            latestPixelBuffer = pb
        }
        frameWidth = w
        frameHeight = h
        totalFrames += 1

        if recording {
            let elapsed = ProcessInfo.processInfo.systemUptime - recordStartMonotonic
            _ = appendSampleBufferLocked(sampleBuffer, ptsSec: elapsed)
            if recordMaxSeconds > 0 && elapsed >= recordMaxSeconds {
                hitMaxDuration = true
            }
        }
        lock.unlock()

        if hitMaxDuration {
            onMaxDurationReached?()
        }
    }

    func healthPayload(port: UInt16) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "ok": true,
            "ready": latestPixelBuffer != nil,
            "pid": Int(getpid()),
            "port": Int(port),
            "device_name": deviceName,
            "device_id": deviceUniqueID,
            "width": frameWidth,
            "height": frameHeight,
            "total_frames": totalFrames,
            "recording": recording,
            "current_output": currentOutputPath,
            "recorded_frames": recordedFrames,
            "uptime_s": round((ProcessInfo.processInfo.systemUptime - startMonotonic) * 100.0) / 100.0,
        ]
    }

    func isReady() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return latestPixelBuffer != nil
    }

    func isRecording() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }

    func shouldAutoStopRecording() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard recording, recordMaxSeconds > 0 else { return false }
        return (ProcessInfo.processInfo.systemUptime - recordStartMonotonic) >= recordMaxSeconds
    }

    func encodeSnapshot(format: String, quality: Double, maxHeight: Int = 0) -> (data: Data, width: Int, height: Int, contentType: String)? {
        lock.lock()
        let pb = latestPixelBuffer
        let srcW = frameWidth
        let srcH = frameHeight
        lock.unlock()
        guard let pb = pb else { return nil }

        var ciImage = CIImage(cvPixelBuffer: pb)
        var outW = srcW
        var outH = srcH
        if maxHeight > 0 && srcH > maxHeight && srcW > 0 {
            let scale = Double(maxHeight) / Double(srcH)
            if let filter = CIFilter(name: "CILanczosScaleTransform") {
                filter.setValue(ciImage, forKey: kCIInputImageKey)
                filter.setValue(scale, forKey: kCIInputScaleKey)
                filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
                if let scaled = filter.outputImage {
                    ciImage = scaled
                } else {
                    ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                }
            } else {
                ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            outW = Int(ciImage.extent.width.rounded())
            outH = Int(ciImage.extent.height.rounded())
        }
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        let usePng = format.lowercased() == "png"
        let utType: UTType = usePng ? .png : .jpeg
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType.identifier as CFString, 1, nil) else {
            return nil
        }
        let clampedQ = max(0.4, min(0.95, quality))
        let opts: CFDictionary? = usePng ? nil : ([kCGImageDestinationLossyCompressionQuality: clampedQ] as CFDictionary)
        CGImageDestinationAddImage(dest, cgImage, opts)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (mutableData as Data, outW, outH, usePng ? "image/png" : "image/jpeg")
    }

    func startRecording(outPath: String, maxSeconds: Double, bitrate: Int, maxHeight: Int = 1280) -> (Int, [String: Any]) {
        lock.lock()
        if recording {
            let resp: [String: Any] = ["ok": false, "error": "already_recording", "current_output": currentOutputPath]
            lock.unlock()
            return (409, resp)
        }
        guard let cachedPb = latestPixelBuffer else {
            lock.unlock()
            return (503, ["ok": false, "error": "not_ready"])
        }
        let srcW = frameWidth > 0 ? frameWidth : CVPixelBufferGetWidth(cachedPb)
        let srcH = frameHeight > 0 ? frameHeight : CVPixelBufferGetHeight(cachedPb)
        let (w, h) = computeEncodedSize(srcWidth: srcW, srcHeight: srcH, maxHeight: maxHeight)
        let outURL = URL(fileURLWithPath: outPath)
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outURL)

        let fileType: AVFileType = outURL.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let effBitrate = max(500_000, bitrate)
        do {
            let aw = try AVAssetWriter(outputURL: outURL, fileType: fileType)
            aw.shouldOptimizeForNetworkUse = true
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: w,
                AVVideoHeightKey: h,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: effBitrate,
                    AVVideoMaxKeyFrameIntervalKey: 30,
                ],
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard aw.canAdd(input) else {
                lock.unlock()
                return (500, ["ok": false, "error": "cannot_add_writer_input"])
            }
            aw.add(input)
            guard aw.startWriting() else {
                let errMsg = aw.error?.localizedDescription ?? "start_writing_failed"
                lock.unlock()
                return (500, ["ok": false, "error": errMsg])
            }
            aw.startSession(atSourceTime: .zero)

            writer = aw
            writerInput = input
            recording = true
            currentOutputPath = outPath
            recordStartMonotonic = ProcessInfo.processInfo.systemUptime
            recordStartEpochMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
            recordMaxSeconds = maxSeconds > 0 ? maxSeconds : 0
            recordWidth = w
            recordHeight = h
            recordedFrames = 0
            lastPtsSec = -1.0

            // Immediately append cached frame at t = 0.0 (zero cold-start delay, guarantees >= 1 frame).
            _ = appendPixelBufferLocked(cachedPb, ptsSec: 0.0)
            let startMs = recordStartEpochMs
            lock.unlock()
            return (200, [
                "ok": true,
                "out": outPath,
                "width": w,
                "height": h,
                "start_epoch_ms": startMs,
            ])
        } catch {
            lock.unlock()
            return (500, ["ok": false, "error": "\(error)"])
        }
    }

    func stopRecording() -> (Int, [String: Any]) {
        lock.lock()
        guard recording, let aw = writer, let input = writerInput else {
            lock.unlock()
            return (409, ["ok": false, "error": "not_recording"])
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - recordStartMonotonic
        if let pb = latestPixelBuffer, elapsed - lastPtsSec > 0.05 {
            _ = appendPixelBufferLocked(pb, ptsSec: elapsed)
        }
        let outPath = currentOutputPath
        let frames = recordedFrames
        let w = recordWidth
        let h = recordHeight
        let durS = max(0.0, lastPtsSec)

        recording = false
        writer = nil
        writerInput = nil
        currentOutputPath = ""
        recordMaxSeconds = 0
        lock.unlock()

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        aw.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 15.0)

        let attrs = (try? FileManager.default.attributesOfItem(atPath: outPath)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        var resp: [String: Any] = [
            "ok": size > 0 && frames > 0 && aw.status == .completed,
            "out": outPath,
            "bytes": size,
            "frames": frames,
            "duration_s": round(durS * 1000.0) / 1000.0,
            "width": w,
            "height": h,
            "writer_status": aw.status.rawValue,
        ]
        if let err = aw.error {
            resp["error"] = "\(err)"
        }
        return (200, resp)
    }
}

func jsonBytes(_ obj: [String: Any]) -> Data {
    return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
}

func writeAll(fd: Int32, data: Data) {
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var sent = 0
        while sent < rawBuf.count {
            let n = send(fd, base.advanced(by: sent), rawBuf.count - sent, 0)
            if n <= 0 { break }
            sent += n
        }
    }
}

func statusReason(_ code: Int) -> String {
    switch code {
    case 200: return "OK"
    case 400: return "Bad Request"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 409: return "Conflict"
    case 500: return "Internal Server Error"
    case 503: return "Service Unavailable"
    default: return "OK"
    }
}

func sendHttpResponse(fd: Int32, status: Int, contentType: String, body: Data) {
    let header = "HTTP/1.1 \(status) \(statusReason(status))\r\n" +
        "Content-Type: \(contentType)\r\n" +
        "Content-Length: \(body.count)\r\n" +
        "Connection: close\r\n" +
        "Cache-Control: no-store\r\n\r\n"
    writeAll(fd: fd, data: Data(header.utf8))
    writeAll(fd: fd, data: body)
}

func readHttpRequest(fd: Int32) -> (method: String, target: String, body: Data)? {
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var buf = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    let sep = Data("\r\n\r\n".utf8)
    var headerEndRange: Range<Data.Index>? = nil

    while headerEndRange == nil && buf.count < 65536 {
        let n = recv(fd, &chunk, chunk.count, 0)
        if n <= 0 { break }
        buf.append(chunk, count: n)
        headerEndRange = buf.range(of: sep)
    }
    guard let range = headerEndRange,
          let headerStr = String(data: buf.subdata(in: 0..<range.lowerBound), encoding: .utf8) else {
        return nil
    }
    let lines = headerStr.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else { return nil }
    let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count >= 2 else { return nil }
    let method = String(parts[0]).uppercased()
    let target = String(parts[1])

    var contentLength = 0
    for line in lines.dropFirst() {
        let lower = line.lowercased()
        if lower.hasPrefix("content-length:") {
            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
            contentLength = max(0, Int(val) ?? 0)
        }
    }
    let bodyStart = range.upperBound
    var body = bodyStart < buf.count ? buf.subdata(in: bodyStart..<buf.count) : Data()
    while body.count < contentLength && body.count < 1_048_576 {
        let n = recv(fd, &chunk, min(chunk.count, contentLength - body.count), 0)
        if n <= 0 { break }
        body.append(chunk, count: n)
    }
    if body.count > contentLength {
        body = body.subdata(in: 0..<contentLength)
    }
    return (method, target, body)
}

func runDaemon(device: AVCaptureDevice) -> Never {
    let session = AVCaptureSession()
    session.beginConfiguration()
    do {
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            fputs("Error: cannot add capture device input\n", stderr)
            exit(1)
        }
        session.addInput(input)
    } catch {
        fputs("Error creating device input: \(error)\n", stderr)
        exit(1)
    }

    let videoOutput = AVCaptureVideoDataOutput()
    videoOutput.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
    ]
    videoOutput.alwaysDiscardsLateVideoFrames = true
    let sampleQueue = DispatchQueue(label: "dev.iosqa.iphone.daemon.capture")
    let capturer = DaemonCapturer(
        deviceName: device.localizedName,
        deviceUniqueID: device.uniqueID,
        defaultBitrate: bitrate
    )
    videoOutput.setSampleBufferDelegate(capturer, queue: sampleQueue)
    guard session.canAddOutput(videoOutput) else {
        fputs("Error: cannot add video output\n", stderr)
        exit(1)
    }
    session.addOutput(videoOutput)
    session.commitConfiguration()
    session.startRunning()

    // Bind loopback HTTP socket
    let listenFd = socket(AF_INET, SOCK_STREAM, 0)
    guard listenFd >= 0 else {
        fputs("Error: socket() failed errno=\(errno)\n", stderr)
        exit(1)
    }
    var reuse: Int32 = 1
    setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = daemonPort.bigEndian
    addr.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)

    let bindRc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindRc == 0 else {
        fputs("Error: bind(127.0.0.1:\(daemonPort)) failed errno=\(errno)\n", stderr)
        close(listenFd)
        exit(1)
    }
    guard listen(listenFd, 32) == 0 else {
        fputs("Error: listen() failed errno=\(errno)\n", stderr)
        close(listenFd)
        exit(1)
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &boundAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(listenFd, $0, &boundLen)
        }
    }
    let actualPort = UInt16(bigEndian: boundAddr.sin_port)

    let stateLock = NSLock()
    var shutdownRequested = false
    var lastActivity = Date()

    func touchActivity() {
        stateLock.lock()
        lastActivity = Date()
        stateLock.unlock()
    }

    func requestShutdown() {
        stateLock.lock()
        let already = shutdownRequested
        shutdownRequested = true
        stateLock.unlock()
        if !already {
            close(listenFd)
        }
    }

    func isShutdownRequested() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shutdownRequested
    }

    func idleExceeded() -> Bool {
        guard idleTimeoutSec > 0 else { return false }
        stateLock.lock()
        let elapsed = Date().timeIntervalSince(lastActivity)
        stateLock.unlock()
        return elapsed >= idleTimeoutSec && !capturer.isRecording()
    }

    let stopRecQueue = DispatchQueue(label: "dev.iosqa.iphone.daemon.autostop")
    capturer.onMaxDurationReached = {
        stopRecQueue.async {
            if capturer.isRecording() && capturer.shouldAutoStopRecording() {
                _ = capturer.stopRecording()
            }
        }
    }

    // Remove state file on exit
    func removeStateFile() {
        if !stateFilePath.isEmpty {
            try? FileManager.default.removeItem(atPath: stateFilePath)
        }
    }

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sigInt.setEventHandler { requestShutdown() }
    sigInt.resume()
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    sigTerm.setEventHandler { requestShutdown() }
    sigTerm.resume()

    let discObs = NotificationCenter.default.addObserver(
        forName: AVCaptureDevice.wasDisconnectedNotification,
        object: device,
        queue: nil
    ) { _ in
        fputs("Capture device disconnected; shutting down daemon.\n", stderr)
        requestShutdown()
    }

    // Wait briefly for first frame before publishing state file
    let firstFrameDeadline = Date().addingTimeInterval(firstFrameTimeoutSec)
    while Date() < firstFrameDeadline && !capturer.isReady() && !isShutdownRequested() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    if !stateFilePath.isEmpty {
        let stateURL = URL(fileURLWithPath: stateFilePath)
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stateObj: [String: Any] = [
            "url": "http://127.0.0.1:\(actualPort)",
            "port": Int(actualPort),
            "pid": Int(getpid()),
            "device_name": device.localizedName,
            "device_id": device.uniqueID,
            "ready": capturer.isReady(),
        ]
        try? jsonBytes(stateObj).write(to: stateURL, options: .atomic)
    }

    print("CAPTURE_DAEMON_READY url=http://127.0.0.1:\(actualPort) pid=\(getpid()) ready=\(capturer.isReady())")
    fflush(stdout)

    // HTTP accept loop on background thread
    let httpQueue = DispatchQueue(label: "dev.iosqa.iphone.daemon.http", attributes: .concurrent)
    DispatchQueue.global(qos: .userInitiated).async {
        while !isShutdownRequested() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFd, $0, &clientLen)
                }
            }
            if clientFd < 0 {
                if isShutdownRequested() { break }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            var noSigPipe: Int32 = 1
            setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            httpQueue.async {
                defer { close(clientFd) }
                guard let req = readHttpRequest(fd: clientFd) else { return }
                touchActivity()

                let comps = URLComponents(string: "http://127.0.0.1\(req.target)")
                let pathname = comps?.path ?? req.target
                var query: [String: String] = [:]
                for item in comps?.queryItems ?? [] {
                    query[item.name] = item.value ?? ""
                }

                if pathname == "/health" && req.method == "GET" {
                    let body = jsonBytes(capturer.healthPayload(port: actualPort))
                    sendHttpResponse(fd: clientFd, status: 200, contentType: "application/json; charset=utf-8", body: body)
                    return
                }

                if pathname == "/snapshot" && req.method == "GET" {
                    let t0 = ProcessInfo.processInfo.systemUptime
                    let fmt = query["format"] ?? "jpg"
                    let qVal = Double(query["quality"] ?? "0.84") ?? 0.84
                    let reqMaxH = max(0, Int(query["max_height"] ?? "0") ?? 0)
                    guard let snap = capturer.encodeSnapshot(format: fmt, quality: qVal, maxHeight: reqMaxH) else {
                        sendHttpResponse(fd: clientFd, status: 503, contentType: "application/json; charset=utf-8", body: jsonBytes(["ok": false, "error": "not_ready"]))
                        return
                    }
                    if let outPath = query["out"], !outPath.isEmpty {
                        let outURL = URL(fileURLWithPath: outPath)
                        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        do {
                            try snap.data.write(to: outURL, options: .atomic)
                            let elapsedMs = round((ProcessInfo.processInfo.systemUptime - t0) * 10000.0) / 10.0
                            let body = jsonBytes([
                                "ok": true,
                                "path": outPath,
                                "bytes": snap.data.count,
                                "width": snap.width,
                                "height": snap.height,
                                "elapsed_ms": elapsedMs,
                            ])
                            sendHttpResponse(fd: clientFd, status: 200, contentType: "application/json; charset=utf-8", body: body)
                        } catch {
                            sendHttpResponse(fd: clientFd, status: 500, contentType: "application/json; charset=utf-8", body: jsonBytes(["ok": false, "error": "\(error)"]))
                        }
                        return
                    }
                    sendHttpResponse(fd: clientFd, status: 200, contentType: snap.contentType, body: snap.data)
                    return
                }

                if pathname == "/record/start" && req.method == "POST" {
                    let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                    guard let outPath = obj["out"] as? String, !outPath.isEmpty else {
                        sendHttpResponse(fd: clientFd, status: 400, contentType: "application/json; charset=utf-8", body: jsonBytes(["ok": false, "error": "missing_out"]))
                        return
                    }
                    let maxSec = (obj["seconds"] as? Double) ?? (obj["seconds"] as? Int).map(Double.init) ?? 0.0
                    let reqHd = (obj["hd"] as? Bool) ?? false
                    let reqMaxH = reqHd ? 0 : ((obj["max_height"] as? Int) ?? (obj["max_height"] as? Double).map(Int.init) ?? maxHeight)
                    let explicitBitrate = (obj["bitrate"] as? Int) ?? (obj["bitrate"] as? Double).map(Int.init)
                    let reqBitrate = explicitBitrate ?? (reqHd ? max(bitrate, 3_500_000) : bitrate)
                    let (code, respObj) = capturer.startRecording(outPath: outPath, maxSeconds: maxSec, bitrate: reqBitrate, maxHeight: reqMaxH)
                    sendHttpResponse(fd: clientFd, status: code, contentType: "application/json; charset=utf-8", body: jsonBytes(respObj))
                    return
                }

                if pathname == "/record/stop" && req.method == "POST" {
                    let (code, respObj) = capturer.stopRecording()
                    sendHttpResponse(fd: clientFd, status: code, contentType: "application/json; charset=utf-8", body: jsonBytes(respObj))
                    return
                }

                if pathname == "/shutdown" && req.method == "POST" {
                    sendHttpResponse(fd: clientFd, status: 200, contentType: "application/json; charset=utf-8", body: jsonBytes(["ok": true]))
                    requestShutdown()
                    return
                }

                sendHttpResponse(fd: clientFd, status: 404, contentType: "application/json; charset=utf-8", body: jsonBytes(["ok": false, "error": "not_found"]))
            }
        }
    }

    while !isShutdownRequested() {
        if idleExceeded() {
            fputs("Idle timeout reached; shutting down capture daemon.\n", stderr)
            requestShutdown()
            break
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }

    NotificationCenter.default.removeObserver(discObs)
    if capturer.isRecording() {
        _ = capturer.stopRecording()
    }
    session.stopRunning()
    removeStateFile()
    exit(0)
}

if daemonMode {
    runDaemon(device: device)
}

// MARK: - One-shot Snapshot / Recording Modes

let isSnapshot = !snapshotPath.isEmpty
let targetPath = isSnapshot ? snapshotPath : outputPath
let outURL = URL(fileURLWithPath: targetPath)
try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try? FileManager.default.removeItem(at: outURL)

final class FrameCapturer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let outURL: URL
    let bitrate: Int
    let isSnapshot: Bool
    var writer: AVAssetWriter?
    var writerInput: AVAssetWriterInput?
    var started = false
    var finished = false
    var snapshotSaved = false
    var frameCount = 0
    var firstFrameDate: Date?
    let ciContext = CIContext(options: nil)
    let lock = NSLock()

    init(outURL: URL, bitrate: Int, isSnapshot: Bool) {
        self.outURL = outURL
        self.bitrate = bitrate
        self.isSnapshot = isSnapshot
    }

    private func writeSnapshot(sampleBuffer: CMSampleBuffer) -> Bool {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return false }
        let ciImage = CIImage(cvPixelBuffer: pb)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return false }
        let ext = outURL.pathExtension.lowercased()
        let utType: UTType = (ext == "jpg" || ext == "jpeg") ? .jpeg : .png
        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, utType.identifier as CFString, 1, nil) else {
            return false
        }
        let opts: CFDictionary? = (utType == .jpeg) ? ([kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary) : nil
        CGImageDestinationAddImage(dest, cgImage, opts)
        return CGImageDestinationFinalize(dest)
    }

    func hasFirstFrame() -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return firstFrameDate
    }

    func isDone() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        lock.lock()
        defer { lock.unlock() }
        if finished { return }

        if isSnapshot {
            if writeSnapshot(sampleBuffer: sampleBuffer) {
                firstFrameDate = Date()
                frameCount = 1
                snapshotSaved = true
                finished = true
                print("Snapshot saved -> \(outURL.path)")
                fflush(stdout)
            }
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !started {
            guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            let srcW = Int(dims.width)
            let srcH = Int(dims.height)
            let (w, h) = computeEncodedSize(srcWidth: srcW, srcHeight: srcH, maxHeight: maxHeight)
            let fileType: AVFileType = outURL.pathExtension.lowercased() == "mov" ? .mov : .mp4
            do {
                let aw = try AVAssetWriter(outputURL: outURL, fileType: fileType)
                aw.shouldOptimizeForNetworkUse = true
                let settings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: w,
                    AVVideoHeightKey: h,
                    AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitrate,
                        AVVideoMaxKeyFrameIntervalKey: 30,
                    ],
                ]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                input.expectsMediaDataInRealTime = true
                guard aw.canAdd(input) else { return }
                aw.add(input)
                aw.startWriting()
                aw.startSession(atSourceTime: pts)
                writer = aw
                writerInput = input
                started = true
                firstFrameDate = Date()
                print("Recording started \(w)x\(h) -> \(outURL.path)")
                fflush(stdout)
            } catch {
                fputs("Writer init error: \(error)\n", stderr)
                finished = true
                return
            }
        }

        if let input = writerInput, input.isReadyForMoreMediaData, input.append(sampleBuffer) {
            frameCount += 1
        }
    }

    func finish(completion: @escaping () -> Void) {
        lock.lock()
        if isSnapshot || writer == nil {
            finished = true
            lock.unlock()
            completion()
            return
        }
        if finished {
            lock.unlock()
            completion()
            return
        }
        finished = true
        let aw = writer
        let input = writerInput
        lock.unlock()

        guard let aw = aw, let input = input else {
            completion()
            return
        }
        input.markAsFinished()
        aw.finishWriting { completion() }
    }
}

let session = AVCaptureSession()
session.beginConfiguration()
do {
    let input = try AVCaptureDeviceInput(device: device)
    guard session.canAddInput(input) else {
        fputs("Error: cannot add capture device input\n", stderr)
        exit(1)
    }
    session.addInput(input)
} catch {
    fputs("Error creating device input: \(error)\n", stderr)
    exit(1)
}

let videoOutput = AVCaptureVideoDataOutput()
videoOutput.videoSettings = [
    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
]
videoOutput.alwaysDiscardsLateVideoFrames = true
let sampleQueue = DispatchQueue(label: "dev.iosqa.iphone.capture")
let capturer = FrameCapturer(outURL: outURL, bitrate: bitrate, isSnapshot: isSnapshot)
videoOutput.setSampleBufferDelegate(capturer, queue: sampleQueue)

guard session.canAddOutput(videoOutput) else {
    fputs("Error: cannot add video output\n", stderr)
    exit(1)
}
session.addOutput(videoOutput)
session.commitConfiguration()
session.startRunning()

var stopRequested = false
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigInt.setEventHandler { stopRequested = true }
sigInt.resume()
let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTerm.setEventHandler { stopRequested = true }
sigTerm.resume()

// Wait for the first frame before starting the recording countdown (prevents 0-frame failures).
let waitFirstDeadline = Date().addingTimeInterval(firstFrameTimeoutSec)
var recordDeadline: Date? = nil
while !stopRequested && !capturer.isDone() {
    if let first = capturer.hasFirstFrame() {
        if isSnapshot { break }
        if recordDeadline == nil {
            recordDeadline = first.addingTimeInterval(durationSec)
        }
        if let end = recordDeadline, Date() >= end { break }
    } else if Date() >= waitFirstDeadline {
        fputs("Error: timed out waiting for first frame after \(firstFrameTimeoutSec)s\n", stderr)
        break
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
}

session.stopRunning()
let doneSem = DispatchSemaphore(value: 0)
capturer.finish { doneSem.signal() }
_ = doneSem.wait(timeout: .now() + 15.0)

let attrs = (try? FileManager.default.attributesOfItem(atPath: targetPath)) ?? [:]
let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
if isSnapshot {
    print("Saved snapshot \(size) bytes -> \(targetPath)")
    fflush(stdout)
    exit(capturer.snapshotSaved && size > 0 ? 0 : 1)
}
print("Saved \(size) bytes, \(capturer.frameCount) frames -> \(targetPath)")
fflush(stdout)
exit(size > 0 && capturer.frameCount > 0 ? 0 : 1)
