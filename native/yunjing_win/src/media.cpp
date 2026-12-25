#include "media.h"

#include <shlobj.h>
#include <ppl.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <cstring>
#include <set>

#include "json.h"
using Microsoft::WRL::ComPtr;

std::wstring toWide(const std::string& s) {
  std::wstring o(MultiByteToWideChar(CP_UTF8, 0, s.data(), int(s.size()), nullptr, 0), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), int(s.size()), o.data(), int(o.size()));
  return o;
}
std::string toUtf8(const std::wstring& s) {
  std::string o(WideCharToMultiByte(CP_UTF8, 0, s.data(), int(s.size()), nullptr, 0, nullptr, nullptr), '\0');
  WideCharToMultiByte(CP_UTF8, 0, s.data(), int(s.size()), o.data(), int(o.size()), nullptr, nullptr);
  return o;
}
std::string lowerExt(const std::string& path) {
  const size_t d = path.find_last_of('.'), s = path.find_last_of("/\\");
  if (d == std::string::npos || (s != std::string::npos && d < s)) return "";
  std::string e = path.substr(d + 1);
  for (char& c : e) c = char(c >= 'A' && c <= 'Z' ? c + 32 : c);
  return e;
}
std::string readFile(const std::string& path) {
  Handle f(CreateFileW(toWide(path).c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, 0, nullptr));
  if (f.h == INVALID_HANDLE_VALUE) throw Failure{"读不了这个文件：" + path};
  std::string o;
  char b[65536];
  DWORD got = 0;
  while (ReadFile(f.h, b, sizeof b, &got, nullptr) && got) o.append(b, got);
  return o;
}
void writeFile(const std::string& path, const std::string& data) {
  Handle f(CreateFileW(toWide(path).c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, 0, nullptr));
  DWORD put = 0;
  if (f.h == INVALID_HANDLE_VALUE || !WriteFile(f.h, data.data(), DWORD(data.size()), &put, nullptr) || put != data.size()) {
    throw Failure{"写不了这个文件：" + path};
  }
}

bool isImageFile(const std::string& path) {
  static const std::set<std::string> e = {"png", "jpg", "jpeg", "heic", "webp", "bmp", "tif", "tiff", "gif"};
  return e.count(lowerExt(path)) > 0;
}

/// PNG 里的方向（eXIf 块）：系统的解码器不认这个块，自己读。没有就是 1。
static int pngOrientation(const std::string& d) {
  auto at = [&](size_t i) { return i < d.size() ? uint32_t(uint8_t(d[i])) : 0u; };
  auto big = [&](size_t i) { return at(i) << 24 | at(i + 1) << 16 | at(i + 2) << 8 | at(i + 3); };
  if (d.compare(0, 8, "\x89PNG\r\n\x1a\n", 8) != 0) return 1;
  for (size_t i = 8; i + 12 <= d.size();) {
    const size_t n = big(i), body = i + 8;
    if (n > d.size() - body) break;
    if (d.compare(i + 4, 4, "eXIf") == 0) {
      const bool le = at(body) == 'I';
      auto u16 = [&](size_t k) { return le ? at(k) | at(k + 1) << 8 : at(k) << 8 | at(k + 1); };
      auto u32 = [&](size_t k) { return le ? u16(k) | u16(k + 2) << 16 : u16(k) << 16 | u16(k + 2); };
      const size_t ifd = body + u32(body + 4);
      for (size_t k = 0, count = u16(ifd); k < count; k++) {
        const size_t e = ifd + 2 + k * 12;
        if (e + 12 > body + n) break;
        if (const int o = int(u16(e + 8)); u16(e) == 0x112) return o >= 1 && o <= 8 ? o : 1;
      }
      return 1;
    }
    i = body + n + 4;
  }
  return 1;
}

/// 手机竖拍的照片存的是没转的画面，另记一个方向（EXIF 1～8）。没记的、读不到的是 1。
static int orientationOf(IWICBitmapDecoder* dec, IWICBitmapFrameDecode* frame, const std::string& path) {
  GUID format{};
  if (SUCCEEDED(dec->GetContainerFormat(&format)) && format == GUID_ContainerFormatPng) return pngOrientation(readFile(path));
  ComPtr<IWICMetadataQueryReader> q;
  if (FAILED(frame->GetMetadataQueryReader(&q))) return 1;
  PROPVARIANT v;
  PropVariantInit(&v);
  int o = 1;
  if (SUCCEEDED(q->GetMetadataByName(L"System.Photo.Orientation", &v)) && v.vt == VT_UI2) o = v.uiVal;
  PropVariantClear(&v);
  return o >= 1 && o <= 8 ? o : 1;
}

/// 按方向摆正：找重点、出片、取景器才是同一个方向。
static Image upright(Image in, int o) {
  if (o < 2 || o > 8) return in;
  Image out;
  out.w = o >= 5 ? in.h : in.w;
  out.h = o >= 5 ? in.w : in.h;
  out.px.resize(in.px.size());
  const int W = in.w, H = in.h;
  concurrency::parallel_for(0, out.h, [&](int y) {
    for (int x = 0; x < out.w; x++) {
      int sx = x, sy = y;  // 摆正后的 (x, y) 在原来的哪个点
      switch (o) {
        case 2: sx = W - 1 - x; break;
        case 3: sx = W - 1 - x; sy = H - 1 - y; break;
        case 4: sy = H - 1 - y; break;
        case 5: sx = y; sy = x; break;
        case 6: sx = y; sy = H - 1 - x; break;
        case 7: sx = W - 1 - y; sy = H - 1 - x; break;
        case 8: sx = W - 1 - y; sy = x; break;
      }
      memcpy(&out.px[(size_t(y) * out.w + x) * 4], &in.px[(size_t(sy) * W + sx) * 4], 4);
    }
  });
  return out;
}

struct Opened {
  ComPtr<IWICImagingFactory> f;
  ComPtr<IWICBitmapDecoder> dec;
  ComPtr<IWICBitmapFrameDecode> frame;
};
static Opened openImage(const std::string& path) {
  const UsageError bad{"读不了这张图：" + path};
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  Opened o;
  if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&o.f))) ||
      FAILED(o.f->CreateDecoderFromFilename(toWide(path).c_str(), nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &o.dec)) ||
      FAILED(o.dec->GetFrame(0, &o.frame))) {
    throw bad;
  }
  return o;
}

int imageOrientation(const std::string& path) {
  const Opened o = openImage(path);
  return orientationOf(o.dec.Get(), o.frame.Get(), path);
}

void savePng(const Image& img, const std::string& path) {
  const UsageError bad{"写不了这个文件：" + path};
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  ComPtr<IWICImagingFactory> f;
  ComPtr<IWICStream> out;
  ComPtr<IWICBitmapEncoder> enc;
  ComPtr<IWICBitmapFrameEncode> frame;
  ComPtr<IWICBitmap> bmp;
  if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&f))) || FAILED(f->CreateStream(&out)) ||
      FAILED(out->InitializeFromFilename(toWide(path).c_str(), GENERIC_WRITE)) ||
      FAILED(f->CreateEncoder(GUID_ContainerFormatPng, nullptr, &enc)) || FAILED(enc->Initialize(out.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(enc->CreateNewFrame(&frame, nullptr)) || FAILED(frame->Initialize(nullptr)) || FAILED(frame->SetSize(img.w, img.h)) ||
      FAILED(f->CreateBitmapFromMemory(img.w, img.h, GUID_WICPixelFormat32bppPRGBA, img.w * 4, UINT(img.px.size()),
                                       const_cast<BYTE*>(img.px.data()), &bmp))) {
    throw bad;
  }
  WICPixelFormatGUID px = GUID_WICPixelFormat32bppBGRA;
  ComPtr<IWICFormatConverter> conv;
  if (FAILED(frame->SetPixelFormat(&px)) || FAILED(f->CreateFormatConverter(&conv)) ||
      FAILED(conv->Initialize(bmp.Get(), px, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom)) ||
      FAILED(frame->WriteSource(conv.Get(), nullptr)) || FAILED(frame->Commit()) || FAILED(enc->Commit())) {
    throw bad;
  }
}

Image loadImage(const std::string& path, int longest) {
  const UsageError bad{"读不了这张图：" + path};
  const Opened in = openImage(path);
  const auto& [f, dec, frame] = in;
  ComPtr<IWICFormatConverter> conv;
  if (FAILED(f->CreateFormatConverter(&conv)) ||
      FAILED(conv->Initialize(frame.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom))) {
    throw bad;
  }
  ComPtr<IWICBitmapSource> src = conv;
  // 截图带着自己的颜色说明（例如 Mac 的广色域屏）时换算成标准 sRGB，不然颜色会偏淡
  UINT n = 0;
  if (SUCCEEDED(frame->GetColorContexts(0, nullptr, &n)) && n > 0) {
    std::vector<ComPtr<IWICColorContext>> cs(n);
    std::vector<IWICColorContext*> raw;
    for (auto& c : cs) {
      f->CreateColorContext(&c);
      raw.push_back(c.Get());
    }
    if (SUCCEEDED(frame->GetColorContexts(n, raw.data(), &n))) {
      for (auto& c : cs) {
        WICColorContextType t = WICColorContextUninitialized;
        if (FAILED(c->GetType(&t)) || t != WICColorContextProfile) continue;
        ComPtr<IWICColorContext> dst;
        ComPtr<IWICColorTransform> tr;
        if (SUCCEEDED(f->CreateColorContext(&dst)) && SUCCEEDED(dst->InitializeFromExifColorSpace(1)) &&
            SUCCEEDED(f->CreateColorTransformer(&tr)) &&
            SUCCEEDED(tr->Initialize(conv.Get(), c.Get(), dst.Get(), GUID_WICPixelFormat32bppBGRA))) {
          src = tr;
        }
        break;
      }
    }
  }
  auto convert = [&](const WICPixelFormatGUID& to) {
    ComPtr<IWICFormatConverter> c;
    if (FAILED(f->CreateFormatConverter(&c)) ||
        FAILED(c->Initialize(src.Get(), to, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom))) {
      throw bad;
    }
    src = c;
  };
  UINT w = 0, h = 0;
  src->GetSize(&w, &h);
  if (longest > 0 && std::max(w, h) > UINT(longest)) {
    const double k = double(longest) / std::max(w, h);
    w = std::max(1u, UINT(w * k));
    h = std::max(1u, UINT(h * k));
    convert(GUID_WICPixelFormat32bppPBGRA);  // 预乘好再缩，透明边上不会混进杂色
    ComPtr<IWICBitmapScaler> sc;
    if (FAILED(f->CreateBitmapScaler(&sc)) || FAILED(sc->Initialize(src.Get(), w, h, WICBitmapInterpolationModeFant))) throw bad;
    src = sc;
  }
  // 放在最后转：缩图出来的颜色顺序不一定和给它的一样（给 PRGBA 会出 BGRA），不转的话大图红蓝对调
  convert(GUID_WICPixelFormat32bppPRGBA);
  if (!w || !h || uint64_t(w) * h > 400'000'000ull) throw bad;
  Image img;
  img.w = int(w);
  img.h = int(h);
  img.px.resize(size_t(w) * h * 4);
  for (UINT y = 0; y < h; y += 64) {  // 分段取：一次取太大的图会超过接口的大小上限
    const WICRect r{0, INT(y), INT(w), INT(std::min(64u, h - y))};
    if (FAILED(src->CopyPixels(&r, w * 4, UINT(r.Height) * w * 4, img.px.data() + size_t(y) * w * 4))) throw bad;
  }
  return upright(std::move(img), orientationOf(dec.Get(), frame.Get(), path));
}

static double ratio(const std::string& s) {
  const size_t k = s.find('/');
  const double a = atof(s.c_str()), b = k == std::string::npos ? 1 : atof(s.c_str() + k + 1);
  return b > 0 ? a / b : 0;
}

VideoInfo videoInfo(const std::string& ffprobe, const std::string& path) {
  Child c(ffprobe,
          {"-v", "error", "-select_streams", "v:0", "-show_entries",
           "stream=width,height,avg_frame_rate,r_frame_rate,start_time,duration,pix_fmt,color_space:stream_side_data=rotation:format=start_time,duration",
           "-of", "json", path},
          false, true);
  const std::string out = c.readAll();
  if (c.wait() != 0) throw UsageError{"读不了这个视频：" + path};
  const Json j = Json::parse(out);
  const Json* ss = j.get("streams");
  if (!ss || ss->a.empty()) throw UsageError{"这个文件里没有画面：" + path};
  const Json& s = ss->a[0];
  auto str = [](const Json* p, const char* k) {
    const Json* v = p ? p->get(k) : nullptr;
    return v ? v->s : std::string();
  };
  auto num = [&](const char* k) {
    const Json* v = s.get(k);
    return v ? v->n : 0;
  };
  VideoInfo r;
  r.w = int(num("width"));
  r.h = int(num("height"));
  if (r.w < 2 || r.h < 2) throw UsageError{"这个文件里没有画面：" + path};
  if (const Json* sd = s.get("side_data_list")) {
    for (const Json& x : sd->a) {
      if (const Json* rot = x.get("rotation"); rot && std::abs(std::abs(std::fmod(rot->n, 180)) - 90) < 1) std::swap(r.w, r.h);
    }
  }
  const Json* file = j.get("format");
  r.fileDuration = atof(str(file, "duration").c_str());
  if (const double d = atof(str(&s, "duration").c_str()); d > 0) {
    // 解码出来的时间从整个文件的开头算起，画面晚一点才开始时要加上
    r.duration = d + std::max(0.0, atof(str(&s, "start_time").c_str()) - atof(str(file, "start_time").c_str()));
    if (r.fileDuration > 0) r.duration = std::min(r.duration, r.fileDuration);
  }
  r.fps = ratio(str(&s, "avg_frame_rate"));
  if (r.fps <= 0) r.fps = ratio(str(&s, "r_frame_rate"));
  if (r.fps <= 0) r.fps = 30;
  const std::string pf = str(&s, "pix_fmt"), cs = str(&s, "color_space");
  r.fullChroma = pf.find("444") != std::string::npos || pf.find("gbr") == 0 || pf.find("rgb") != std::string::npos ||
                 pf.find("bgr") != std::string::npos;
  if (cs.empty() || cs == "unknown") r.inMatrix = r.h >= 720 || r.w >= 1280 ? "bt709" : "bt601";
  return r;
}

Decoder::Decoder(const std::string& ffmpeg, const std::string& path, const VideoInfo& info, const std::string& select, int longest) {
  w_ = info.w;
  h_ = info.h;
  full_ = info.fullChroma;
  if (longest > 0 && std::max(w_, h_) > longest) {
    const double k = double(longest) / std::max(w_, h_);
    w_ = std::max(2, int(w_ * k) / 2 * 2);
    h_ = std::max(2, int(h_ * k) / 2 * 2);
  }
  // 每帧打一行自己的时间（metadata 只在有标记的帧上打，所以先加一个）
  std::string vf = select.empty() ? "" : "select='" + select + "',";
  vf += "scale=" + std::to_string(w_) + ":" + std::to_string(h_) + ":flags=bicubic:out_color_matrix=bt709:out_range=tv";
  if (!info.inMatrix.empty()) vf += ":in_color_matrix=" + info.inMatrix;
  vf += std::string(",format=") + (full_ ? "yuv444p" : "yuv420p") +
        ",metadata=mode=add:key=yj:value=1,metadata=mode=print:key=yj";
  child_ = std::make_unique<Child>(
      ffmpeg,
      std::vector<std::string>{"-hide_banner", "-nostats", "-nostdin", "-loglevel", "info", "-i", path, "-map", "0:v:0", "-an", "-sn",
                               "-vf", vf, "-fps_mode", "passthrough", "-f", "rawvideo", "-"},
      false, true, [this](const std::string& line) {
        std::lock_guard<std::mutex> g(m_);
        if (line.empty()) {
          done_ = true;
        } else if (const size_t k = line.find("pts_time:"); k != std::string::npos) {
          pts_.push_back(atof(line.c_str() + k + 9));
        } else {
          // 这几句只在文件后面缺了一截、数据读不全时出现；画面里有小毛病、正常放得完的不会有
          for (const char* sign : {"partial file", "acket corrupt", "corrupt input packet", "Error during demuxing"}) {
            if (line.find(sign) != std::string::npos) damaged_ = true;
          }
          return;
        }
        cv_.notify_all();
      });
}

bool Decoder::next(YuvFrame& f) {
  f.w = w_;
  f.h = h_;
  f.cw = full_ ? w_ : (w_ + 1) / 2;
  f.ch = full_ ? h_ : (h_ + 1) / 2;
  f.px.resize(size_t(w_) * h_ + size_t(f.cw) * f.ch * 2);
  if (!child_->read(f.px.data(), f.px.size())) return false;
  std::unique_lock<std::mutex> l(m_);
  cv_.wait(l, [this] { return !pts_.empty() || done_; });
  if (pts_.empty()) return false;
  f.pts = pts_.front();
  pts_.pop_front();
  return true;
}

const YuvFrame* FrameReader::at(double t) {
  auto pull = [&] {
    if (!hasPending_ && !ended_) {
      hasPending_ = dec_.next(pending_);
      ended_ = !hasPending_;
    }
  };
  bool changed = false;
  pull();
  while (hasPending_ && (pending_.pts <= t + 1e-3 || !started_)) {
    const bool due = pending_.pts <= t + 1e-3;
    std::swap(current_, pending_);
    hasPending_ = false;
    changed = started_ = true;
    if (!due) break;
    pull();
  }
  if (!started_) throw Failure{"读不出这个视频的画面：" + dec_.errorText()};
  return changed ? &current_ : nullptr;
}

void checkComplete(Decoder& dec, double last, double duration) {
  if (duration - last > 0.5 && dec.damaged()) {
    throw UsageError{"这段录屏不完整，后面的画面读不出来（没录完或没拷完），重新拷一份再试"};
  }
}

void FrameReader::check(double t) {
  if (ended_) checkComplete(dec_, current_.pts, t);
}
