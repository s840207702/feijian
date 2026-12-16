#include "focus.h"

#include <climits>

#include "resample.h"

/// 缩成 w 宽的灰度图（0～255）：先换成亮度再缩。
static std::vector<float> grayPixels(const Image& img, int w, int& h) {
  float toLin[256];
  for (int i = 0; i < 256; i++) {
    const double c = i / 255.0;
    toLin[i] = float(c <= 0.04045 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4));
  }
  std::vector<float> y(size_t(img.w) * img.h);
  for (size_t i = 0; i < y.size(); i++) {
    const uint8_t* p = &img.px[i * 4];
    const float l = 0.2225f * toLin[p[0]] + 0.7169f * toLin[p[1]] + 0.0606f * toLin[p[2]];
    y[i] = 255 * (l <= 0.0031308f ? l * 12.92f : 1.055f * std::pow(l, 1 / 2.4f) - 0.055f);
  }
  h = std::max(1, int(std::round(double(img.h) * w / img.w)));
  auto o = resample(y, img.w, img.h, w, h, Kernel::MacImage);
  for (float& v : o) v = std::round(std::min(255.f, std::max(0.f, v)));
  return o;
}

std::vector<Plan::Focus> findBlocks(const Image& img, double zmax, int most) {
  const int sw = 480;
  int sh = 0;
  const std::vector<float> g = grayPixels(img, sw, sh);
  // 边缘：左右、上下相邻像素差
  std::vector<float> mask(size_t(sw) * sh);
  for (int y = 0; y < sh; y++) {
    for (int x = 0; x < sw; x++) {
      const size_t i = size_t(y) * sw + x;
      const float dx = x > 0 ? std::abs(g[i] - g[i - 1]) : 0, dy = y > 0 ? std::abs(g[i] - g[i - sw]) : 0;
      mask[i] = dx + dy > 40 ? 1.f : 0.f;
    }
  }
  const int C = 12, gw = sw / C, gh = sh / C;
  std::vector<float> dens(size_t(gw) * gh);
  for (int gy = 0; gy < gh; gy++) {
    for (int gx = 0; gx < gw; gx++) {
      float s = 0;
      for (int y = gy * C; y < (gy + 1) * C; y++) {
        for (int x = gx * C; x < (gx + 1) * C; x++) s += mask[size_t(y) * sw + x];
      }
      dens[size_t(gy) * gw + gx] = s / float(C * C);
    }
  }
  // 连通块
  struct B {
    double score;
    int x0, y0, w, h;
  };
  std::vector<B> boxes;
  std::vector<char> seen(dens.size());
  for (int start = 0; start < gw * gh; start++) {
    if (!(dens[start] > 0.2f) || seen[start]) continue;
    std::vector<int> stack{start}, cells;
    seen[start] = 1;
    while (!stack.empty()) {
      const int c = stack.back();
      stack.pop_back();
      cells.push_back(c);
      const int cx = c % gw, cy = c / gw;
      const int nb[][2] = {{cx + 1, cy}, {cx - 1, cy}, {cx, cy + 1}, {cx, cy - 1}};
      for (const auto& q : nb) {
        if (q[0] < 0 || q[0] >= gw || q[1] < 0 || q[1] >= gh) continue;
        const int n = q[1] * gw + q[0];
        if (dens[n] > 0.2f && !seen[n]) {
          seen[n] = 1;
          stack.push_back(n);
        }
      }
    }
    int x0 = INT_MAX, y0 = INT_MAX, x1 = 0, y1 = 0;
    double d = 0;
    for (const int c : cells) {
      x0 = std::min(x0, c % gw);
      x1 = std::max(x1, c % gw);
      y0 = std::min(y0, c / gw);
      y1 = std::max(y1, c / gw);
      d += dens[c];
    }
    const int bw = (x1 - x0 + 1) * C, bh = (y1 - y0 + 1) * C;
    if (cells.size() >= 4 && double(bw) * bh < double(sw) * sh * 0.45) boxes.push_back({d, x0 * C, y0 * C, bw, bh});
  }
  std::stable_sort(boxes.begin(), boxes.end(), [](const B& a, const B& b) { return a.score > b.score; });
  std::vector<B> picks;
  for (const B& b : boxes) {
    if (b.score < boxes[0].score * 0.05) break;  // 比最大的块弱太多的不看
    const bool apart = std::all_of(picks.begin(), picks.end(), [&](const B& p) {
      return std::abs(b.x0 + b.w / 2.0 - p.x0 - p.w / 2.0) > sw * 0.2 || std::abs(b.y0 + b.h / 2.0 - p.y0 - p.h / 2.0) > sh * 0.2;
    });
    if (apart) picks.push_back(b);
    if (int(picks.size()) == most) break;
  }
  std::stable_sort(picks.begin(), picks.end(), [&](const B& a, const B& b) {
    const double ra = std::round((a.y0 + a.h / 2.0) / sh * 3), rb = std::round((b.y0 + b.h / 2.0) / sh * 3);
    return ra != rb ? ra < rb : a.x0 < b.x0;
  });
  std::vector<Plan::Focus> out;
  for (const B& b : picks) {
    const double w = sw, h = sh;
    const double z = std::min(zmax, 1 / std::max({b.w / w * 1.35, b.h / h * 1.35, 1 / zmax}));
    Plan::Focus f;
    f.u = round3((b.x0 + b.w / 2.0) / w);
    f.v = round3((b.y0 + b.h / 2.0) / h);
    f.zoom = round3(std::max(1.15, z));
    f.box = {round3(b.x0 / w), round3(b.y0 / h), round3(b.w / w), round3(b.h / h)};
    out.push_back(f);
  }
  return out;
}
