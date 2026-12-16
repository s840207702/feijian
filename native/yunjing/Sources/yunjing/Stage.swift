import AppKit
import CoreImage
import SceneKit

/// 3D 摄影棚：一块画面板（薄板 + 画面），按样式加上浮起的块、压暗罩、点击光圈；每一刻摆好镜头。
final class Stage {
    let scene = SCNScene()
    let camNode = SCNNode()
    let board = SCNNode()
    let plan: Plan
    let motion: Motion
    let choreo: Choreo
    let style: String
    let look: String
    let amp: Amp

    let CW = 2.0
    let CH: Double
    let R = 0.035
    let depth = 0.018
    var front: Double { depth / 2 }
    let mm = 50.0

    private var screens: [SCNMaterial] = []           // 每一帧换画面的材质
    private var layers: [(node: SCNNode, box: [Double], focus: Int)] = []
    private var dims: [SCNNode] = []
    private var layerShadows: [SCNNode] = []
    private var rings: [(node: SCNNode, t: Double)] = []

    init(plan: Plan, motion: Motion) {
        self.plan = plan
        self.motion = motion
        choreo = Choreo(plan: plan, motion: motion)
        style = styleNames[plan.style] ?? "slide"
        look = lookNames[plan.look] ?? "dark"
        amp = Amp(ampNames[plan.amp] ?? 0)
        CH = CW / plan.aspect
        build()
    }

    // MARK: 搭场景

    private func build() {
        let light = look == "light"
        switch look {
        case "clear": scene.background.contents = NSColor.clear
        case "light": scene.background.contents = NSColor(srgbRed: 0.91, green: 0.902, blue: 0.886, alpha: 1)
        default: scene.background.contents = Stage.darkBackdrop()
        }
        scene.lightingEnvironment.contents = Stage.studioEnvironment(light: light)
        scene.lightingEnvironment.intensity = light ? 1.2 : 1.0

        // 主灯：只照亮板身（影子是自己画的软影子，SceneKit 的阴影会把画面整体压暗一点）
        let key = SCNLight()
        key.type = .directional
        key.intensity = light ? 900 : 500
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.position = SCNVector3(-2.2, 4.5, 4.5)
        keyNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(keyNode)

        scene.rootNode.addChildNode(board)
        let body = SCNNode(geometry: roundedSlab(w: CW, h: CH, r: R, d: depth))
        body.castsShadow = false
        board.addChildNode(body)

        let scr = SCNNode(geometry: screenPlane(w: CW - 0.004, h: CH - 0.004, r: R - 0.002))
        scr.categoryBitMask = 2
        scr.position.z = CGFloat(front + 0.0008)
        board.addChildNode(scr)
        // 浅色：地面上一团软影子（自己画的，不用 SceneKit 的阴影：它一开就会把画面整体压暗一点）
        if light {
            let floor = SCNNode(geometry: softShadow(w: CW * 1.1, h: CW * 0.32, r: CW * 0.16, blur: 0.18, alpha: 0.32))
            floor.eulerAngles.x = -.pi / 2
            floor.position = SCNVector3(0.12, -CH / 2 - 0.45, 0.05)
            scene.rootNode.addChildNode(floor)
        }

        // 聚光、放大镜、分层浮起：每处重点剪成一块单独的板
        if ["spot", "magnify", "explode"].contains(style) {
            for (fi, f) in plan.focus.enumerated() {
                guard let b = f.box, b.count == 4 else { continue }
                let lw = b[2] * CW, lh = b[3] * CH
                let g = SCNNode()
                let sl = SCNNode(geometry: roundedSlab(w: lw, h: lh, r: 0.012, d: 0.008))
                g.addChildNode(sl)

                let p = screenPlane(w: lw - 0.002, h: lh - 0.002, r: 0.011)
                p.firstMaterial!.emission.contentsTransform = SCNMatrix4Mult(SCNMatrix4MakeScale(CGFloat(b[2]), CGFloat(b[3]), 1),
                                                                             SCNMatrix4MakeTranslation(CGFloat(b[0]), CGFloat(b[1]), 0))
                let pn = SCNNode(geometry: p)
                pn.categoryBitMask = 2
                pn.position.z = 0.0046
                g.addChildNode(pn)
                g.position = layerHome(b)
                board.addChildNode(g)
                let sh = SCNNode(geometry: softShadow(w: lw, h: lh, r: 0.012, blur: 0.02, alpha: 0.55))
                sh.position = layerHome(b)
                sh.position.z = CGFloat(front + 0.0012)
                sh.opacity = 0
                sh.categoryBitMask = 2
                board.addChildNode(sh)
                layers.append((g, b, fi))
                layerShadows.append(sh)
                if style == "spot" {
                    let d = SCNNode(geometry: dimPlane(box: b))
                    d.position.z = CGFloat(front + 0.0045)
                    d.opacity = 0
                    d.categoryBitMask = 2
                    d.renderingOrder = 10
                    board.addChildNode(d)
                    dims.append(d)
                }
            }
        }

        // 点击光圈
        for c in plan.clicks ?? [] {
            let n = SCNNode(geometry: ringPlane())
            n.position = SCNVector3((c.u - 0.5) * CW, (0.5 - c.v) * CH, front + 0.003)
            n.opacity = 0
            n.categoryBitMask = 2
            n.renderingOrder = 20
            board.addChildNode(n)
            rings.append((n, c.t))
        }

        let cam = SCNCamera()
        cam.projectionDirection = .horizontal
        cam.fieldOfView = CGFloat(2 * atan(18 / mm) * 180 / .pi)
        cam.zNear = 0.01
        cam.zFar = 100
        camNode.camera = cam
        scene.rootNode.addChildNode(camNode)
    }

    private func layerHome(_ b: [Double]) -> SCNVector3 {
        SCNVector3((b[0] + b[2] / 2 - 0.5) * CW, (0.5 - b[1] - b[3] / 2) * CH, front + 0.002)
    }

    /// 换这一帧的画面。
    func setImage(_ img: CGImage) {
        for m in screens { m.emission.contents = img }
    }

    // MARK: 每一刻

    struct Lens {
        var pos: SIMD3<Double>
        var look: SIMD3<Double>
        var focus: Double
        var blur: Double
        var roll: Double
    }

    /// 摆好 t 秒时的场景（浮起的块、压暗、光圈），返回这一刻的镜头。
    func update(_ t: Double) -> Lens {
        let m = choreo.at(t)
        let w = m.view
        if style == "float" { board.position.y = CGFloat(m.bob) }
        var focusOverride: SCNVector3?
        for (k, l) in layers.enumerated() {
            let home = layerHome(l.box)
            let st = m.layers[l.focus]
            l.node.scale = SCNVector3(st.scale, st.scale, 1)
            l.node.position = SCNVector3(Double(home.x) * (1 - st.pull), Double(home.y) * (1 - st.pull), Double(home.z) + st.lift)
            if style == "spot" { dims[k].opacity = CGFloat(st.dim) }
            if m.focusLayer == l.focus { focusOverride = l.node.worldPosition }
        }
        for (k, l) in layers.enumerated() {
            let home = layerHome(l.box)
            let lift = Double(l.node.position.z - home.z)
            let sh = layerShadows[k]
            // 光从左上前方来：影子往右下挪，块越高影子越远、越淡、越大
            sh.position = SCNVector3(Double(l.node.position.x) + lift * 0.22, Double(l.node.position.y) - lift * 0.3, front + 0.0012)
            let grow = 1 + lift * 1.2
            sh.scale = SCNVector3(Double(l.node.scale.x) * grow, Double(l.node.scale.y) * grow, 1)
            sh.opacity = CGFloat(min(1, lift / 0.02) * max(0.25, 1 - lift * 1.5))
        }
        for r in rings {
            let q = (t - r.t) / 0.6
            if q < 0 || q > 1 { r.node.opacity = 0; continue }
            let s = lerp(0.008, 0.07, smooth(q)) * 2
            r.node.scale = SCNVector3(s, s, 1)
            r.node.opacity = CGFloat(0.95 * pow(1 - q, 1.4))
        }

        // 镜头：看画面上 (u, v) 这一点，从 yaw、pitch 的方向，距离按推近倍数
        let P = board.presentation.convertPosition(SCNVector3((w.u - 0.5) * CW, (0.5 - w.v) * CH, front), to: nil)
        let look = SIMD3<Double>(Double(P.x), Double(P.y), Double(P.z))
        var dir = SIMD3<Double>(0, 0, 1)
        // 先绕 X 轴抬头（pitch），再绕 Y 轴转（yaw）
        dir = SIMD3(dir.x, dir.y * cos(-w.pitch) - dir.z * sin(-w.pitch), dir.y * sin(-w.pitch) + dir.z * cos(-w.pitch))
        dir = SIMD3(dir.x * cos(w.yaw) + dir.z * sin(w.yaw), dir.y, -dir.x * sin(w.yaw) + dir.z * cos(w.yaw))
        let FULL = 3.25 * (mm / 50)
        let dist = FULL / w.Z
        let pos = look + dir * dist
        var focus = dist
        if let f = focusOverride { focus = simd_length(pos - SIMD3(Double(f.x), Double(f.y), Double(f.z))) }
        let blurBase = [0.012, 0.022, 0.035][ampNames[plan.amp] ?? 0]
        let blur = style == "push" ? blurBase * 0.3 : blurBase
        return Lens(pos: pos, look: look, focus: focus, blur: blur, roll: w.roll)
    }

    /// 把镜头摆到 lens，再按光圈上的一点 (ax, ay)（-1～1）挪一下：对焦面上的东西不动，前后的就虚了。
    func place(_ lens: Lens, ax: Double, ay: Double) {
        let fwd = simd_normalize(lens.look - lens.pos)
        var right = simd_normalize(simd_cross(fwd, SIMD3(0, 1, 0)))
        if !right.x.isFinite { right = SIMD3(1, 0, 0) }
        let up = simd_cross(right, fwd)
        let target = lens.pos + fwd * lens.focus
        let p = lens.pos + right * (ax * lens.blur) + up * (ay * lens.blur)
        camNode.position = SCNVector3(p.x, p.y, p.z)
        camNode.look(at: SCNVector3(target.x, target.y, target.z), up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
        if lens.roll != 0 { camNode.localRotate(by: SCNQuaternion(0, 0, sin(lens.roll / 2), cos(lens.roll / 2))) }
    }

    // MARK: 形状和材质

    private func roundedSlab(w: Double, h: Double, r: Double, d: Double) -> SCNGeometry {
        let path = NSBezierPath(roundedRect: NSRect(x: -w / 2, y: -h / 2, width: w, height: h), xRadius: r, yRadius: r)
        path.flatness = 0.0005
        let s = SCNShape(path: path, extrusionDepth: d)
        s.chamferRadius = min(0.004, d / 3)
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = look == "light" ? NSColor(white: 0.955, alpha: 1) : NSColor(srgbRed: 0.81, green: 0.82, blue: 0.84, alpha: 1)
        m.metalness.contents = 0.15
        m.roughness.contents = 0.45
        s.materials = [m]
        return s
    }

    private func screenPlane(w: Double, h: Double, r: Double) -> SCNPlane {
        let p = SCNPlane(width: w, height: h)
        p.cornerRadius = r
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = NSColor.black
        m.emission.contents = NSColor.black
        m.emission.mipFilter = .linear
        m.emission.maxAnisotropy = 16
        p.materials = [m]
        screens.append(m)
        return p
    }

    /// 软影子：黑色圆角矩形，边缘按 blur（和 w 同单位）虚掉。
    private func softShadow(w: Double, h: Double, r: Double, blur: Double, alpha: Double) -> SCNPlane {
        let pw = w + blur * 4, ph = h + blur * 4
        let S = 512.0, k = S / max(pw, ph)
        let W = Int(pw * k), H = Int(ph * k)
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: alpha))
        ctx.addPath(CGPath(roundedRect: CGRect(x: blur * 2 * k, y: blur * 2 * k, width: w * k, height: h * k), cornerWidth: r * k, cornerHeight: r * k, transform: nil))
        ctx.fillPath()
        let ci = CIImage(cgImage: ctx.makeImage()!).clampedToExtent().applyingGaussianBlur(sigma: blur * k * 0.6).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        let img = CIContext().createCGImage(ci, from: CGRect(x: 0, y: 0, width: W, height: H))!
        let p = SCNPlane(width: pw, height: ph)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = img
        m.writesToDepthBuffer = false
        m.blendMode = .alpha
        p.materials = [m]
        return p
    }

    /// 压暗罩：整块黑，重点那块挖一个软边的洞。
    private func dimPlane(box b: [Double]) -> SCNPlane {
        let W = 1024, H = Int(Double(W) / plan.aspect)
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.027, green: 0.03, blue: 0.04, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let pad = 14.0
        let rect = CGRect(x: b[0] * Double(W) - pad, y: Double(H) - (b[1] + b[3]) * Double(H) - pad, width: b[2] * Double(W) + pad * 2, height: b[3] * Double(H) + pad * 2)
        ctx.setBlendMode(.clear)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 18, cornerHeight: 18, transform: nil))
        ctx.fillPath()
        let hard = ctx.makeImage()!
        // 洞的边缘柔一点
        let ci = CIImage(cgImage: hard).clampedToExtent().applyingGaussianBlur(sigma: 9).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        let soft = CIContext().createCGImage(ci, from: CGRect(x: 0, y: 0, width: W, height: H))!
        let p = SCNPlane(width: CW, height: CH)
        p.cornerRadius = R
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = soft
        m.writesToDepthBuffer = false
        m.blendMode = .alpha
        p.materials = [m]
        return p
    }

    private func ringPlane() -> SCNPlane {
        let S = 256
        let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: S * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setStrokeColor(CGColor(red: 1, green: 0.478, blue: 0.102, alpha: 1))
        ctx.setLineWidth(22)
        ctx.strokeEllipse(in: CGRect(x: 14, y: 14, width: S - 28, height: S - 28))
        let p = SCNPlane(width: 2, height: 2)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = ctx.makeImage()
        m.writesToDepthBuffer = false
        p.materials = [m]
        return p
    }

    // MARK: 背景和棚灯

    /// 深色背景：很深的底，左上一团暖光、右下一团冷光。
    static func darkBackdrop() -> CGImage {
        let W = 1920, H = 1080
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.039, green: 0.043, blue: 0.051, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let cs = CGColorSpaceCreateDeviceRGB()
        for (x, y, r, c) in [(0.18, 0.75, 1100.0, (0.55, 0.26, 0.10, 0.16)), (0.85, 0.2, 1200.0, (0.30, 0.37, 0.50, 0.14))] {
            let g = CGGradient(colorsSpace: cs, colors: [CGColor(red: c.0, green: c.1, blue: c.2, alpha: c.3), CGColor(red: c.0, green: c.1, blue: c.2, alpha: 0)] as CFArray, locations: [0, 1])!
            let p = CGPoint(x: x * Double(W), y: y * Double(H))
            ctx.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: r, options: [])
        }
        return ctx.makeImage()!
    }

    /// 棚灯环境图（等距柱状投影）：几块柔光箱，金属边和板子侧面靠它反光。
    static func studioEnvironment(light: Bool) -> CGImage {
        let W = 1024, H = 512
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let base = light ? 0.78 : 0.02
        ctx.setFillColor(CGColor(red: base, green: base, blue: base * 1.02, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // (方向角, 高度角, 宽, 高, 亮度)
        for (az, el, w, h, k) in [(-62.0, 14.0, 60.0, 180.0, 1.0), (72.0, 8.0, 40.0, 190.0, 0.9), (0.0, 70.0, 300.0, 80.0, 0.8), (168.0, 20.0, 160.0, 90.0, 0.5)] {
            let x = (az + 180) / 360 * Double(W), y = (el + 90) / 180 * Double(H)
            ctx.setFillColor(CGColor(red: k, green: k * 0.97, blue: k * 0.93, alpha: 1))
            ctx.fill(CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h))
        }
        return ctx.makeImage()!
    }
}
