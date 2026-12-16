import Accelerate
import AppKit
import ImageIO
import Metal
import SceneKit

/// 一帧叠 samples 次：每次镜头在光圈上挪一点（景深）、时间在快门里挪一点（运动模糊），平均起来。
final class Renderer {
    let stage: Stage
    let W: Int, H: Int
    let samples: Int
    private let renderer: SCNRenderer
    private var acc: [Float]
    private var tmp: [Float]
    private var px: [UInt8]

    init(stage: Stage, width: Int, height: Int, samples: Int) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw UsageError("这台电脑的显卡用不了 Metal，没法渲染 3D") }
        self.stage = stage
        W = width
        H = height
        self.samples = max(1, samples)
        renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = stage.scene
        renderer.pointOfView = stage.camNode
        renderer.autoenablesDefaultLighting = false
        acc = [Float](repeating: 0, count: W * H * 4)
        tmp = acc
        px = [UInt8](repeating: 0, count: W * H * 4)
    }

    /// 渲出第 t 秒这一帧，返回 RGBA（不预乘）。
    func frame(_ t: Double, fps: Int) -> [UInt8] {
        vDSP_vclr(&acc, 1, vDSP_Length(acc.count))
        let shutter = 0.5 / Double(fps)
        for s in 0..<samples {
            let ts = t + ((Double(s) + 0.5) / Double(samples) - 0.5) * shutter
            let lens = stage.update(ts)
            // 光圈上均匀撒点（向日葵排法）
            let r = samples == 1 ? 0 : sqrt((Double(s) + 0.5) / Double(samples))
            let a = Double(s) * 2.39996323
            stage.place(lens, ax: r * cos(a), ay: r * sin(a))
            let img = renderer.snapshot(atTime: 0, with: CGSize(width: W, height: H), antialiasingMode: .multisampling4X)
            guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            px.withUnsafeMutableBytes { raw in
                // 用渲染结果自己的色彩空间画，不做转换（转换会把暗部压黑）
                let cs = cg.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.clear(CGRect(x: 0, y: 0, width: W, height: H))
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
            }
            vDSP_vfltu8(px, 1, &tmp, 1, vDSP_Length(px.count))
            vDSP_vadd(acc, 1, tmp, 1, &acc, 1, vDSP_Length(acc.count))
        }
        var k = 1 / Float(samples)
        vDSP_vsmul(acc, 1, &k, &acc, 1, vDSP_Length(acc.count))
        var out = [UInt8](repeating: 0, count: W * H * 4)
        // 预乘 → 不预乘（透明背景要用）
        for i in stride(from: 0, to: acc.count, by: 4) {
            let a = acc[i + 3]
            let inv: Float = a > 0.5 ? 255 / a : 0
            out[i] = UInt8(min(255, (acc[i] * inv).rounded()))
            out[i + 1] = UInt8(min(255, (acc[i + 1] * inv).rounded()))
            out[i + 2] = UInt8(min(255, (acc[i + 2] * inv).rounded()))
            out[i + 3] = UInt8(min(255, a.rounded()))
        }
        return out
    }
}

/// 找 ffmpeg：先看 --ffmpeg，再看自己旁边（软件包里两者放在一起），最后看 PATH。
func findFFmpeg(_ given: String?) throws -> String {
    // 给的是路径就照用；只给个名字（ffmpeg）就和下面一样去找
    if let g = given, g.contains("/") {
        guard FileManager.default.isExecutableFile(atPath: g) else { throw UsageError("--ffmpeg 给的文件不能运行：\(g)") }
        return g
    }
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    var cands = [me.appendingPathComponent("ffmpeg").path]
    for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") { cands.append("\(dir)/ffmpeg") }
    cands += ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    if let f = cands.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return f }
    throw UsageError("找不到 ffmpeg，用 --ffmpeg 指定")
}

/// 把一帧帧画面交给 ffmpeg 编码。透明背景出 ProRes 4444 的 .mov，否则 H.264 的 .mp4。
final class Encoder {
    private let proc = Process()
    private let pipe = Pipe()
    private let err = Pipe()

    init(ffmpeg: String, out: String, width: Int, height: Int, fps: Int, alpha: Bool) throws {
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        var args = ["-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgba", "-s", "\(width)x\(height)", "-r", "\(fps)", "-i", "-"]
        if alpha {
            args += ["-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", "-vendor", "apl0"]
        } else {
            args += ["-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                     "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"]
        }
        args.append(out)
        proc.arguments = args
        proc.standardInput = pipe
        proc.standardError = err
        try proc.run()
    }

    func write(_ rgba: [UInt8]) {
        rgba.withUnsafeBytes { pipe.fileHandleForWriting.write(Data($0)) }
    }

    func finish() throws {
        pipe.fileHandleForWriting.closeFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw UsageError("编码失败：\(msg.prefix(600))")
        }
    }
}
