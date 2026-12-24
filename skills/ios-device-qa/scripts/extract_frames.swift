import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Compile once on macOS:
//   swiftc -O extract_frames.swift -o extract_frames
//
// Modes:
//   extract_frames montage <video> <outDir> <startSec> <endSec> <stepSec> <maxFrames> [maxSizePx=720] [format=jpg|png]
//   extract_frames sample  <video> <outDir> <fps> <maxFrames> [maxSizePx=192]

let args = Array(CommandLine.arguments.dropFirst())
guard let mode = args.first else {
    fputs("Usage: extract_frames <montage|sample> ...\n", stderr)
    exit(2)
}

func saveImage(_ cgImage: CGImage, to url: URL, format: String, quality: Double = 0.84) -> Bool {
    let usePng = format.lowercased() == "png"
    let utType: UTType = usePng ? .png : .jpeg
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType.identifier as CFString, 1, nil) else {
        return false
    }
    let opts: CFDictionary? = usePng ? nil : ([kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationAddImage(dest, cgImage, opts)
    return CGImageDestinationFinalize(dest)
}

func makeGenerator(for url: URL, maxSizePx: Int, toleranceSec: Double) -> (AVURLAsset, AVAssetImageGenerator, Double) {
    let asset = AVURLAsset(url: url)
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    if maxSizePx > 0 {
        gen.maximumSize = CGSize(width: maxSizePx, height: maxSizePx)
    }
    let tol = CMTime(seconds: max(0.0, toleranceSec), preferredTimescale: 600)
    gen.requestedTimeToleranceBefore = tol
    gen.requestedTimeToleranceAfter = tol
    let duration = CMTimeGetSeconds(asset.duration)
    return (asset, gen, duration.isFinite ? max(0.0, duration) : 0.0)
}

let fm = FileManager.default

switch mode {
case "montage":
    guard args.count >= 7 else {
        fputs("Usage: extract_frames montage <video> <outDir> <startSec> <endSec> <stepSec> <maxFrames> [maxSizePx=720] [format=jpg|png]\n", stderr)
        exit(2)
    }
    let videoPath = args[1]
    let outDir = args[2]
    let startSec = Double(args[3]) ?? 0.0
    let endArg = Double(args[4]) ?? -1.0
    let stepSec = max(0.05, Double(args[5]) ?? 1.0)
    let maxFrames = max(1, Int(args[6]) ?? 240)
    let maxSizePx = args.count >= 8 ? max(64, Int(args[7]) ?? 720) : 720
    let format = args.count >= 9 ? args[8].lowercased() : "jpg"
    let ext = format == "png" ? "png" : "jpg"

    let (_, gen, duration) = makeGenerator(for: URL(fileURLWithPath: videoPath), maxSizePx: maxSizePx, toleranceSec: 0.03)
    let endSec = (endArg < 0 || endArg > duration) ? max(0.0, duration - 0.05) : endArg
    print(String(format: "DURATION=%.2f", duration))
    try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

    var times: [Double] = []
    if endSec <= startSec {
        times = [max(0.0, min(startSec, max(0.0, duration - 0.05)))]
    } else {
        var t = startSec
        while t <= endSec + 0.001 && times.count < 360 {
            times.append(t)
            t += stepSec
        }
    }
    if times.count > maxFrames {
        var sampled: [Double] = []
        let denom = max(1, maxFrames - 1)
        for i in 0..<maxFrames {
            let idx = Int(Double(i) * Double(times.count - 1) / Double(denom))
            sampled.append(times[idx])
        }
        times = sampled
    }

    for (i, sec) in times.enumerated() {
        let cm = CMTime(seconds: sec, preferredTimescale: 600)
        do {
            var actual = CMTime.zero
            let img = try gen.copyCGImage(at: cm, actualTime: &actual)
            let ts = CMTimeGetSeconds(actual)
            let fname = String(format: "f_%03d_%.2fs.%@", i, ts, ext)
            let outURL = URL(fileURLWithPath: "\(outDir)/\(fname)")
            if saveImage(img, to: outURL, format: ext, quality: 0.84) {
                print(String(format: "FRAME %@ %.2f %dx%d", fname, ts, img.width, img.height))
            }
        } catch {
            print("ERR \(sec): \(error)")
        }
    }

case "sample":
    guard args.count >= 5 else {
        fputs("Usage: extract_frames sample <video> <outDir> <fps> <maxFrames> [maxSizePx=192]\n", stderr)
        exit(2)
    }
    let videoPath = args[1]
    let outDir = args[2]
    let fps = max(1.0, Double(args[3]) ?? 10.0)
    let maxFrames = max(2, Int(args[4]) ?? 400)
    let maxSizePx = args.count >= 6 ? max(64, Int(args[5]) ?? 192) : 192

    let (_, gen, duration) = makeGenerator(for: URL(fileURLWithPath: videoPath), maxSizePx: maxSizePx, toleranceSec: 0.02)
    let step = 1.0 / fps
    try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

    var t = 0.0
    var count = 0
    while t < duration && count < maxFrames {
        let cm = CMTime(seconds: t, preferredTimescale: 600)
        var actual = CMTime.zero
        if let img = try? gen.copyCGImage(at: cm, actualTime: &actual) {
            let ms = Int((CMTimeGetSeconds(actual) * 1000.0).rounded())
            let outURL = URL(fileURLWithPath: String(format: "%@/%08d.jpg", outDir, ms))
            if saveImage(img, to: outURL, format: "jpg", quality: 0.78) {
                count += 1
            }
        }
        t += step
    }
    print(String(format: "SAMPLED count=%d duration=%.3f", count, duration))

default:
    fputs("Unknown mode: \(mode) (expected montage or sample)\n", stderr)
    exit(2)
}
