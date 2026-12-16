import CoreGraphics
import Foundation

/// 把图缩成 w 宽的灰度图（0～255）。
func grayPixels(_ img: CGImage, width w: Int) -> (px: [Float], w: Int, h: Int) {
    let h = max(1, Int((Double(img.height) * Double(w) / Double(img.width)).rounded()))
    var buf = [UInt8](repeating: 0, count: w * h)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (buf.map { Float($0) }, w, h)
}

/// 截图里字、图标挤在一起的块：按 12 像素一格算边缘密度，密的格子连成块，取最大的几块，从上到下、从左到右排。
/// 窗口细边框那种格子密度低，不会把整屏连成一块。全是规则，不用 AI。
func findBlocks(_ img: CGImage, most: Int = 3, zmax: Double = 1.8) -> [Plan.Focus] {
    let (g, sw, sh) = grayPixels(img, width: 480)
    // 边缘：左右、上下相邻像素差
    var mask = [Float](repeating: 0, count: sw * sh)
    for y in 0..<sh {
        for x in 0..<sw {
            let i = y * sw + x
            let dx = x > 0 ? abs(g[i] - g[i - 1]) : 0
            let dy = y > 0 ? abs(g[i] - g[i - sw]) : 0
            mask[i] = dx + dy > 40 ? 1 : 0
        }
    }
    let C = 12, gw = sw / C, gh = sh / C
    var dens = [Float](repeating: 0, count: gw * gh)
    for gy in 0..<gh {
        for gx in 0..<gw {
            var s: Float = 0
            for y in gy * C..<(gy + 1) * C { for x in gx * C..<(gx + 1) * C { s += mask[y * sw + x] } }
            dens[gy * gw + gx] = s / Float(C * C)
        }
    }
    // 连通块
    var label = [Int](repeating: 0, count: gw * gh)
    var boxes: [(score: Double, x0: Int, y0: Int, w: Int, h: Int)] = []
    var cur = 0
    for start in 0..<(gw * gh) where dens[start] > 0.2 && label[start] == 0 {
        cur += 1
        var stack = [start], cells: [Int] = []
        label[start] = cur
        while let c = stack.popLast() {
            cells.append(c)
            let cx = c % gw, cy = c / gw
            for (nx, ny) in [(cx + 1, cy), (cx - 1, cy), (cx, cy + 1), (cx, cy - 1)] where nx >= 0 && nx < gw && ny >= 0 && ny < gh {
                let n = ny * gw + nx
                if dens[n] > 0.2 && label[n] == 0 { label[n] = cur; stack.append(n) }
            }
        }
        let xs = cells.map { $0 % gw }, ys = cells.map { $0 / gw }
        let x0 = xs.min()! * C, y0 = ys.min()! * C
        let bw = (xs.max()! - xs.min()! + 1) * C, bh = (ys.max()! - ys.min()! + 1) * C
        let d = cells.reduce(0.0) { $0 + Double(dens[$1]) } / Double(cells.count)
        if cells.count >= 4 && Double(bw * bh) < Double(sw * sh) * 0.45 {
            boxes.append((Double(cells.count) * d, x0, y0, bw, bh))
        }
    }
    boxes.sort { $0.score > $1.score }
    var picks: [(score: Double, x0: Int, y0: Int, w: Int, h: Int)] = []
    for b in boxes {
        if b.score < boxes[0].score * 0.05 { break }   // 比最大的块弱太多的不看
        let far = picks.allSatisfy { p in
            abs(Double(b.x0) + Double(b.w) / 2 - Double(p.x0) - Double(p.w) / 2) > Double(sw) * 0.2
                || abs(Double(b.y0) + Double(b.h) / 2 - Double(p.y0) - Double(p.h) / 2) > Double(sh) * 0.2
        }
        if far { picks.append(b) }
        if picks.count == most { break }
    }
    picks.sort { a, b in
        let ra = ((Double(a.y0) + Double(a.h) / 2) / Double(sh) * 3).rounded(), rb = ((Double(b.y0) + Double(b.h) / 2) / Double(sh) * 3).rounded()
        return ra != rb ? ra < rb : a.x0 < b.x0
    }
    return picks.map { b in
        let u = (Double(b.x0) + Double(b.w) / 2) / Double(sw), v = (Double(b.y0) + Double(b.h) / 2) / Double(sh)
        let z = min(zmax, 1 / max(Double(b.w) / Double(sw) * 1.35, Double(b.h) / Double(sh) * 1.35, 1 / zmax))
        let box = [Double(b.x0) / Double(sw), Double(b.y0) / Double(sh), Double(b.w) / Double(sw), Double(b.h) / Double(sh)].map { ($0 * 1000).rounded() / 1000 }
        return Plan.Focus(t: 0, u: (u * 1000).rounded() / 1000, v: (v * 1000).rounded() / 1000, zoom: (max(1.15, z) * 1000).rounded() / 1000, box: box)
    }
}
