import AVFoundation
import CoreImage
import CoreMedia
import CoreMediaIO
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

var outputPath = ""
var snapshotPath = ""
var durationSec: Double = 60
var firstFrameTimeoutSec: Double = 8.0
var matchName = ""
var deviceID = ""
var bitrate = 3_500_000
var listOnly = false

let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--list":
        listOnly = true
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
        if i + 1 < args.count, let v = Int(args[i + 1]) { bitrate = max(500_000, v); i += 1 }
    case "--help", "-h":
        fputs("Usage: record_iphone [--list] [--snapshot <out.png|jpg>] [--output <file.mp4>] [--seconds N] [--first-frame-timeout N] [--name substr] [--device-id id] [--bitrate bps]\n", stderr)
        exit(0)
    default:
        break
    }
    i += 1
}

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

guard !outputPath.isEmpty || !snapshotPath.isEmpty else {
    fputs("Error: provide --output <file.mp4> or --snapshot <out.png|jpg>.\n", stderr)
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
            let w = Int(dims.width)
            let h = Int(dims.height)
            let fileType: AVFileType = outURL.pathExtension.lowercased() == "mov" ? .mov : .mp4
            do {
                let aw = try AVAssetWriter(outputURL: outURL, fileType: fileType)
                let settings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: w,
                    AVVideoHeightKey: h,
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
