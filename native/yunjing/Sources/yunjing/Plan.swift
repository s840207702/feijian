import Foundation

/// 一次运镜的方案：看哪几处、什么时候看、用什么样式。Agent 可以先拿到它、改完再交回来渲染。
struct Plan: Codable {
    /// 原片路径。
    var source: String
    /// image 或 video。
    var kind: String
    var width: Int
    var height: Int
    /// 成片多长（秒）、每秒几帧。
    var duration: Double
    var fps: Int
    /// 录屏：成片每一帧对应原片的第几秒（快进就在这里体现）。为空时按 1:1。
    var timeMap: [Double]?
    /// 要看的地方，按时间排。t 是成片里的秒数；u、v 是画面里的位置（0～1，左上为 0）；zoom 是推近多少倍；
    /// box 是这一块的范围 [左, 上, 宽, 高]（0～1），聚光、放大镜、分层浮起用它。
    var focus: [Focus]
    /// 点击处画一圈光圈。
    var clicks: [Click]?
    var style: String
    var amp: String
    var curve: String
    var look: String

    struct Focus: Codable {
        var t: Double
        var u: Double
        var v: Double
        var zoom: Double
        var box: [Double]?
    }

    struct Click: Codable {
        var t: Double
        var u: Double
        var v: Double
    }

    var aspect: Double { Double(width) / Double(height) }
    var frameCount: Int { Int((duration * Double(fps)).rounded()) }

    func json() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}

/// 十种样式（中文名 → 内部名）。
let styleNames: [String: String] = [
    "平推": "push", "侧滑": "slide", "立起": "rise", "悬浮": "float", "拉远揭示": "reveal",
    "聚光": "spot", "放大镜": "magnify", "分层浮起": "explode", "甩镜": "whip", "跳切": "jump",
]
let ampNames: [String: Int] = ["轻": 0, "中": 1, "强": 2]
let curveNames: [String: String] = ["柔和": "soft", "利落": "out", "弹性": "spring", "匀速": "linear", "甩": "whip"]
/// 节奏选“自动”（默认）时每种样式用的节奏：各配最顺的那种。
let styleCurves: [String: String] = [
    "平推": "柔和", "侧滑": "柔和", "立起": "利落", "悬浮": "柔和", "拉远揭示": "柔和",
    "聚光": "利落", "放大镜": "柔和", "分层浮起": "弹性", "甩镜": "甩", "跳切": "柔和",
]
/// 方案里的节奏，“自动”换成这个样式配的那种。
func resolvedCurve(_ p: Plan) -> String { p.curve == "自动" ? (styleCurves[p.style] ?? "柔和") : p.curve }
let lookNames: [String: String] = ["深色": "dark", "浅色": "light", "透明": "clear"]

struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

func checkChoice(_ v: String, _ table: [String: Any], _ what: String) throws {
    if table[v] == nil {
        throw UsageError("\(what)只能是：\(table.keys.sorted().joined(separator: "、"))（收到“\(v)”）")
    }
}
