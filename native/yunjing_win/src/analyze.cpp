#include "analyze.h"

#include <ppl.h>

#include <set>

#include "cursor_art.h"
#include "media.h"
#include "resample.h"

// 录屏自动找重点：
// 1. 找“正在变的地方”：每秒取 10 帧，只认硬变化（颜色差大）；一直在闪的地方（动态壁纸、时钟）排除。
// 2. 追鼠标：用箭头的黑边轮廓做模板，在有变化的地方和上一次鼠标附近找；鼠标刚动过就看鼠标周围。
// 3. 排镜头：几处操作装进一个镜头还能放大 1.6 倍就合，装不下另起；镜头最短 1.5 秒。
// 4. 定快进：没动静的地方 4 倍，同一处停很久（等日志、等进度）3 倍。

namespace {
struct Pt {
  int x, y;
};

/// 鼠标模板：黑边点、内部亮点（相对鼠标尖的偏移）。invert 时黑白反过来（Mac 的黑箭头白边）。
struct CursorTemplate {
  std::vector<Pt> dark, inner, probe;
  bool invert;
  int minX = 0, maxX = 0, maxY = 0;

  CursorTemplate(double scale, bool inv) : invert(inv) {
    std::set<std::pair<int, int>> d, inn;  // (y, x)
    int y = 0;
    for (const char* row : cursorArt) {
      const std::string r = row;
      const auto a = r.find('#'), b = r.rfind('#');
      auto put = [&](std::set<std::pair<int, int>>& s, size_t x) {
        s.insert({int(std::round((y - 4) * scale)), int(std::round((double(x) - 4) * scale))});
      };
      if (a != std::string::npos) {
        for (size_t x = a; x <= b; x++) {
          if (r[x] == '#') put(d, x);
          if (b - a >= 2 && x > a && x < b && r[x] == 'o') put(inn, x);
        }
      }
      y++;
    }
    for (const auto& p : d) {
      inn.erase(p);
      dark.push_back({p.second, p.first});
    }
    for (const auto& p : inn) inner.push_back({p.second, p.first});
    const size_t step = std::max<size_t>(1, dark.size() / 16);
    for (size_t i = 0; i < dark.size(); i += step) probe.push_back(dark[i]);
    for (const Pt& p : dark) {
      minX = std::max(minX, -p.x);
      maxX = std::max(maxX, p.x);
      maxY = std::max(maxY, p.y);
    }
    for (const Pt& p : inner) maxX = std::max(maxX, p.x);
  }
};

struct Gray {
  int w = 0, h = 0;
  std::vector<uint8_t> px;
  int at(int x, int y) const { return px[size_t(y) * w + x]; }
};

/// 和 Mac 版一样的灰度：还原成 RGB 后按 77、150、29 加权（合在一起就是亮度加一点色度）。
void toGray(const YuvFrame& f, Gray& g) {
  g.w = f.w;
  g.h = f.h;
  g.px.resize(size_t(f.w) * f.h);
  const int sx = f.cw == f.w ? 0 : 1, sy = f.ch == f.h ? 0 : 1;
  concurrency::parallel_for(0, (f.h + 31) / 32, [&](int c) {
    for (int y = c * 32; y < std::min(f.h, (c + 1) * 32); y++) {
      const uint8_t *Y = f.y() + size_t(y) * f.w, *U = f.u() + size_t(y >> sy) * f.cw, *V = f.v() + size_t(y >> sy) * f.cw;
      uint8_t* o = &g.px[size_t(y) * f.w];
      for (int x = 0; x < f.w; x++) {
        // 定点 1/65536：255/219、0.1005×255/224、0.1994×255/224
        const int v = (76309 * (Y[x] - 16) + 7498 * (U[x >> sx] - 128) + 14877 * (V[x >> sx] - 128) + 32768) >> 16;
        o[x] = uint8_t(v < 0 ? 0 : v > 255 ? 255 : v);
      }
    }
  });
}

struct Rect4 {
  int x0, y0, x1, y1;
};
struct Found {
  int x = 0, y = 0;
  double s = 0;
};

/// 在 box 里找鼠标，返回鼠标尖位置和像不像（0～1）；没找到 s 为 0。
Found findCursor(const Gray& g, const Rect4& box, const CursorTemplate& t) {
  const int x0 = std::max(0, box.x0 - 40), y0 = std::max(0, box.y0 - 40), x1 = std::min(g.w, box.x1 + 40), y1 = std::min(g.h, box.y1 + 40);
  Found best;
  if (x1 - x0 <= t.maxX + t.minX || y1 - y0 <= t.maxY) return best;
  auto dark = [&](int v) { return t.invert ? v > 200 : v < 100; };
  auto lit = [&](int v) { return t.invert ? v < 100 : v > 200; };
  const int spare = int(t.probe.size()) - int(double(t.probe.size()) * 0.7);  // 最多容许几个点对不上
  const int dullMost = int(double(t.inner.size()) * 0.4 + 1e-9);
  for (int ty = y0; ty < y1 - t.maxY; ty++) {
    for (int tx = x0 + t.minX; tx < x1 - t.maxX; tx++) {
      if (!dark(g.at(tx, ty))) continue;  // 鼠标尖一定在黑边上
      int miss = 0;
      for (const Pt& p : t.probe) {
        if (!dark(g.at(tx + p.x, ty + p.y)) && ++miss > spare) break;
      }
      if (miss > spare) continue;
      // 先看里面亮不亮：超过四成不亮，黑边全对也到不了 0.8 分（黑底的命令行窗口里处处是“黑边”，全靠这一步跳得快）
      int dull = 0;
      for (const Pt& p : t.inner) {
        if (!lit(g.at(tx + p.x, ty + p.y)) && ++dull > dullMost) break;
      }
      if (dull > dullMost) continue;
      int d = 0;
      for (const Pt& p : t.dark) d += dark(g.at(tx + p.x, ty + p.y));
      const int l = int(t.inner.size()) - dull;
      const double s = (double(d) / double(t.dark.size()) + double(l) / double(std::max<size_t>(1, t.inner.size()))) / 2;
      if (s >= 0.8 && s > best.s) best = {tx, ty, s};
    }
  }
  return best;
}

struct Box {
  double x0 = 0, y0 = 0, x1 = 0, y1 = 0;
  double w() const { return x1 - x0; }
  double h() const { return y1 - y0; }
  bool operator==(const Box& o) const { return x0 == o.x0 && y0 == o.y0 && x1 == o.x1 && y1 == o.y1; }
  bool operator!=(const Box& o) const { return !(*this == o); }
  Box join(const Box& o) const { return {std::min(x0, o.x0), std::min(y0, o.y0), std::max(x1, o.x1), std::max(y1, o.y1)}; }
  double iou(const Box& o) const {
    const double iw = std::min(x1, o.x1) - std::max(x0, o.x0), ih = std::min(y1, o.y1) - std::max(y0, o.y0);
    if (iw <= 0 || ih <= 0) return 0;
    return iw * ih / (w() * h() + o.w() * o.h() - iw * ih);
  }
};

/// 视野：操作范围加边距，按画面比例，最多放大 2.25 倍；太宽就全屏。
struct Shooter {
  double SW, SH;
  Box full() const { return {0, 0, SW, SH}; }
  Box view(const Box& b) const {
    const double aspect = SW / SH, minVW = SW / 2.25;
    const double x0 = b.x0 - b.w() * 0.12 - 40, x1 = b.x1 + b.w() * 0.12 + 40;
    const double y0 = b.y0 - b.h() * 0.12 - 40, y1 = b.y1 + b.h() * 0.12 + 40;
    const double vw = std::max({x1 - x0, (y1 - y0) * aspect, minVW});
    if (vw > SW * 0.78) return full();
    const double vh = vw / aspect;
    const double vx = std::min(std::max((x0 + x1) / 2 - vw / 2, 0.0), SW - vw);
    const double vy = std::min(std::max((y0 + y1) / 2 - vh / 2, 0.0), SH - vh);
    return {vx, vy, vx + vw, vy + vh};
  }
  double zoom(const Box& v) const { return SW / v.w(); }
  bool wide(const Box& b) const {
    const Box v = view(b);
    return v == full() || zoom(v) < 1.2;
  }
};

using Mask = std::vector<char>;

Mask dilate(const Mask& m, int w, int h, int r) {
  Mask o = m;
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      if (!m[size_t(y) * w + x]) continue;
      for (int ny = std::max(0, y - r); ny <= std::min(h - 1, y + r); ny++) {
        for (int nx = std::max(0, x - r); nx <= std::min(w - 1, x + r); nx++) o[size_t(ny) * w + nx] = 1;
      }
    }
  }
  return o;
}

struct Blob {
  double w = 0;
  int x0 = 1 << 30, y0 = 1 << 30, x1 = -1, y1 = -1;
};

/// heat 上最重的连通团（先膨胀 2 块再连）；框只框真正变过的块。
Blob heaviest(const std::vector<int>& heat, int w, int h) {
  Mask on(heat.size());
  for (size_t i = 0; i < heat.size(); i++) on[i] = heat[i] > 0;
  on = dilate(on, w, h, 2);
  Mask seen(heat.size());
  Blob best;
  for (int s = 0; s < w * h; s++) {
    if (!on[s] || seen[s]) continue;
    std::vector<int> stack{s};
    seen[s] = 1;
    Blob b;
    while (!stack.empty()) {
      const int c = stack.back();
      stack.pop_back();
      const int cx = c % w, cy = c / w;
      if (heat[c] > 0) {
        b.w += heat[c];
        b.x0 = std::min(b.x0, cx);
        b.x1 = std::max(b.x1, cx);
        b.y0 = std::min(b.y0, cy);
        b.y1 = std::max(b.y1, cy);
      }
      const int nb[][2] = {{cx + 1, cy}, {cx - 1, cy}, {cx, cy + 1}, {cx, cy - 1}};
      for (const auto& q : nb) {
        if (q[0] < 0 || q[0] >= w || q[1] < 0 || q[1] >= h) continue;
        const int n = q[1] * w + q[0];
        if (on[n] && !seen[n]) {
          seen[n] = 1;
          stack.push_back(n);
        }
      }
    }
    if (b.w > best.w) best = b;
  }
  return best;
}

std::string fixed1(double v) {
  char b[40];
  snprintf(b, sizeof b, "%.1f", v);
  return b;
}
}  // namespace

VideoPlan analyzeVideo(const std::string& ffmpeg, const std::string& ffprobe, const std::string& path,
                       const std::function<void(double)>& progress) {
  const VideoInfo info = videoInfo(ffprobe, path);
  const int SW = info.w, SH = info.h;
  double DUR = info.duration;
  const double AF = 10;
  const int AW = 1920, AH = std::max(64, int(std::round(double(SH) * 1920 / SW / 16)) * 16);
  const int BS = 16, BW = AW / BS, BH = AH / BS, BN = BW * BH;
  const double bx = double(SW) / BW, by = double(SH) / BH;
  const double k4 = double(SW) / 3840;  // 规则里的像素数按 4K 定的，换算到这条录屏

  // ---------- 读帧：每 0.1 秒一帧，算硬变化块、追鼠标 ----------
  // 录屏常常画面不动就不记新帧（帧率不固定）：隔了多久没有新画面，就按没变化补上这么多格，时间才对得上。
  // 下面 select 里的算式和循环里的 nextT 是同一个。
  Decoder dec(ffmpeg, path, info, "if(gte(t+0.001,ld(0)),st(0,ld(0)+0.1*(1+floor((t+0.001-ld(0))/0.1+0.0001)))+1,0)", 0);

  std::vector<CursorTemplate> templates;
  for (const double s : {1.0, 0.75, 0.5}) {
    templates.emplace_back(s, false);
    templates.emplace_back(s, true);
  }
  int locked = -1;
  std::vector<int> lockVotes(templates.size());

  std::vector<Mask> masks;
  std::vector<std::optional<Pt>> cursor;
  Gray g, a, prevA, small, prevSmall;
  std::optional<Pt> last;
  double lastPts = 0;
  YuvFrame frame;
  while (dec.next(frame)) {
    const size_t slot = size_t(std::max(0.0, std::floor((frame.pts + 0.001) / 0.1 + 0.0001)));
    while (!masks.empty() && masks.size() < slot) {
      masks.push_back(Mask(BN));
      cursor.push_back(cursor.back());
    }
    toGray(frame, g);
    a = {AW, AH, resample8(g.px, g.w, g.h, AW, AH, Kernel::Lanczos5)};
    // 硬变化块：颜色差 100 以上的像素，一块里有 6 个以上
    Mask m(BN);
    if (!prevA.px.empty()) {
      for (int b = 0; b < BN; b++) {
        int c = 0;
        for (int y = b / BW * BS; y < (b / BW + 1) * BS; y++) {
          const uint8_t *p = &a.px[size_t(y) * AW + b % BW * BS], *q = &prevA.px[size_t(y) * AW + b % BW * BS];
          for (int x = 0; x < BS; x++) c += std::abs(int(p[x]) - int(q[x])) > 100;
        }
        m[b] = c >= 6;
      }
    }
    masks.push_back(std::move(m));
    std::swap(prevA, a);

    // 鼠标：在有变化的地方（缩小 4 倍比，变化 18 以上）和上次位置附近找
    small = {SW / 4, SH / 4, resample8(prevA.px, AW, AH, SW / 4, SH / 4, Kernel::Lanczos5)};  // 从刚缩好的那张接着缩，快一半
    Found found;
    if (!prevSmall.px.empty()) {
      std::vector<Rect4> cands;
      const int near200 = int(200 * k4);
      if (last) cands.push_back({last->x - near200, last->y - near200, last->x + near200, last->y + near200});
      std::map<int, Rect4> groups;
      for (int cy = 0; cy < small.h / 8; cy++) {
        for (int cx = 0; cx < small.w / 8; cx++) {
          bool changed = false;
          for (int y = cy * 8; y < (cy + 1) * 8 && !changed; y++) {
            for (int x = cx * 8; x < (cx + 1) * 8 && !changed; x++) changed = std::abs(small.at(x, y) - prevSmall.at(x, y)) > 18;
          }
          if (!changed) continue;
          const Rect4 b{cx * 32, cy * 32, (cx + 1) * 32, (cy + 1) * 32};
          const auto [it, fresh] = groups.insert({(cy / 10) * 1000 + cx / 10, b});
          if (!fresh) {
            Rect4& o = it->second;
            o = {std::min(o.x0, b.x0), std::min(o.y0, b.y0), std::max(o.x1, b.x1), std::max(o.y1, b.y1)};
          }
        }
      }
      // 一下变化太多（整屏切换）就只看上次位置附近
      if (groups.size() < 40) {
        for (const auto& [_, b] : groups) cands.push_back(b);
      }
      // 各处、各种大小一起找，再按原来的先后挑
      const int nt = locked >= 0 ? 1 : int(templates.size());
      std::vector<Found> hits(cands.size() * nt);
      concurrency::parallel_for(size_t(0), hits.size(), [&](size_t i) {
        hits[i] = findCursor(g, cands[i / nt], templates[locked >= 0 ? locked : i % nt]);
      });
      for (size_t i = 0; i < hits.size(); i++) {
        if (hits[i].s <= found.s) continue;
        found = hits[i];
        if (nt > 1 && locked < 0 && ++lockVotes[i % nt] >= 3) locked = int(i % nt);
      }
    }
    std::swap(prevSmall, small);
    if (found.s > 0) last = Pt{found.x, found.y};
    cursor.push_back(found.s > 0 ? last : std::nullopt);
    lastPts = std::max(lastPts, frame.pts);
    progress(std::min(0.99, frame.pts / std::max(0.1, DUR > 0 ? DUR : info.fileDuration)));
  }
  checkComplete(dec, lastPts, DUR > 0 ? DUR : info.fileDuration);
  // 有的文件没写画面多长，有的写短了（帧率不固定时）：至少到读出来的最后一帧
  DUR = std::max(DUR, lastPts + std::min(0.1, 1 / std::max(1.0, info.fps)));
  // 末尾一直没有新画面，也补到整段那么长
  while (!masks.empty() && double(masks.size() + 1) / AF < DUR) {
    masks.push_back(Mask(BN));
    cursor.push_back(cursor.back());
  }
  const int N = int(masks.size());
  if (N == 0) throw UsageError{"读不出这个视频的画面：" + dec.errorText()};
  if (N <= 2) throw UsageError{"录屏太短了"};

  // 一直在闪的块（每 5 秒一段，超过一半的段里都在变）当背景动画排除
  const int CHN = int(5 * AF);
  std::vector<int> chunkHits(BN);
  int nChunks = 0;
  for (int s = 0; s < N; s += CHN) {
    nChunks++;
    Mask any(BN);
    for (int f = s; f < std::min(N, s + CHN); f++) {
      for (int i = 0; i < BN; i++) any[i] |= masks[f][i];
    }
    for (int i = 0; i < BN; i++) chunkHits[i] += any[i];
  }
  Mask flicker(BN);
  for (int i = 0; i < BN; i++) flicker[i] = double(chunkHits[i]) / nChunks > 0.5;
  flicker = dilate(flicker, BW, BH, 1);
  for (auto& m : masks) {
    for (int i = 0; i < BN; i++) m[i] = m[i] && !flicker[i];
  }
  VideoPlan out;
  out.log.push_back("原片 " + std::to_string(SW) + "x" + std::to_string(SH) + " " + fixed1(DUR) + " 秒，排除一直在闪的块 " +
                    std::to_string(std::count(flicker.begin(), flicker.end(), 1)) + " 个，找到鼠标 " +
                    std::to_string(std::count_if(cursor.begin(), cursor.end(), [](const auto& c) { return c.has_value(); })) + "/" +
                    std::to_string(N) + " 帧");

  // 只留“动了”的鼠标位置
  std::vector<std::optional<Pt>> moved;
  std::optional<Pt> lastP;
  for (const auto& p : cursor) {
    const bool mv = p && (!lastP || std::abs(p->x - lastP->x) + std::abs(p->y - lastP->y) > int(std::max(4.0, 10 * k4)));
    moved.push_back(mv ? p : std::nullopt);
    if (p) lastP = p;
  }

  // 每一帧看哪里：鼠标刚动过看鼠标周围；不然看大面积硬变化
  const int HALF = int(0.75 * AF);
  const double CUR_W = 900 * k4, CUR_H = 520 * k4, BIG_W = 40;
  std::vector<std::optional<Box>> focus(N);
  for (int i = 0; i < N; i++) {
    const int lo = std::max(0, i - HALF), hi = std::min(N, i + HALF + 1);
    Box b{1e18, 1e18, -1e18, -1e18};
    for (int f = lo; f < hi; f++) {
      if (moved[f]) b = b.join({double(moved[f]->x), double(moved[f]->y), double(moved[f]->x), double(moved[f]->y)});
    }
    if (b.x1 >= b.x0) {
      focus[i] = Box{b.x0 - CUR_W / 2, b.y0 - CUR_H / 2, b.x1 + CUR_W / 2, b.y1 + CUR_H / 2};
      continue;
    }
    std::vector<int> heat(BN);
    for (int f = lo; f < hi; f++) {
      for (int j = 0; j < BN; j++) heat[j] += masks[f][j];
    }
    const Blob c = heaviest(heat, BW, BH);
    if (c.w >= BIG_W) focus[i] = Box{c.x0 * bx, c.y0 * by, (c.x1 + 1) * bx, (c.y1 + 1) * by};
  }

  // ---------- 排镜头 ----------
  const Shooter shooter{double(SW), double(SH)};
  const Box FULL = shooter.full();
  for (int i = 0; i < N; i++) {
    if (!focus[i] || !shooter.wide(*focus[i])) continue;
    int j = i;
    while (j < N && focus[j] && shooter.wide(*focus[j])) j++;
    if ((j - i) / AF < 1.5) {
      for (int k = i; k < j; k++) focus[k].reset();
    }
  }
  struct Seg {
    int s0, s1;
    std::optional<Box> u;
  };
  std::vector<Seg> segs;
  for (int i = 0; i < N; i++) {
    if (!focus[i]) continue;
    const Box b = *focus[i];
    if (shooter.wide(b)) {
      if (!segs.empty() && !segs.back().u) {
        segs.back().s1 = i;
      } else {
        segs.push_back({i, i, std::nullopt});
      }
      continue;
    }
    if (!segs.empty() && segs.back().u) {
      const Box lu = *segs.back().u, un = lu.join(b);
      if (shooter.zoom(shooter.view(un)) >= 1.6 || shooter.view(un) == shooter.view(lu)) {
        segs.back().s1 = i;
        segs.back().u = un;
        continue;
      }
    }
    segs.push_back({i, i, b});
  }
  for (size_t k = 0; k < segs.size();) {
    const Seg s = segs[k];
    if ((s.s1 - s.s0) / AF < 1.5 && segs.size() > 1) {
      if (k > 0 && segs[k - 1].u && s.u && !shooter.wide(segs[k - 1].u->join(*s.u))) {
        segs[k - 1].s1 = s.s1;
        segs[k - 1].u = segs[k - 1].u->join(*s.u);
      }
      segs.erase(segs.begin() + k);
      continue;
    }
    k++;
  }
  struct Shot {
    int at;
    Box view;
    std::optional<Box> u;
  };
  std::vector<Shot> shots{{0, FULL, std::nullopt}};
  std::optional<int> prevEnd;
  for (const Seg& s : segs) {
    const Box v = s.u ? shooter.view(*s.u) : FULL;
    const int early = prevEnd ? std::min(s.s0, *prevEnd) : s.s0;
    const int start = std::max(early, shots.back().at + int(1.5 * AF));
    prevEnd = s.s1;
    if (v != shots.back().view && v.iou(shots.back().view) < 0.7) shots.push_back({start, v, s.u});
  }
  const int endAt = N - int(2 * AF);
  if (shots.back().view != FULL && endAt > shots.back().at + int(1.5 * AF)) shots.push_back({endAt, FULL, std::nullopt});

  // ---------- 定快进 ----------
  std::vector<double> speed(N, 1);
  for (int i = 0; i < N;) {
    if (focus[i]) {
      i++;
      continue;
    }
    int j = i;
    while (j < N && !focus[j]) j++;
    if ((j - i) / AF > 1.5) {
      for (int q = i + int(0.5 * AF); q < j - int(0.3 * AF); q++) speed[q] = 4;
    }
    i = j;
  }
  for (size_t k = 0; k < shots.size(); k++) {
    const int end = k + 1 < shots.size() ? shots[k + 1].at : N;
    if ((end - shots[k].at) / AF <= 6 || shots[k].view == FULL) continue;
    for (int q = shots[k].at + int(3 * AF); q < end - int(AF); q++) speed[q] = std::max(speed[q], 3.0);
  }
  const int sk = int(0.3 * AF);
  std::vector<double> eased(N);
  for (int j = 0; j < N; j++) {
    double s = 0;
    for (int q = j - sk; q <= j + sk; q++) s += speed[std::clamp(q, 0, N - 1)];
    eased[j] = s / (2 * sk + 1);
  }

  // 成片每一帧对应原片第几秒（30 帧/秒）
  const int OFPS = 30;
  std::vector<double> timeMap;
  for (double t = 0; t < DUR - 1 / std::max(1.0, info.fps);) {
    timeMap.push_back(t);
    t += eased[std::min(int(t * AF), N - 1)] / OFPS;
  }
  const double outDur = double(timeMap.size()) / OFPS;
  auto outTime = [&](int srcFrame) {
    return double(std::lower_bound(timeMap.begin(), timeMap.end(), srcFrame / AF) - timeMap.begin()) / OFPS;
  };

  // 成片里停不到 1.2 秒的镜头跳过（首尾除外）；最后回整屏要留足时间
  struct Keep {
    double t;
    Box v;
    std::optional<Box> u;
  };
  std::vector<Keep> all, keep;
  for (const Shot& s : shots) all.push_back({outTime(s.at), s.view, s.u});
  for (size_t j = 0; j < all.size(); j++) {
    if (j == 0 || j + 1 == all.size() || all[j + 1].t - all[j].t >= 1.2) keep.push_back(all[j]);
  }
  if (keep.back().t > outDur - 2.3) keep.back().t = std::max(0.0, outDur - 2.3);
  // 最后回整屏交给运镜自己收尾，这里不算镜头
  if (keep.size() > 1 && keep.back().v == FULL) keep.pop_back();
  auto round2 = [](double x) { return std::round(x * 100) / 100; };
  Plan& plan = out.plan;
  for (size_t j = 1; j < keep.size(); j++) {
    const Box& v = keep[j].v;
    Plan::Focus f;
    f.t = round2(keep[j].t);
    f.u = round3((v.x0 + v.w() / 2) / SW);
    f.v = round3((v.y0 + v.h() / 2) / SH);
    f.zoom = round2(SW / v.w());
    if (keep[j].u) {
      const Box b = *keep[j].u;
      const double x0 = std::max(0.0, b.x0) / SW, y0 = std::max(0.0, b.y0) / SH;
      f.box = {round3(x0), round3(y0), round3(std::min(1.0, b.x1 / SW) - x0), round3(std::min(1.0, b.y1 / SH) - y0)};
    }
    plan.focus.push_back(f);
  }

  // 点击：鼠标停住，0.3 秒内它旁边的界面变了
  int lastClick = -100;
  for (int f = 1; f < N - 3; f++) {
    if (!cursor[f] || moved[f] || !moved[f - 1]) continue;
    const Pt p = *cursor[f];
    const int cbx = int(p.x / bx), cby = int(p.y / by), r = 6;
    int changed = 0;
    for (int q = f + 1; q <= f + 3; q++) {
      for (int yy = std::max(0, cby - r); yy < std::min(BH, cby + r); yy++) {
        for (int xx = std::max(0, cbx - r); xx < std::min(BW, cbx + r); xx++) changed += masks[q][size_t(yy) * BW + xx];
      }
    }
    if (changed >= 4 && f - lastClick > int(AF)) {
      lastClick = f;
      plan.clicks.push_back({round3(outTime(f)), round3(double(p.x) / SW), round3(double(p.y) / SH)});
    }
  }
  out.log.push_back("镜头 " + std::to_string(plan.focus.size()) + " 个，点击 " + std::to_string(plan.clicks.size()) + " 处，成片 " +
                    fixed1(outDur) + " 秒");
  progress(1);
  plan.source = path;
  plan.kind = "video";
  plan.width = SW;
  plan.height = SH;
  plan.duration = outDur;
  plan.fps = OFPS;
  plan.hasTimeMap = plan.hasClicks = true;
  for (const double t : timeMap) plan.timeMap.push_back(round3(t));
  return out;
}
