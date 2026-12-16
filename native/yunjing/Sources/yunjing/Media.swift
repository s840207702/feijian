import AVFoundation
import CoreImage
import Foundation
import ImageIO

let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "webp", "bmp", "tif", "tiff", "gif"]

func loadImage(_ path: String) throws -> CGImage {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
        throw UsageError("读不了这张图：\(path)")
    }
    return uprightImage(img, orientation: imageOrientation(path))
}

/// 图里记的方向（EXIF 1～8）；没记的是 1。
func imageOrientation(_ path: String) -> Int {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let o = (info[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (1...8).contains(o) else { return 1 }
    return o
}

func savePNG(_ img: CGImage, to path: String) throws {
    guard let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else {
        throw UsageError("写不了这个文件：\(path)")
    }
    CGImageDestinationAddImage(d, img, nil)
    if !CGImageDestinationFinalize(d) { throw UsageError("写不了这个文件：\(path)") }
}

/// 手机竖拍的照片存的是没转的画面，另记一个方向（EXIF 1～8）。摆正了再用：找重点、出片、取景器才是同一个方向。
func uprightImage(_ img: CGImage, orientation: Int) -> CGImage {
    guard (2...8).contains(orientation) else { return img }
    let w = img.width, h = img.height, swap = orientation >= 5
    let W = swap ? h : w, H = swap ? w : h
    // 颜色不动：原来的色彩空间能画就用原来的，不能（索引色、CMYK）就换成标准 sRGB
    let own = img.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
    guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: own ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return img }
    // 画布的 y 往上；先写成“原图的 (x, y) 落在摆正后的哪里”（都按 y 往下），再换算
    let fw = CGFloat(w), fh = CGFloat(h)
    let m: CGAffineTransform   // x' = a·x + c·y + tx，y' = b·x + d·y + ty
    switch orientation {
    case 2: m = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: fw, ty: 0)
    case 3: m = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: fw, ty: fh)
    case 4: m = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: fh)
    case 5: m = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case 6: m = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: fh, ty: 0)
    case 7: m = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: fh, ty: fw)
    default: m = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: fw)
    }
    let flipSrc = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: fh), flipDst = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(H))
    ctx.concatenate(flipSrc.concatenating(m).concatenating(flipDst))
    ctx.interpolationQuality = .none
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage() ?? img
}

/// 画面贴图最长边不超过 4096（显卡贴图上限内，4K 录屏原样用）。
func fitTexture(_ img: CGImage, longest: Int = 4096) -> CGImage {
    let l = max(img.width, img.height)
    // 一律重画成标准 sRGB 的 8 位图：没标色彩空间的图、各种像素格式到 SceneKit 里才一致
    let k = l <= longest ? 1.0 : Double(longest) / Double(l)
    let w = Int(Double(img.width) * k), h = Int(Double(img.height) * k)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()!
}

/// 视频信息。
func videoInfo(_ path: String) throws -> (w: Int, h: Int, duration: Double, fps: Double) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first else { throw UsageError("这个文件里没有画面：\(path)") }
    let size = track.naturalSize.applying(track.preferredTransform)
    // 按画面自己的长度算，不按整个文件的：声音常比画面长，照整个文件排会在最后停着同一帧（复审 W03）
    let end = CMTimeGetSeconds(track.timeRange.end), all = CMTimeGetSeconds(asset.duration)
    return (Int(abs(size.width)), Int(abs(size.height)), end.isFinite && end > 0 ? min(end, all) : all, Double(track.nominalFrameRate))
}

/// 读到的最后一帧离画面该结束的地方还差一截、而且读的时候出过错：录屏没录完或没拷完，不能当成正常结尾（复审 W04）。
func checkComplete(_ reader: AVAssetReader, readTo last: Double, of duration: Double) throws {
    if reader.status == .failed, duration - last > 0.5 {
        throw UsageError("这段录屏不完整，后面的画面读不出来（没录完或没拷完），重新拷一份再试")
    }
}

/// 竖拍、倒着拍的视频存的是没转的画面，另记一个“播放时怎么转”。解出来的每一帧都要按它摆正。
struct Upright {
    private let a: Int, b: Int, c: Int, d: Int   // x' = a·x + c·y，y' = b·x + d·y（y 往下）

    init(_ track: AVAssetTrack) {
        let t = track.preferredTransform
        let m = [t.a, t.b, t.c, t.d].map { Int($0.rounded()) }
        // 只认转 90 度的倍数和镜像；别的（斜着的、没写对的）当作不用转
        if abs(m[0] * m[3] - m[1] * m[2]) == 1, m.allSatisfy({ abs($0) <= 1 }), m[0] * m[1] == 0 { (a, b, c, d) = (m[0], m[1], m[2], m[3]) }
        else { (a, b, c, d) = (1, 0, 0, 1) }
    }

    var isIdentity: Bool { a == 1 && d == 1 }

    func apply(_ g: Gray) -> Gray {
        if isIdentity { return g }
        let w = a != 0 ? g.w : g.h, h = a != 0 ? g.h : g.w
        // 反过来：摆正后的 (X, Y) 在原来的哪个点
        let x0 = a + b < 0 ? g.w - 1 : 0, y0 = c + d < 0 ? g.h - 1 : 0
        let stepX = a + c * g.w, stepY = b + d * g.w, start = y0 * g.w + x0
        var o = [UInt8](repeating: 0, count: w * h)
        g.px.withUnsafeBufferPointer { s in
            o.withUnsafeMutableBufferPointer { q in
                for y in 0..<h {
                    var i = start + y * stepY
                    for x in 0..<w { q[y * w + x] = s[i]; i += stepX }
                }
            }
        }
        return Gray(w: w, h: h, px: o)
    }

    func apply(_ img: CIImage) -> CIImage {
        if isIdentity { return img }
        let o: CGImagePropertyOrientation
        switch (a, b, c, d) {
        case (0, 1, -1, 0): o = .right
        case (-1, 0, 0, -1): o = .down
        case (0, -1, 1, 0): o = .left
        case (-1, 0, 0, 1): o = .upMirrored
        case (1, 0, 0, -1): o = .downMirrored
        case (0, 1, 1, 0): o = .leftMirrored
        default: o = .rightMirrored
        }
        return img.oriented(o)
    }
}

/// 按时间顺序取视频帧：要第 t 秒的画面，就往后读到 t 为止（快进时跳过中间的帧）。
final class FrameReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let ci = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
    private let upright: Upright
    private var pending: CMSampleBuffer?
    private var current: CGImage?
    private var lastPts = 0.0

    init(_ path: String) throws {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = asset.tracks(withMediaType: .video).first else { throw UsageError("这个文件里没有画面：\(path)") }
        upright = Upright(track)
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
    }

    /// 第 t 秒的画面：取不晚于 t 的最后一帧；只把真要用的那一帧转成图（快进跳过的帧不转）。
    func frame(at t: Double) -> CGImage? {
        func pts(_ b: CMSampleBuffer) -> Double { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(b)) }
        if pending == nil { pending = output.copyNextSampleBuffer() }
        var chosen: CMSampleBuffer?
        while let b = pending, pts(b) <= t + 1e-3 {
            chosen = b
            pending = output.copyNextSampleBuffer()
        }
        if chosen == nil && current == nil { chosen = pending }
        if let c = chosen { lastPts = pts(c) }
        if let c = chosen, let px = CMSampleBufferGetImageBuffer(c) {
            let img = upright.apply(CIImage(cvPixelBuffer: px))
            current = ci.createCGImage(img, from: img.extent).map { fitTexture($0) }
        }
        return current
    }

    /// 出完以后问一句：要到第 t 秒，真读到那里了吗（不是半路读坏了、后面都在重复最后一帧）。
    func check(upTo t: Double) throws { try checkComplete(reader, readTo: lastPts, of: t) }
}
