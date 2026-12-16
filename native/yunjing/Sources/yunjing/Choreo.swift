import Foundation

// 每一刻的“动作”：镜头看哪、画面板浮多少、每块重点浮起多高、放多大、压暗多少。
// 出片的 3D 摄影棚和软件里的取景器都照这一份摆，所以取景器里看到的走法和成片一样。

/// 一块重点（聚光、放大镜、分层浮起才有）此刻的样子。lift 是离画面浮起多高（和板宽 2.0 同一单位），
/// scale 放大多少倍，pull 往画面中心挪了几成，dim 别处压暗多少（只有聚光）。
struct LayerState {
    var lift = 0.0, scale = 1.0, pull = 0.0, dim = 0.0
}

struct Moment {
    var view: View
    /// 画面板上下浮（悬浮），和板宽 2.0 同一单位。
    var bob = 0.0
    /// 和 plan.focus 一一对应；没有 box 的、不用浮起的样式都是默认值。
    var layers: [LayerState]
    /// 这一刻镜头该对焦在哪一块重点上（放大镜飞出来的那块）；nil 就对焦在镜头看的那点。
    var focusLayer: Int?
}

struct Choreo {
    let plan: Plan
    let motion: Motion
    let style: String
    let amp: Amp

    init(plan: Plan, motion: Motion) {
        self.plan = plan
        self.motion = motion
        style = styleNames[plan.style] ?? "slide"
        amp = Amp(ampNames[plan.amp] ?? 0)
    }

    /// 这几种样式要把重点剪成单独的板。
    var usesLayers: Bool { ["spot", "magnify", "explode"].contains(style) }

    func at(_ t: Double) -> Moment {
        let A = amp.tilt
        let T = plan.duration
        var w = motion.view(at: t)
        var bob = 0.0
        if style == "float" {
            // 一直轻轻摆，画面本身也上下浮
            let on = smooth(t / 1.2) * (1 - smooth((t - (T - 1.4)) / 1.2))
            w.yaw += on * 0.21 * A * sin(t / 7 * 2 * .pi)
            w.pitch += on * 0.13 * A * (0.7 + 0.4 * sin(t / 9 * 2 * .pi + 1))
            bob = on * 0.012 * sin(t / 5 * 2 * .pi)
        }
        var layers = [LayerState](repeating: LayerState(), count: plan.focus.count)
        var focusLayer: Int?
        if usesLayers {
            for (k, f) in plan.focus.enumerated() {
                guard let b = f.box, b.count == 4 else { continue }
                switch style {
                case "explode":
                    let on = motion.active(k, t, fade: 0.9)
                    layers[k].lift = curveValue("spring", on) * (0.16 + 0.06 * Double(k % 2)) * A
                case "spot":
                    let on = motion.active(k, t)
                    layers[k].lift = 0.06 * curveValue("out", on)
                    layers[k].dim = 0.85 * on
                case "magnify":
                    let (a, e) = motion.spans[k]
                    let p = curveValue("spring", clamp((t - a) / 0.9)) * (1 - smooth((t - (e - 0.55)) / 0.55))
                    let sc = min(1.9, 0.62 / max(b[2], b[3] * 0.9))
                    layers[k].scale = 1 + (sc - 1) * p
                    layers[k].pull = 0.75 * p
                    layers[k].lift = 0.42 * p
                    if p > 0.05 { focusLayer = k }
                default: break
                }
            }
        }
        return Moment(view: w, bob: bob, layers: layers, focusLayer: focusLayer)
    }
}

/// 软件取景器要的数据：方案（重点、点击、时间对照）加上每一帧的动作。
/// 每帧：[u, v, Z, yaw, pitch, roll, bob]，用浮起的样式时后面跟每块重点的 [lift, scale, pull, dim]。
func previewJSON(plan: Plan, fps: Int) throws -> Data {
    let motion = buildMotion(style: styleNames[plan.style]!, amp: Amp(ampNames[plan.amp]!), curve: curveNames[resolvedCurve(plan)]!,
                             focus: plan.focus, duration: plan.duration)
    let ch = Choreo(plan: plan, motion: motion)
    let n = Int((plan.duration * Double(fps)).rounded())
    func r(_ x: Double) -> Double { (x * 10000).rounded() / 10000 }
    var frames: [[Double]] = []
    frames.reserveCapacity(n)
    for f in 0..<n {
        let m = ch.at(Double(f) / Double(fps))
        var row = [m.view.u, m.view.v, m.view.Z, m.view.yaw, m.view.pitch, m.view.roll, m.bob].map(r)
        if ch.usesLayers { for l in m.layers { row += [l.lift, l.scale, l.pull, l.dim].map(r) } }
        frames.append(row)
    }
    struct Out: Encodable {
        let plan: Plan
        let fps: Int
        let layers: Bool
        let frames: [[Double]]
    }
    let e = JSONEncoder()
    e.outputFormatting = [.withoutEscapingSlashes]
    return try e.encode(Out(plan: plan, fps: fps, layers: ch.usesLayers, frames: frames))
}
