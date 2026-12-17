// 读图上的字（整理起名用）：Windows 自带的文字识别（Windows.Media.Ocr），在本机跑，不联网。
// yunjing ocr <图> [<图> …]：每张图打印一行 JSON {"path": "…", "lines": ["第一行", …]}，从上到下；
// 读不了的（打不开、解不了码、系统没有能用的识别语言）写 {"path": "…", "error": "…"}，好和“图上没有字”分开。
// 和 Mac 版（native/yunjing/Sources/yunjing/Ocr.swift）输出一样。

#include "ocr.h"

#include <windows.h>

#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Globalization.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Media.Ocr.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Storage.h>

#include "json.h"

using namespace winrt;
using namespace Windows::Graphics::Imaging;
using namespace Windows::Media::Ocr;
using namespace Windows::Storage;

namespace {

OcrEngine makeEngine() {
  // 优先简体中文（中文识别也认英文），没装就按系统语言。都不行返回空，每张图写“读不了”。
  try {
    const Windows::Globalization::Language zh(L"zh-Hans-CN");
    if (OcrEngine::IsLanguageSupported(zh)) {
      if (auto e = OcrEngine::TryCreateFromLanguage(zh)) return e;
    }
  } catch (...) {
  }
  try {
    return OcrEngine::TryCreateFromUserProfileLanguages();
  } catch (...) {
    return nullptr;
  }
}

struct OcrFailed {
  std::string reason;
};

std::vector<std::string> readLines(const OcrEngine& engine, const std::string& path) {
  std::vector<std::string> out;
  if (!engine) throw OcrFailed{"系统里没有能用的文字识别语言"};
  try {
    wchar_t full[4096];
    if (!GetFullPathNameW(toWide(path).c_str(), 4096, full, nullptr)) throw OcrFailed{"路径不对"};
    const auto file = StorageFile::GetFileFromPathAsync(full).get();
    const auto stream = file.OpenAsync(FileAccessMode::Read).get();
    const auto decoder = BitmapDecoder::CreateAsync(stream).get();
    // 长截图只读上面几屏（起名看开头就够）；太大的图按比例缩到识别器能吃的尺寸。
    const uint32_t most = OcrEngine::MaxImageDimension();
    const uint32_t w = decoder.PixelWidth(), h = decoder.PixelHeight();
    const uint32_t top = std::min<uint32_t>(h, std::max<uint32_t>(1, w * 5 / 2));
    BitmapTransform t;
    double k = 1;
    if (w > most || top > most) {
      k = double(most) / double(std::max(w, top));
      t.ScaledWidth(std::max<uint32_t>(1, uint32_t(w * k)));
      t.ScaledHeight(std::max<uint32_t>(1, uint32_t(h * k)));
    }
    if (top < h) {
      t.Bounds(BitmapBounds{0, 0, std::max<uint32_t>(1, uint32_t(w * k)), std::max<uint32_t>(1, uint32_t(top * k))});
    }
    const auto bitmap = decoder
                            .GetSoftwareBitmapAsync(BitmapPixelFormat::Bgra8, BitmapAlphaMode::Premultiplied, t,
                                                    ExifOrientationMode::RespectExifOrientation,
                                                    ColorManagementMode::DoNotColorManage)
                            .get();
    const auto result = engine.RecognizeAsync(bitmap).get();
    for (const auto& line : result.Lines()) {
      // 中文识别出来字和字之间带空格，去掉；英文单词之间的留着。
      std::wstring s;
      const std::wstring text(line.Text());
      for (size_t i = 0; i < text.size(); i++) {
        const wchar_t c = text[i];
        if (c == L' ' && i > 0 && i + 1 < text.size() && (text[i - 1] >= 0x2E80 || text[i + 1] >= 0x2E80)) continue;
        s += c;
      }
      if (!s.empty()) out.push_back(toUtf8(s));
    }
  } catch (const OcrFailed&) {
    throw;
  } catch (const hresult_error& e) {
    throw OcrFailed{toUtf8(std::wstring(e.message()))};
  } catch (...) {
    throw OcrFailed{"读不了这张图"};
  }
  return out;
}

}  // namespace

void runOcr(const std::vector<std::string>& paths, const std::function<void(const std::string&)>& say) {
  if (paths.empty()) throw UsageError{"ocr 后面写图片路径"};
  init_apartment(apartment_type::multi_threaded);
  const OcrEngine engine = makeEngine();
  for (const auto& path : paths) {
    try {
      const auto lines = readLines(engine, path);
      std::string line = "{\"path\":" + jsonString(path) + ",\"lines\":[";
      for (size_t i = 0; i < lines.size(); i++) line += (i ? "," : "") + jsonString(lines[i]);
      say(line + "]}\n");
    } catch (const OcrFailed& e) {
      say("{\"path\":" + jsonString(path) + ",\"error\":" + jsonString(e.reason) + "}\n");
    }
  }
}
