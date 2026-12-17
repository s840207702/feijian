import Foundation
import ImageIO
import Vision

// 读图上的字（整理起名用）：系统自带的文字识别，在本机跑，不联网。
// yunjing ocr <图> [<图> …]：每张图打印一行 JSON {"path": "…", "lines": ["第一行", …]}，从上到下；
// 读不了的（打不开、解不了码）写 {"path": "…", "error": "…"}，好和“图上没有字”分开（没字的下次不再读，读不了的下次再试）。

struct OcrFailed: Error { let reason: String }

func ocrLines(_ path: String) throws -> [String] {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let src = CGImageSourceCreateWithURL(url, nil),
          let full = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw OcrFailed(reason: "打不开这张图") }
    // 长截图只读上面几屏：起名看开头就够，整张几万像素高的图又慢又占内存。
    let maxHeight = max(full.width * 5 / 2, 1)
    let img = full.height > maxHeight
        ? (full.cropping(to: CGRect(x: 0, y: 0, width: full.width, height: maxHeight)) ?? full) : full
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = true
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    do {
        try VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
    } catch {
        throw OcrFailed(reason: "\(error.localizedDescription)")
    }
    let found = (req.results ?? []).compactMap { o -> (CGRect, String)? in
        guard let t = o.topCandidates(1).first, t.confidence >= 0.3 else { return nil }
        let s = t.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : (o.boundingBox, s)
    }
    // Vision 的坐标从左下角算：从上到下、同一行从左到右。
    return found.sorted { a, b in
        abs(a.0.midY - b.0.midY) > min(a.0.height, b.0.height) / 2 ? a.0.midY > b.0.midY : a.0.minX < b.0.minX
    }.map { $0.1 }
}

func runOcr(_ paths: [String]) throws {
    guard !paths.isEmpty else { throw UsageError("ocr 后面写图片路径") }
    for path in paths {
        // 每张图读完就放掉解码和识别的临时内存（几十张大图连着读不越攒越多）。
        let line: Data = try autoreleasepool {
            let obj: [String: Any]
            do {
                obj = ["path": path, "lines": try ocrLines(path)]
            } catch let e as OcrFailed {
                obj = ["path": path, "error": e.reason]
            }
            return try JSONSerialization.data(withJSONObject: obj)
        }
        FileHandle.standardOutput.write(line + Data("\n".utf8))
    }
}
