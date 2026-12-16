import Accelerate
import AVFoundation
import CoreImage
import Foundation

// 录屏自动找重点：全是规则，不用 AI。
// 1. 找“正在变的地方”：每秒取 10 帧，只认硬变化（颜色差大）；一直在闪的地方（动态壁纸、时钟）排除。
// 2. 追鼠标：用箭头的黑边轮廓做模板，在有变化的地方和上一次鼠标附近找；鼠标刚动过就看鼠标周围。
// 3. 排镜头：几处操作装进一个镜头还能放大 1.6 倍就合，装不下另起；镜头最短 1.5 秒。
// 4. 定快进：没动静的地方 4 倍，同一处停很久（等日志、等进度）3 倍。

/// Windows 箭头（4K、200% 缩放下截的）：# 是黑边，o 是亮，. 是过渡。鼠标尖在 (4, 4)。
private let cursorArt = """
oooooooooooooooooooooooooooooooo
oooooooooooooooooooooooooooooooo
oooooooooooooooooooooooooooooooo
oooooooooooooooooooooooooooooooo
oooo#.oooooooooooooooooooooooooo
oooo##.ooooooooooooooooooooooooo
oooo#...oooooooooooooooooooooooo
oooo#oo#.ooooooooooooooooooooooo
oooo#.oo#.oooooooooooooooooooooo
oooo#.ooo#.ooooooooooooooooooooo
oooo#.oooo#.oooooooooooooooooooo
oooo#.ooooo..ooooooooooooooooooo
oooo#.ooooo...oooooooooooooooooo
oooo#.ooooooo..ooooooooooooooooo
oooo#.ooooooo.#.oooooooooooooooo
oooo#.ooooooooo#.ooooooooooooooo
oooo#.oooooooooo#.oooooooooooooo
oooo#.ooooooooooo#.ooooooooooooo
oooo#.ooooooooooo.#.oooooooooooo
oooo#.oooooooooooo.#.ooooooooooo
oooo#.ooooooooooooo.#.oooooooooo
oooo#.oooooooooooooo.#.ooooooooo
oooo#.ooooooooooooooo.#.oooooooo
oooo#.oooooooooooooooo.#.ooooooo
oooo#.oooooooooooooooooo..oooooo
oooo#.oooooooooo........#.oooooo
oooo#.oooo.ooooo#########.oooooo
oooo#.oooo#.oooo#.oooooooooooooo
oooo#.oo.#.#.oooo#.ooooooooooooo
oooo#.o.#.o#.oooo#.ooooooooooooo
oooo#o.#.oo...ooo.#.oooooooooooo
oooo#.#.oooo##oooo##oooooooooooo
oooo.#.ooooo...ooo.#.ooooooooooo
ooooooooooooo.#oooo.#ooooooooooo
ooooooooooooo.#o..#.oooooooooooo
oooooooooooooo.#...ooooooooooooo
ooooooooooooooo..ooooooooooooooo
"""

/// 鼠标模板：黑边点、内部亮点（相对鼠标尖的偏移）。scale 是相对 4K 的缩放；invert 时黑白反过来（Mac 的黑箭头白边）。
private struct CursorTemplate {
    var dark: [(Int, Int)] = []
    var inner: [(Int, Int)] = []
    var probe: [(Int, Int)] = []    // 先查的一小撮黑边点，不像就跳过
    let invert: Bool
    init(scale: Double, invert: Bool) {
        self.invert = invert
        let rows = cursorArt.split(separator: "\n").map { Array($0) }
        var d = Set<[Int]>(), inn = Set<[Int]>()
        for (y, r) in rows.enumerated() {
            let xs = r.indices.filter { r[$0] == "#" }
            for x in xs { d.insert([Int((Double(x - 4) * scale).rounded()), Int((Double(y - 4) * scale).rounded())]) }
            if let a = xs.min(), let b = xs.max(), b - a >= 2 {
                for x in (a + 1)..<b where r[x] == "o" { inn.insert([Int((Double(x - 4) * scale).rounded()), Int((Double(y - 4) * scale).rounded())]) }
            }
        }
        inn.subtract(d)
        dark = d.map { ($0[0], $0[1]) }.sorted { $0.1 * 100 + $0.0 < $1.1 * 100 + $1.0 }
        inner = inn.map { ($0[0], $0[1]) }
        probe = stride(from: 0, to: dark.count, by: max(1, dark.count / 16)).map { dark[$0] }
    }
}

/// 一帧灰度图。
struct Gray {
    let w: Int, h: Int
    var px: [UInt8]
    subscript(x: Int, y: Int) -> UInt8 { px[y * w + x] }
}

private func toGray(_ pb: CVPixelBuffer) -> Gray {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var src = vImage_Buffer(data: CVPixelBufferGetBaseAddress(pb), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: CVPixelBufferGetBytesPerRow(pb))
    var out = [UInt8](repeating: 0, count: w * h)
    out.withUnsafeMutableBytes { raw in
        var dst = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
        // BGRA → 灰度（亮度系数，按 256 定点）
        let m: [Int16] = [29, 150, 77, 0]
        _ = vImageMatrixMultiply_ARGB8888ToPlanar8(&src, &dst, m, 256, nil, 0, vImage_Flags(kvImageNoFlags))
    }
    return Gray(w: w, h: h, px: out)
}

private func scaled(_ g: Gray, _ w: Int, _ h: Int) -> Gray {
    var out = [UInt8](repeating: 0, count: w * h)
    var px = g.px
    px.withUnsafeMutableBytes { s in
        out.withUnsafeMutableBytes { d in
            var src = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(g.h), width: vImagePixelCount(g.w), rowBytes: g.w)
            var dst = vImage_Buffer(data: d.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
            _ = vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
        }
    }
    return Gray(w: w, h: h, px: out)
}

/// 在 box 里找鼠标，返回鼠标尖位置和像不像（0～1）。
private func findCursor(_ g: Gray, box: (Int, Int, Int, Int), tpl: CursorTemplate) -> (Int, Int, Double)? {
    let x0 = max(0, box.0 - 40), y0 = max(0, box.1 - 40), x1 = min(g.w, box.2 + 40), y1 = min(g.h, box.3 + 40)
    let minX = -(tpl.dark.map { $0.0 }.min() ?? 0), maxX = tpl.inner.map { $0.0 }.max().map { max($0, tpl.dark.map { $0.0 }.max() ?? 0) } ?? 0
    let maxY = tpl.dark.map { $0.1 }.max() ?? 0
    guard x1 - x0 > maxX + minX, y1 - y0 > maxY else { return nil }
    let isDark: (UInt8) -> Bool = tpl.invert ? { $0 > 200 } : { $0 < 100 }
    let isLit: (UInt8) -> Bool = tpl.invert ? { $0 < 100 } : { $0 > 200 }
    var best: (Int, Int, Double)?
    let need = Int(Double(tpl.probe.count) * 0.7)
    for ty in y0..<(y1 - maxY) {
        for tx in (x0 + minX)..<(x1 - maxX) {
            guard isDark(g[tx, ty]) else { continue }   // 鼠标尖一定在黑边上
            var hit = 0
            for (dx, dy) in tpl.probe where isDark(g[tx + dx, ty + dy]) { hit += 1 }
            if hit < need { continue }
            var d = 0, l = 0
            for (dx, dy) in tpl.dark where isDark(g[tx + dx, ty + dy]) { d += 1 }
            for (dx, dy) in tpl.inner where isLit(g[tx + dx, ty + dy]) { l += 1 }
            let s = (Double(d) / Double(tpl.dark.count) + Double(l) / Double(max(1, tpl.inner.count))) / 2
            if s >= 0.8 && s > (best?.2 ?? 0) { best = (tx, ty, s) }
        }
    }
    return best
}

struct VideoPlan {
    var plan: Plan
    var log: [String]
}

/// 分析录屏，做出方案。progress 回报 0～1。
func analyzeVideo(_ path: String, progress: (Double) -> Void) throws -> VideoPlan {
    let info = try videoInfo(path)
    let SW = info.w, SH = info.h, DUR = info.duration
    let AF = 10.0
    let AW = 1920, AH = max(64, Int((Double(SH) * 1920 / Double(SW) / 16).rounded()) * 16)
    let BS = 16, BW = AW / BS, BH = AH / BS
    let bx = Double(SW) / Double(BW), by = Double(SH) / Double(BH)
    let k4 = Double(SW) / 3840   // 规则里的像素数按 4K 定的，换算到这条录屏

    // ---------- 读帧：每 0.1 秒一帧，算硬变化块、追鼠标 ----------
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first else { throw UsageError("这个文件里没有画面：\(path)") }
    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(out)
    reader.startReading()

    // 鼠标模板：几种大小，Windows 白箭头和 Mac 黑箭头各一套；锁定后只用找到的那一种
    let templates = [1.0, 0.75, 0.5].flatMap { s in [false, true].map { CursorTemplate(scale: s, invert: $0) } }
    var locked: Int?
    var lockVotes = [Int](repeating: 0, count: templates.count)

    var masks: [[Bool]] = []
    var cursor: [(Int, Int)?] = []
    var prevA: Gray?, prevSmall: Gray?
    var last: (Int, Int)?
    // 录屏常常画面不动就不记新帧（帧率不固定）：隔了多久没有新画面，就按没变化补上这么多格，时间才对得上。
    let upright = Upright(track)
    var nextSlot = 0, lastPts = 0.0
    while let sb = out.copyNextSampleBuffer() {
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
        lastPts = max(lastPts, pts)
        let slot = max(0, Int(((pts + 1e-3) * AF + 1e-3).rounded(.down)))
        if slot < nextSlot { continue }
        nextSlot = slot + 1
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
        while !masks.isEmpty && masks.count < slot {
            masks.append([Bool](repeating: false, count: BW * BH))
            cursor.append(cursor[cursor.count - 1])
        }
        let g = upright.apply(toGray(pb))
        let a = scaled(g, AW, AH)
        // 硬变化块：颜色差 100 以上的像素，一块里有 6 个以上
        var m = [Bool](repeating: false, count: BW * BH)
        if let p = prevA {
            for byi in 0..<BH {
                for bxi in 0..<BW {
                    var c = 0
                    for y in byi * BS..<(byi + 1) * BS {
                        let row = y * AW
                        for x in bxi * BS..<(bxi + 1) * BS where abs(Int(a.px[row + x]) - Int(p.px[row + x])) > 100 { c += 1 }
                    }
                    m[byi * BW + bxi] = c >= 6
                }
            }
        }
        masks.append(m)
        prevA = a

        // 鼠标：在有变化的地方（缩小 4 倍比，变化 18 以上）和上次位置附近找
        let small = scaled(g, SW / 4, SH / 4)
        var found: (Int, Int, Double)?
        if let ps = prevSmall {
            var cands: [(Int, Int, Int, Int)] = []
            if let l = last { cands.append((l.0 - Int(200 * k4), l.1 - Int(200 * k4), l.0 + Int(200 * k4), l.1 + Int(200 * k4))) }
            var groups: [Int: (Int, Int, Int, Int)] = [:]
            let cw = small.w / 8, chh = small.h / 8
            for cy in 0..<chh {
                for cx in 0..<cw {
                    var changed = false
                    outer: for y in cy * 8..<(cy + 1) * 8 {
                        for x in cx * 8..<(cx + 1) * 8 where abs(Int(small[x, y]) - Int(ps[x, y])) > 18 { changed = true; break outer }
                    }
                    guard changed else { continue }
                    let key = (cy / 10) * 1000 + cx / 10
                    let b = (cx * 32, cy * 32, (cx + 1) * 32, (cy + 1) * 32)
                    if let o = groups[key] { groups[key] = (min(o.0, b.0), min(o.1, b.1), max(o.2, b.2), max(o.3, b.3)) } else { groups[key] = b }
                }
            }
            // 一下变化太多（整屏切换）就只看上次位置附近
            if groups.count < 40 { cands += groups.values }
            let use = locked.map { [$0] } ?? Array(templates.indices)
            for b in cands {
                for ti in use {
                    if let r = findCursor(g, box: b, tpl: templates[ti]), r.2 > (found?.2 ?? 0) {
                        found = r
                        if locked == nil { lockVotes[ti] += 1; if lockVotes[ti] >= 3 { locked = ti } }
                    }
                }
            }
        }
        prevSmall = small
        if let f = found { last = (f.0, f.1) }
        cursor.append(found.map { ($0.0, $0.1) })
        progress(min(0.99, pts / max(0.1, DUR)))
    }
    try checkComplete(reader, readTo: lastPts, of: DUR)
    // 末尾一直没有新画面，也补到整段那么长
    while !masks.isEmpty && Double(masks.count + 1) / AF < DUR {
        masks.append([Bool](repeating: false, count: BW * BH))
        cursor.append(cursor[cursor.count - 1])
    }
    let N = masks.count
    guard N > 2 else { throw UsageError("录屏太短了") }

    // 一直在闪的块（每 5 秒一段，超过一半的段里都在变）当背景动画排除
    let CHN = Int(5 * AF)
    var chunkHits = [Int](repeating: 0, count: BW * BH)
    var nChunks = 0
    for s in stride(from: 0, to: N, by: CHN) {
        nChunks += 1
        var any = [Bool](repeating: false, count: BW * BH)
        for f in s..<min(N, s + CHN) { for i in 0..<(BW * BH) where masks[f][i] { any[i] = true } }
        for i in 0..<(BW * BH) where any[i] { chunkHits[i] += 1 }
    }
    var flicker = (0..<(BW * BH)).map { Double(chunkHits[$0]) / Double(nChunks) > 0.5 }
    flicker = dilate(flicker, BW, BH, 1)
    for f in 0..<N { for i in 0..<(BW * BH) where flicker[i] { masks[f][i] = false } }
    var log = ["原片 \(SW)x\(SH) \(String(format: "%.1f", DUR)) 秒，排除一直在闪的块 \(flicker.filter { $0 }.count) 个，找到鼠标 \(cursor.compactMap { $0 }.count)/\(N) 帧"]

    // 只留“动了”的鼠标位置
    var moved: [(Int, Int)?] = []
    var lastP: (Int, Int)?
    for p in cursor {
        if let p = p, lastP == nil || abs(p.0 - lastP!.0) + abs(p.1 - lastP!.1) > Int(max(4, 10 * k4)) { moved.append(p) } else { moved.append(nil) }
        if let p = p { lastP = p }
    }

    // 每一帧看哪里：鼠标刚动过看鼠标周围；不然看大面积硬变化
    let HALF = Int(0.75 * AF)
    let CUR_W = 900 * k4, CUR_H = 520 * k4
    let BIG_W = 40.0
    var focus: [Box?] = []
    for i in 0..<N {
        let lo = max(0, i - HALF), hi = min(N, i + HALF + 1)
        let pts = (lo..<hi).compactMap { moved[$0] }
        if !pts.isEmpty {
            focus.append(Box(Double(pts.map { $0.0 }.min()!) - CUR_W / 2, Double(pts.map { $0.1 }.min()!) - CUR_H / 2,
                             Double(pts.map { $0.0 }.max()!) + CUR_W / 2, Double(pts.map { $0.1 }.max()!) + CUR_H / 2))
            continue
        }
        var heat = [Double](repeating: 0, count: BW * BH)
        for f in lo..<hi { for j in 0..<(BW * BH) where masks[f][j] { heat[j] += 1 } }
        if let c = components(heat, BW, BH).first, c.w >= BIG_W {
            focus.append(Box(Double(c.x0) * bx, Double(c.y0) * by, Double(c.x1 + 1) * bx, Double(c.y1 + 1) * by))
        } else {
            focus.append(nil)
        }
    }

    // ---------- 排镜头 ----------
    let shooter = Shooter(SW: Double(SW), SH: Double(SH))
    for i in 0..<N {
        if let b = focus[i], shooter.wide(b) {
            var j = i
            while j < N, let b2 = focus[j], shooter.wide(b2) { j += 1 }
            if Double(j - i) / AF < 1.5 { for k in i..<j { focus[k] = nil } }
        }
    }
    var segs: [(s0: Int, s1: Int, u: Box?)] = []
    for (i, b) in focus.enumerated() {
        guard let b = b else { continue }
        if shooter.wide(b) {
            if let l = segs.last, l.u == nil { segs[segs.count - 1].s1 = i } else { segs.append((i, i, nil)) }
            continue
        }
        if let l = segs.last, let lu = l.u {
            let un = lu.union(b)
            if shooter.zoom(shooter.view(un)) >= 1.6 || shooter.view(un) == shooter.view(lu) {
                segs[segs.count - 1].s1 = i
                segs[segs.count - 1].u = un
                continue
            }
        }
        segs.append((i, i, b))
    }
    var k = 0
    while k < segs.count {
        let s = segs[k]
        if Double(s.s1 - s.s0) / AF < 1.5 && segs.count > 1 {
            if k > 0, let pu = segs[k - 1].u, let u = s.u, !shooter.wide(pu.union(u)) {
                segs[k - 1].s1 = s.s1
                segs[k - 1].u = pu.union(u)
            }
            segs.remove(at: k)
            continue
        }
        k += 1
    }
    var shots: [(Int, Box, Box?)] = [(0, shooter.full, nil)]   // (起始帧, 视野, 操作范围)
    var prevEnd: Int?
    for s in segs {
        let v = s.u.map { shooter.view($0) } ?? shooter.full
        let early = prevEnd.map { min(s.s0, $0) } ?? s.s0
        let start = max(early, shots.last!.0 + Int(1.5 * AF))
        prevEnd = s.s1
        if v != shots.last!.1 && v.iou(shots.last!.1) < 0.7 { shots.append((start, v, s.u)) }
    }
    let endAt = N - Int(2 * AF)
    if shots.last!.1 != shooter.full && endAt > shots.last!.0 + Int(1.5 * AF) { shots.append((endAt, shooter.full, nil)) }

    // ---------- 定快进 ----------
    var speed = [Double](repeating: 1, count: N)
    var i = 0
    while i < N {
        if focus[i] == nil {
            var j = i
            while j < N && focus[j] == nil { j += 1 }
            if Double(j - i) / AF > 1.5 { for q in (i + Int(0.5 * AF))..<max(i + Int(0.5 * AF), j - Int(0.3 * AF)) { speed[q] = 4 } }
            i = j
        } else { i += 1 }
    }
    let bounds = shots.map { $0.0 } + [N]
    for (k, s) in shots.enumerated() where Double(bounds[k + 1] - s.0) / AF > 6 && s.1 != shooter.full {
        for q in (s.0 + Int(3 * AF))..<max(s.0 + Int(3 * AF), bounds[k + 1] - Int(AF)) { speed[q] = max(speed[q], 3) }
    }
    let sk = Int(0.3 * AF)
    let padded = Array(repeating: speed.first!, count: sk) + speed + Array(repeating: speed.last!, count: sk)
    speed = (0..<N).map { j in padded[j..<(j + 2 * sk + 1)].reduce(0, +) / Double(2 * sk + 1) }

    // 成片每一帧对应原片第几秒（30 帧/秒）
    let OFPS = 30
    var timeMap: [Double] = []
    var t = 0.0
    while t < DUR - 1 / max(1, info.fps) {
        timeMap.append(t)
        t += speed[min(Int(t * AF), N - 1)] / Double(OFPS)
    }
    let outDur = Double(timeMap.count) / Double(OFPS)
    func outTime(_ srcFrame: Int) -> Double {
        let st = Double(srcFrame) / AF
        return Double(timeMap.firstIndex { $0 >= st } ?? timeMap.count) / Double(OFPS)
    }

    // 成片里停不到 1.2 秒的镜头跳过（首尾除外）；最后回整屏要留足时间
    var keep: [(Double, Box, Box?)] = shots.map { (outTime($0.0), $0.1, $0.2) }
    keep = keep.enumerated().filter { j, s in j == 0 || j == keep.count - 1 || keep[j + 1].0 - s.0 >= 1.2 }.map { $0.1 }
    if let l = keep.last, l.0 > outDur - 2.3 { keep[keep.count - 1].0 = max(0, outDur - 2.3) }
    var plFocus: [Plan.Focus] = []
    // 最后回整屏交给运镜自己收尾，这里不算镜头
    if keep.count > 1, keep.last!.1 == shooter.full { keep.removeLast() }
    for (j, s) in keep.enumerated() where j > 0 {
        let v = s.1
        let u = (v.x0 + v.w / 2) / Double(SW), vv = (v.y0 + v.h / 2) / Double(SH)
        let box = s.2.map { b -> [Double] in
            let x0 = max(0, b.x0) / Double(SW), y0 = max(0, b.y0) / Double(SH)
            return [x0, y0, min(1, b.x1 / Double(SW)) - x0, min(1, b.y1 / Double(SH)) - y0].map { ($0 * 1000).rounded() / 1000 }
        }
        plFocus.append(Plan.Focus(t: (s.0 * 100).rounded() / 100, u: (u * 1000).rounded() / 1000, v: (vv * 1000).rounded() / 1000,
                                  zoom: ((Double(SW) / v.w) * 100).rounded() / 100, box: box))
    }

    // 点击：鼠标停住，0.3 秒内它旁边的界面变了
    var clicks: [Plan.Click] = []
    var lastClick = -100
    for f in 1..<(N - 3) {
        guard let p = cursor[f], moved[f] == nil, moved[f - 1] != nil else { continue }
        let cbx = Int(Double(p.0) / bx), cby = Int(Double(p.1) / by), r = 6
        var changed = 0
        for q in (f + 1)...(f + 3) {
            for yy in max(0, cby - r)..<min(BH, cby + r) { for xx in max(0, cbx - r)..<min(BW, cbx + r) where masks[q][yy * BW + xx] { changed += 1 } }
        }
        if changed >= 4 && f - lastClick > Int(AF) {
            lastClick = f
            clicks.append(Plan.Click(t: (outTime(f) * 1000).rounded() / 1000, u: (Double(p.0) / Double(SW) * 1000).rounded() / 1000,
                                     v: (Double(p.1) / Double(SH) * 1000).rounded() / 1000))
        }
    }
    log.append("镜头 \(plFocus.count) 个，点击 \(clicks.count) 处，成片 \(String(format: "%.1f", outDur)) 秒")
    progress(1)
    let plan = Plan(source: path, kind: "video", width: SW, height: SH, duration: outDur, fps: OFPS,
                    timeMap: timeMap.map { ($0 * 1000).rounded() / 1000 }, focus: plFocus, clicks: clicks,
                    style: "侧滑", amp: "轻", curve: "自动", look: "深色")
    return VideoPlan(plan: plan, log: log)
}

// MARK: 小工具

struct Box: Equatable {
    var x0, y0, x1, y1: Double
    init(_ a: Double, _ b: Double, _ c: Double, _ d: Double) { x0 = a; y0 = b; x1 = c; y1 = d }
    var w: Double { x1 - x0 }
    var h: Double { y1 - y0 }
    func union(_ o: Box) -> Box { Box(min(x0, o.x0), min(y0, o.y0), max(x1, o.x1), max(y1, o.y1)) }
    func iou(_ o: Box) -> Double {
        let iw = min(x1, o.x1) - max(x0, o.x0), ih = min(y1, o.y1) - max(y0, o.y0)
        if iw <= 0 || ih <= 0 { return 0 }
        return iw * ih / (w * h + o.w * o.h - iw * ih)
    }
}

/// 视野：操作范围加边距，按画面比例，最多放大 2.25 倍；太宽就全屏。视野用 Box(x0, y0, x0+w, y0+h)。
struct Shooter {
    let SW: Double, SH: Double
    var full: Box { Box(0, 0, SW, SH) }
    func view(_ b: Box) -> Box {
        let aspect = SW / SH, minVW = SW / 2.25
        let x0 = b.x0 - b.w * 0.12 - 40, x1 = b.x1 + b.w * 0.12 + 40, y0 = b.y0 - b.h * 0.12 - 40, y1 = b.y1 + b.h * 0.12 + 40
        let vw = max(x1 - x0, (y1 - y0) * aspect, minVW)
        if vw > SW * 0.78 { return full }
        let vh = vw / aspect
        let vx = min(max((x0 + x1) / 2 - vw / 2, 0), SW - vw), vy = min(max((y0 + y1) / 2 - vh / 2, 0), SH - vh)
        return Box(vx, vy, vx + vw, vy + vh)
    }
    func zoom(_ v: Box) -> Double { SW / v.w }
    func wide(_ b: Box) -> Bool { let v = view(b); return v == full || zoom(v) < 1.2 }
}

func dilate(_ m: [Bool], _ w: Int, _ h: Int, _ r: Int) -> [Bool] {
    var o = m
    for y in 0..<h {
        for x in 0..<w where m[y * w + x] {
            for dy in -r...r { for dx in -r...r {
                let nx = x + dx, ny = y + dy
                if nx >= 0 && nx < w && ny >= 0 && ny < h { o[ny * w + nx] = true }
            } }
        }
    }
    return o
}

/// heat 上的连通团（先膨胀 2 块再连），按权重从大到小；框只框真正变过的块。
func components(_ heat: [Double], _ w: Int, _ h: Int) -> [(w: Double, x0: Int, y0: Int, x1: Int, y1: Int)] {
    let on = dilate(heat.map { $0 > 0 }, w, h, 2)
    var seen = [Bool](repeating: false, count: w * h)
    var res: [(w: Double, x0: Int, y0: Int, x1: Int, y1: Int)] = []
    for s in 0..<(w * h) where on[s] && !seen[s] {
        var stack = [s], real: [Int] = []
        seen[s] = true
        var wsum = 0.0
        while let c = stack.popLast() {
            if heat[c] > 0 { real.append(c); wsum += heat[c] }
            let cx = c % w, cy = c / w
            for (nx, ny) in [(cx + 1, cy), (cx - 1, cy), (cx, cy + 1), (cx, cy - 1)] where nx >= 0 && nx < w && ny >= 0 && ny < h {
                let n = ny * w + nx
                if on[n] && !seen[n] { seen[n] = true; stack.append(n) }
            }
        }
        guard !real.isEmpty else { continue }
        let xs = real.map { $0 % w }, ys = real.map { $0 / w }
        res.append((wsum, xs.min()!, ys.min()!, xs.max()!, ys.max()!))
    }
    return res.sorted { $0.w > $1.w }
}
