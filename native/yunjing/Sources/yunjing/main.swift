import Foundation

// 运镜小程序。用法见 usage；非丨剪的运镜页和 Agent 用的是同一套命令。

let usage = """
运镜：把录屏或截图做成 3D 运镜视频。看哪里全靠规则（截图找字块；录屏追鼠标、看画面变化），不用 AI。

用法：
  yunjing plan <录屏或截图> [选项] [--out 方案.json]     只出方案：看哪几处、什么时候看。可以改完再交回来渲染
  yunjing render <录屏或截图 | 方案.json> --out 成片.mp4 [选项]
  yunjing preview <录屏或截图 | 方案.json> [选项] [--fps 30]   给取景器的数据：方案加每一帧镜头怎么摆（不渲染，很快）
  yunjing ocr <图> [<图> …]                       读图上的字（整理起名用）：每张图一行 JSON {"path", "lines"}

选项：
  --style  平推 | 侧滑 | 立起 | 悬浮 | 拉远揭示 | 聚光 | 放大镜 | 分层浮起 | 甩镜 | 跳切   （默认 侧滑）
  --amp    轻 | 中 | 强                     幅度：转多少角度、最近推多近（默认 轻）
  --curve  自动 | 柔和 | 利落 | 弹性 | 匀速 | 甩   镜头怎么过去（默认 自动：每种样式配最顺的）
  --look   深色 | 浅色 | 透明                透明时出 .mov（ProRes 4444，带透明通道）（默认 深色）
  --sec    秒数                             截图做多长（默认按重点数，6～10 秒）
  --size   1920x1080                        成片尺寸
  --samples 16                              每帧叠几次：越多景深、运动模糊越顺，越慢（预览可用 4）
  --plan   方案.json                         用改过的方案（看哪几处）渲染
  --retime yes                              截图的重点改过后，按现在的顺序重新排时间
  --ffmpeg 路径                              不给就找自己旁边和 PATH 里的
  --still  图.png                            截图带着“要转一下”的方向标记时，把摆正的图另存一份（取景器用；没有标记不写）

录屏先分析，每读一段打印一行“分析 0.123”；渲染时每完成一帧打印一行“进度 0.123”。
"""

struct Args {
    var cmd = ""
    var input = ""
    var out: String?
    var opts: [String: String] = [:]

    init(_ argv: [String]) throws {
        var rest = Array(argv.dropFirst())
        guard !rest.isEmpty, !["-h", "--help", "help"].contains(rest[0]) else { throw UsageError(usage) }
        cmd = rest.removeFirst()
        guard ["plan", "render", "preview"].contains(cmd) else { throw UsageError("不认识的命令“\(cmd)”\n\n" + usage) }
        while !rest.isEmpty {
            let a = rest.removeFirst()
            if a.hasPrefix("--") {
                guard !rest.isEmpty else { throw UsageError("\(a) 后面要跟一个值") }
                let v = rest.removeFirst()
                if a == "--out" { out = v } else { opts[String(a.dropFirst(2))] = v }
            } else if input.isEmpty {
                input = a
            } else {
                throw UsageError("多了一个参数“\(a)”")
            }
        }
        guard !input.isEmpty else { throw UsageError("要给一个录屏、截图或方案文件\n\n" + usage) }
        let known: Set<String> = ["style", "amp", "curve", "look", "sec", "size", "samples", "plan", "ffmpeg", "fps", "retime", "still"]
        if let bad = opts.keys.first(where: { !known.contains($0) }) { throw UsageError("不认识的选项 --\(bad)") }
    }
}

/// 按输入做方案：截图找字块；录屏追鼠标、看画面变化排镜头。
func makePlan(_ a: Args) throws -> Plan {
    var plan: Plan
    let planPath = a.opts["plan"] ?? (a.input.lowercased().hasSuffix(".json") ? a.input : nil)
    if let pp = planPath {
        plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: URL(fileURLWithPath: pp)))
        if !a.input.lowercased().hasSuffix(".json") { plan.source = a.input }
    } else {
        let ext = (a.input as NSString).pathExtension.lowercased()
        if imageExts.contains(ext) {
            let img = try loadImage(a.input)
            if let s = a.opts["still"], imageOrientation(a.input) != 1 { try savePNG(fitTexture(img, longest: 1600), to: s) }
            let amp = Amp(ampNames[a.opts["amp"] ?? "轻"] ?? 0)
            let blocks = findBlocks(img, zmax: amp.zmax)
            let sec = a.opts["sec"].flatMap(Double.init) ?? min(10, max(6, 3.2 + 2.2 * Double(blocks.count)))
            plan = Plan(source: a.input, kind: "image", width: img.width, height: img.height, duration: sec, fps: 30, timeMap: nil,
                        focus: spreadFocus(blocks, duration: sec), clicks: nil, style: "侧滑", amp: "轻", curve: "自动", look: "深色")
        } else {
            // 只出方案又没给 --out 时方案打在标准输出上，进度就改打到错误输出，免得混在一起
            let quiet = a.cmd != "render" && a.out == nil
            let vp = try analyzeVideo(a.input) { p in
                let line = String(format: "分析 %.3f\n", p)
                if quiet { FileHandle.standardError.write(Data(line.utf8)) } else { print(line, terminator: ""); fflush(stdout) }
            }
            for l in vp.log { FileHandle.standardError.write(Data((l + "\n").utf8)) }
            plan = vp.plan
        }
    }
    if let v = a.opts["style"] { plan.style = v }
    if let v = a.opts["amp"] { plan.amp = v }
    if let v = a.opts["curve"] { plan.curve = v }
    if let v = a.opts["look"] { plan.look = v }
    try checkChoice(plan.style, styleNames, "样式")
    try checkChoice(plan.amp, ampNames, "幅度")
    if plan.curve != "自动" { try checkChoice(plan.curve, curveNames, "曲线") }
    try checkChoice(plan.look, lookNames, "外观")
    if a.opts["retime"] != nil || (planPath != nil && a.opts["sec"] != nil), plan.kind == "image" {
        // 截图的重点改过（取景器里点的），或给了新时长：按现在的顺序重新排时间，时长没给就按重点数定
        let sec = a.opts["sec"].flatMap(Double.init) ?? min(10, max(6, 3.2 + 2.2 * Double(plan.focus.count)))
        plan.duration = sec
        plan.focus = spreadFocus(plan.focus, duration: sec)
    }
    plan.focus.sort { $0.t < $1.t }
    return plan
}

func run() throws {
    if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "ocr" {
        return try runOcr(Array(CommandLine.arguments.dropFirst(2)))
    }
    let a = try Args(CommandLine.arguments)
    let plan = try makePlan(a)
    if a.cmd == "preview" {
        let fps = Int(a.opts["fps"] ?? "30") ?? 30
        let data = try previewJSON(plan: plan, fps: max(1, min(60, fps)))
        if let o = a.out { try data.write(to: URL(fileURLWithPath: o)) } else { FileHandle.standardOutput.write(data + Data("\n".utf8)) }
        return
    }
    if a.cmd == "plan" {
        let data = try plan.json()
        if let o = a.out { try data.write(to: URL(fileURLWithPath: o)) } else { FileHandle.standardOutput.write(data + Data("\n".utf8)) }
        return
    }
    guard let out = a.out else { throw UsageError("render 要用 --out 指定成片路径") }
    let sz = (a.opts["size"] ?? "1920x1080").split(separator: "x").compactMap { Int($0) }
    guard sz.count == 2, sz[0] >= 64, sz[1] >= 64 else { throw UsageError("--size 写成 1920x1080 这样") }
    let samples = Int(a.opts["samples"] ?? "16") ?? 16
    let ffmpeg = try findFFmpeg(a.opts["ffmpeg"])

    let motion = buildMotion(style: styleNames[plan.style]!, amp: Amp(ampNames[plan.amp]!), curve: curveNames[resolvedCurve(plan)]!,
                             focus: plan.focus, duration: plan.duration)
    let stage = Stage(plan: plan, motion: motion)
    let r = try Renderer(stage: stage, width: sz[0], height: sz[1], samples: samples)
    let alpha = plan.look == "透明"
    let enc = try Encoder(ffmpeg: ffmpeg, out: out, width: sz[0], height: sz[1], fps: plan.fps, alpha: alpha)
    var reader: FrameReader?
    if plan.kind == "video" { reader = try FrameReader(plan.source) } else { stage.setImage(fitTexture(try loadImage(plan.source))) }
    let n = plan.frameCount
    for f in 0..<n {
        let t = Double(f) / Double(plan.fps)
        if let rd = reader {
            let st = plan.timeMap.map { $0[min(f, $0.count - 1)] } ?? t
            if let img = rd.frame(at: st) { stage.setImage(img) }
        }
        enc.write(r.frame(t, fps: plan.fps))
        print(String(format: "进度 %.3f", Double(f + 1) / Double(n)))
        fflush(stdout)
    }
    if let rd = reader { try rd.check(upTo: plan.timeMap?.last ?? plan.duration) }
    try enc.finish()
}

do {
    try run()
} catch let e as UsageError {
    FileHandle.standardError.write(Data((e.description + "\n").utf8))
    exit(2)
} catch {
    FileHandle.standardError.write(Data("出错了：\(error)\n".utf8))
    exit(1)
}
