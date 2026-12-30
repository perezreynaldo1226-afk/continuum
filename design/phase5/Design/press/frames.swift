// Brightness of one rectangle in every frame of a screen recording: swift press/frames.swift MOVIE X Y W H [STEP FROM TO]
// Prints "seconds<TAB>mean brightness 0–255" per frame step. Used to show press feedback from a real press.
import AVFoundation
import CoreGraphics
let a = CommandLine.arguments
let asset = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let rect = CGRect(x: Double(a[2])!, y: Double(a[3])!, width: Double(a[4])!, height: Double(a[5])!)
let step = a.count > 6 ? Double(a[6])! : 0.05
let gen = AVAssetImageGenerator(asset: asset)
gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
let duration = a.count > 8 ? Double(a[8])! : CMTimeGetSeconds(asset.duration)
var t = a.count > 7 ? Double(a[7])! : 0.0
while t < duration {
    if let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil), let crop = img.cropping(to: rect) {
        let w = crop.width, h = crop.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        print(String(format: "%.2f\t%.1f", t, Double(sum) / Double(w * h * 3)))
    }
    t += step
}
