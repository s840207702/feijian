import Foundation

// 镜头怎么动：每个样式把“看哪几处、什么时候看”变成一串关键镜头，关键镜头之间按曲线过去。

func clamp(_ x: Double, _ a: Double = 0, _ b: Double = 1) -> Double { max(a, min(b, x)) }
func lerp(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }
/// 两头都慢的平滑（五次）。
func smooth(_ x: Double) -> Double {
    let x = clamp(x)
    return x * x * x * (x * (6 * x - 15) + 10)
}

/// 动作曲线：p 从 0 到 1，返回走了多少（弹性会冲过 1 再回来）。
func curveValue(_ name: String, _ p: Double) -> Double {
    if p <= 0 { return 0 }
    if p >= 1 { return 1 }
    switch name {
    case "out": return (1 - pow(2, -9 * p)) / (1 - pow(2, -9))
    case "spring": return 1 - exp(-5.2 * p) * cos(9.5 * p) * (1 - p * 0.15)
    case "linear": return p
    default: return smooth(p)
    }
}

/// 一个镜头：看画面上 (u, v) 这一点，推近 Z 倍，从左右 yaw、上下 pitch 的方向看（弧度）。
struct View {
    var u = 0.5, v = 0.5, Z = 1.0, yaw = 0.0, pitch = 0.0, roll = 0.0
}

/// 关键镜头。curve 是从上一个关键镜头过来用的曲线："move" 用用户选的曲线，"drift" 匀速慢移。
struct Key {
    var t: Double
    var view: View
    var curve: String
}

/// 幅度三档：转多少角度、最近推多近。
struct Amp {
    let tilt: Double
    let push: Double
    let zmax: Double
    init(_ level: Int) {
        tilt = [0.55, 1.0, 1.7][level]
        push = [0.65, 1.0, 1.35][level]
        zmax = [1.45, 1.8, 2.4][level]
    }
    func z(_ raw: Double) -> Double { min(zmax, 1 + max(0, raw - 1) * push) }
}

/// 整段的镜头路径，另外记下每一处“重点”在哪段时间亮着（聚光、放大镜、分层浮起要用）。
struct Motion {
    var keys: [Key] = []
    /// 第 k 处重点从什么时候到什么时候是“当前”。
    var spans: [(Double, Double)] = []
    var userCurve = "soft"

    func view(at t: Double) -> View {
        guard let first = keys.first else { return View() }
        if t <= first.t { return first.view }
        for j in 1..<keys.count where t < keys[j].t {
            let a = keys[j - 1], b = keys[j]
            let raw = (t - a.t) / max(1e-6, b.t - a.t)
            let name = b.curve == "move" ? userCurve : b.curve == "drift" ? "linear" : b.curve
            let p = curveValue(name, raw)
            var v = View()
            v.u = lerp(a.view.u, b.view.u, p)
            v.v = lerp(a.view.v, b.view.v, p)
            v.Z = exp(lerp(log(a.view.Z), log(b.view.Z), p))
            v.yaw = lerp(a.view.yaw, b.view.yaw, p)
            v.pitch = lerp(a.view.pitch, b.view.pitch, p)
            v.roll = lerp(a.view.roll, b.view.roll, p)
            return v
        }
        return keys[keys.count - 1].view
    }

    /// 第 k 处重点此刻“亮”多少（0～1，进出各 0.6 秒渐变）。
    func active(_ k: Int, _ t: Double, fade: Double = 0.6) -> Double {
        guard k < spans.count else { return 0 }
        let (a, b) = spans[k]
        return smooth((t - a) / fade) * (1 - smooth((t - (b - fade)) / fade))
    }
}

/// 按样式排镜头。focus 已按时间排好；第一处之前、最后一处之后都是整屏。
func buildMotion(style: String, amp: Amp, curve: String, focus: [Plan.Focus], duration: Double) -> Motion {
    var m = Motion()
    m.userCurve = curve
    let T = duration
    let move = 1.1          // 一次推移用多久
    let lead = 0.35         // 提前一点起步，到位时动作刚好发生
    let back = min(1.8, T * 0.25)  // 收尾退回整屏用多久

    // 每处重点的时间段：从它开始到下一处开始（最后一处到收尾前）
    var spans: [(Double, Double)] = []
    for (k, f) in focus.enumerated() {
        let end = k + 1 < focus.count ? focus[k + 1].t : T - back
        spans.append((f.t, max(f.t + 0.5, end)))
    }
    m.spans = spans

    let full = View()
    let A = amp.tilt
    func at(_ f: Plan.Focus, yaw: Double = 0, pitch: Double = 0, zk: Double = 1) -> View {
        View(u: f.u, v: f.v, Z: max(1, amp.z(f.zoom) * zk), yaw: yaw, pitch: pitch)
    }
    /// 通用：开头整屏 → 依次推到每处（中间慢慢再推近 3%）→ 收尾退回。
    func walk(start: View, angle: (Int) -> (Double, Double), zk: Double = 1, moveTime: Double = move, curveName: String = "move", endView: View? = nil, startAt: Double = 0) {
        var keys = [Key(t: startAt, view: start, curve: "drift")]
        var last = start
        for (k, f) in focus.enumerated() {
            let (yaw, pitch) = angle(k)
            let t0 = max(keys.last!.t + 0.05, f.t - lead)
            var v = at(f, yaw: yaw, pitch: pitch, zk: zk)
            keys.append(Key(t: t0, view: last, curve: "drift"))
            keys.append(Key(t: t0 + moveTime, view: v, curve: curveName))
            v.Z *= 1.03
            last = v
        }
        let tEnd = T - back
        keys.append(Key(t: max(keys.last!.t + 0.05, tEnd), view: last, curve: "drift"))
        keys.append(Key(t: T, view: endView ?? full, curve: curveName))
        m.keys = keys
    }

    switch style {
    case "push":
        walk(start: full, angle: { _ in (0, 0) })
    case "slide":
        walk(start: full, angle: { k in ((k % 2 == 0 ? 1 : -1) * 0.38 * A, 0.12 * A) }, endView: View(Z: 0.97, yaw: 0.08 * A, pitch: 0.03 * A))
    case "rise":
        // 开场画面平躺，镜头落下来，画面立起；之后像侧滑但角度小
        let lying = View(Z: 0.8, pitch: 1.2)
        var keys = [Key(t: 0, view: lying, curve: "drift"), Key(t: 0.25, view: lying, curve: "drift"),
                    Key(t: 2.3, view: View(Z: 0.98, pitch: 0.1 * A), curve: "move")]
        walk(start: View(Z: 0.98, pitch: 0.1 * A), angle: { k in ((k % 2 == 0 ? 1 : -1) * 0.18 * A, 0.08 * A) }, startAt: 2.3)
        keys.append(contentsOf: m.keys.dropFirst())
        m.keys = keys
    case "float":
        // 推得浅，角度在 update 里一直轻轻摆
        walk(start: View(Z: 0.95), angle: { _ in (0, 0) }, zk: 0.75, moveTime: 1.8, endView: View(Z: 0.95))
    case "reveal":
        // 开场贴近第一处，慢慢退开转成斜角；之后像侧滑
        if let f0 = focus.first {
            let close = View(u: f0.u, v: f0.v, Z: max(2.6, amp.z(f0.zoom) * 1.8), yaw: 0.04, pitch: 0.02)
            let wide = View(Z: 0.88, yaw: 0.5 * A, pitch: 0.2 * A, roll: 0.02)
            var keys = [Key(t: 0, view: close, curve: "drift"), Key(t: 0.5, view: close, curve: "drift"),
                        Key(t: min(4.0, T * 0.6), view: wide, curve: "out")]
            let rest = focus.dropFirst().filter { $0.t > keys.last!.t + 0.5 }
            var last = wide
            for (k, f) in rest.enumerated() {
                let t0 = f.t - lead
                keys.append(Key(t: t0, view: last, curve: "drift"))
                var v = at(f, yaw: (k % 2 == 0 ? -1 : 1) * 0.3 * A, pitch: 0.1 * A)
                keys.append(Key(t: t0 + move, view: v, curve: "move"))
                v.Z *= 1.03
                last = v
            }
            keys.append(Key(t: T, view: last.Z > 1.05 ? wide : last, curve: rest.isEmpty ? "drift" : "move"))
            m.keys = keys
        } else {
            m.keys = [Key(t: 0, view: View(Z: 1.6), curve: "drift"), Key(t: T, view: View(Z: 0.9, yaw: 0.5 * A, pitch: 0.2 * A), curve: "out")]
        }
    case "spot":
        // 推得浅，重点靠压暗和浮起
        walk(start: View(Z: 0.96, yaw: 0.1 * A, pitch: 0.05 * A), angle: { k in ((k % 2 == 0 ? 1 : -1) * 0.13 * A, 0.06 * A) }, zk: 0.72,
             endView: View(Z: 0.96, yaw: -0.08 * A, pitch: 0.05 * A))
    case "magnify", "explode":
        // 镜头几乎不动，慢慢摆；重点那块自己飞出来或浮起来
        let a = style == "explode" ? View(Z: 0.92, yaw: 0.62 * A, pitch: 0.3 * A) : View(Z: 0.93, yaw: 0.16 * A, pitch: 0.06 * A)
        let b = style == "explode" ? View(Z: 1.0, yaw: 0.42 * A, pitch: 0.24 * A) : View(Z: 0.96, yaw: -0.08 * A, pitch: 0.05 * A)
        m.keys = [Key(t: 0, view: a, curve: "drift"), Key(t: T, view: b, curve: "soft")]
    case "whip":
        // 停住看一处，0.35 秒甩到下一处
        walk(start: View(Z: 0.95, yaw: 0.4 * A, pitch: 0.14 * A), angle: { k in ((k % 2 == 0 ? 1 : -1) * 0.31 * A, 0.1 * A) }, zk: 1.1, moveTime: 0.35, curveName: "soft",
             endView: View(Z: 0.97, yaw: 0.38 * A, pitch: 0.14 * A))
    case "jump":
        // 到点硬切一个角度，每个镜头里慢慢推 6%
        var keys: [Key] = []
        var views = [View(Z: 0.95, yaw: 0.32 * A, pitch: 0.08 * A)]
        var times = [0.0]
        for (k, f) in focus.enumerated() {
            let ang: [(Double, Double)] = [(-0.18, 0.05), (0.24, 0.1), (0.05, 0.02), (-0.28, 0.08)]
            let (y, p) = ang[k % ang.count]
            views.append(at(f, yaw: y * A, pitch: p * A, zk: 1.1))
            times.append(max(times.last! + 0.6, f.t))
        }
        views.append(View(Z: 0.9, yaw: -0.3 * A, pitch: 0.1 * A))
        times.append(max(times.last! + 0.6, T - back))
        for (k, v) in views.enumerated() {
            let t0 = times[k], t1 = k + 1 < times.count ? times[k + 1] : T
            keys.append(Key(t: t0 + (k == 0 ? 0 : 0.001), view: v, curve: "drift"))
            var v2 = v
            v2.Z *= 1.06
            keys.append(Key(t: t1, view: v2, curve: "drift"))
        }
        m.keys = keys
    default:
        walk(start: full, angle: { _ in (0, 0) })
    }
    // 关键镜头时间必须递增
    var fixed: [Key] = []
    for k in m.keys {
        if let l = fixed.last, k.t <= l.t { var k2 = k; k2.t = l.t + 0.001; fixed.append(k2) } else { fixed.append(k) }
    }
    m.keys = fixed
    return m
}

/// 截图没有时间：几处重点平均排开。
func spreadFocus(_ blocks: [Plan.Focus], duration: Double) -> [Plan.Focus] {
    guard !blocks.isEmpty else { return [] }
    let slot = (duration - 3.2) / Double(blocks.count)
    return blocks.enumerated().map { k, f in
        var g = f
        g.t = 1.4 + Double(k) * slot
        return g
    }
}
