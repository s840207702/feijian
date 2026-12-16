#include "stage.h"

namespace {
constexpr double CW = 2.0, R = 0.035, DEPTH = 0.018, FRONT = DEPTH / 2;

/// 圆角矩形一圈的点：角上的圆心、朝外的方向。
struct Rim {
  double cx, cy, dx, dy;
};
std::vector<Rim> rim(double w, double h, double r, int seg) {
  std::vector<Rim> o;
  const double cx = w / 2 - r, cy = h / 2 - r;
  const double c[4][2] = {{cx, cy}, {-cx, cy}, {-cx, -cy}, {cx, -cy}};
  for (int q = 0; q < 4; q++) {
    for (int s = 0; s <= seg; s++) {
      const double a = (q + double(s) / seg) * kPi / 2;
      o.push_back({c[q][0], c[q][1], std::cos(a), std::sin(a)});
    }
  }
  return o;
}

Vertex vtx(double x, double y, double z, double nx, double ny, double nz, double u = 0, double v = 0) {
  return {{float(x), float(y), float(z)}, {float(nx), float(ny), float(nz)}, {float(u), float(v)}};
}

/// 圆角薄板，前后两圈边是四分之一圆的倒角。
Mesh roundedSlab(double w, double h, double r, double d) {
  const double ch = std::min(0.004, d / 3);
  const int seg = 12, arc = 6;
  const auto ring = rim(w, h, r, seg);
  const uint32_t n = uint32_t(ring.size());
  Mesh m;
  struct Level {
    double inset, z, out, nz;
  };
  std::vector<Level> levels;
  for (int s = 0; s <= arc; s++) {  // 前面的倒角：从正面转到侧面
    const double a = double(s) / arc * kPi / 2;
    levels.push_back({ch * (1 - std::sin(a)), d / 2 - ch * (1 - std::cos(a)), std::sin(a), std::cos(a)});
  }
  for (int s = arc; s >= 0; s--) {
    const double a = double(s) / arc * kPi / 2;
    levels.push_back({ch * (1 - std::sin(a)), -d / 2 + ch * (1 - std::cos(a)), std::sin(a), -std::cos(a)});
  }
  for (const Level& l : levels) {
    for (const Rim& p : ring) {
      m.v.push_back(vtx(p.cx + p.dx * (r - l.inset), p.cy + p.dy * (r - l.inset), l.z, p.dx * l.out, p.dy * l.out, l.nz));
    }
  }
  for (uint32_t k = 0; k + 1 < levels.size(); k++) {
    for (uint32_t i = 0; i < n; i++) {
      const uint32_t a = k * n + i, b = k * n + (i + 1) % n, c = a + n, e = b + n;
      m.i.insert(m.i.end(), {a, c, b, b, c, e});
    }
  }
  for (const uint32_t base : {0u, uint32_t(levels.size() - 1) * n}) {  // 正面、背面
    const uint32_t mid = uint32_t(m.v.size());
    m.v.push_back(vtx(0, 0, base ? -d / 2 : d / 2, 0, 0, base ? -1 : 1));
    for (uint32_t i = 0; i < n; i++) m.i.insert(m.i.end(), {mid, base + i, base + (i + 1) % n});
  }
  return m;
}

/// 平面，可以带圆角。贴图左上角是 (0, 0)。
Mesh plane(double w, double h, double r) {
  Mesh m;
  m.v.push_back(vtx(0, 0, 0, 0, 0, 1, 0.5, 0.5));
  for (const Rim& p : rim(w, h, r, r > 0 ? 12 : 1)) {
    const double x = p.cx + p.dx * r, y = p.cy + p.dy * r;
    m.v.push_back(vtx(x, y, 0, 0, 0, 1, x / w + 0.5, 0.5 - y / h));
  }
  const uint32_t n = uint32_t(m.v.size() - 1);
  for (uint32_t i = 0; i < n; i++) m.i.insert(m.i.end(), {0, 1 + i, 1 + (i + 1) % n});
  return m;
}

/// 画一个圆角矩形（中心 cx、cy），边缘抗锯齿；返回每个点盖住多少。
double roundedRectCover(double px, double py, double cx, double cy, double w, double h, double r) {
  const double qx = std::abs(px - cx) - w / 2 + r, qy = std::abs(py - cy) - h / 2 + r;
  const double d = std::hypot(std::max(qx, 0.0), std::max(qy, 0.0)) + std::min(std::max(qx, qy), 0.0) - r;
  return clampd(0.5 - d);
}

void blur(MaskImage& m, double sigma) {
  const int rad = std::max(1, int(std::ceil(sigma * 3)));
  std::vector<double> k(rad * 2 + 1);
  double sum = 0;
  for (int i = -rad; i <= rad; i++) sum += k[i + rad] = std::exp(-0.5 * i * i / (sigma * sigma));
  std::vector<float> t(m.a.size());
  for (int y = 0; y < m.h; y++) {
    for (int x = 0; x < m.w; x++) {
      double s = 0;
      for (int i = -rad; i <= rad; i++) s += k[i + rad] * m.a[size_t(y) * m.w + std::clamp(x + i, 0, m.w - 1)];
      t[size_t(y) * m.w + x] = float(s / sum);
    }
  }
  for (int y = 0; y < m.h; y++) {
    for (int x = 0; x < m.w; x++) {
      double s = 0;
      for (int i = -rad; i <= rad; i++) s += k[i + rad] * t[size_t(std::clamp(y + i, 0, m.h - 1)) * m.w + x];
      m.a[size_t(y) * m.w + x] = float(s / sum);
    }
  }
}

/// 软影子：黑色圆角矩形，边缘按 soft（和 w 同单位）虚掉。
Item softShadow(double w, double h, double r, double soft, double alpha) {
  const double pw = w + soft * 4, ph = h + soft * 4, k = 512 / std::max(pw, ph);
  Item it;
  it.kind = Item::Mask;
  it.mesh = plane(pw, ph, 0);
  it.mask.w = std::max(1, int(pw * k));
  it.mask.h = std::max(1, int(ph * k));
  for (int y = 0; y < it.mask.h; y++) {
    for (int x = 0; x < it.mask.w; x++) {
      it.mask.a.push_back(float(alpha * roundedRectCover(x + 0.5, y + 0.5, (soft * 2 + w / 2) * k, (soft * 2 + h / 2) * k, w * k, h * k, r * k)));
    }
  }
  blur(it.mask, soft * k * 0.6);
  return it;
}

/// 压暗罩：整块黑，重点那块挖一个软边的洞。
Item dimPlane(const std::vector<double>& b, double aspect, double ch) {
  Item it;
  it.kind = Item::Mask;
  it.order = 10;
  it.mesh = plane(CW, ch, R);
  const int W = it.mask.w = 1024, H = it.mask.h = std::max(1, int(1024 / aspect));
  const double pad = 14;
  for (int y = 0; y < H; y++) {
    for (int x = 0; x < W; x++) {
      it.mask.a.push_back(float(1 - roundedRectCover(x + 0.5, y + 0.5, (b[0] + b[2] / 2) * W, (b[1] + b[3] / 2) * H, b[2] * W + pad * 2, b[3] * H + pad * 2, 18)));
    }
  }
  blur(it.mask, 9);
  it.color[0] = 0.0015f;
  it.color[1] = 0.0018f;
  it.color[2] = 0.0030f;
  return it;
}

Item ringPlane() {
  Item it;
  it.kind = Item::Mask;
  it.order = 20;
  it.mesh = plane(2, 2, 0);
  it.mask.w = it.mask.h = 256;
  for (int y = 0; y < 256; y++) {
    for (int x = 0; x < 256; x++) it.mask.a.push_back(float(clampd(11.5 - std::abs(std::hypot(x - 127.5, y - 127.5) - 114))));
  }
  it.color[0] = 1;  // 橙色
  it.color[1] = 0.272f;
  it.color[2] = 0.014f;
  return it;
}

Vec3 add(Vec3 a, Vec3 b, double k = 1) { return {a.x + b.x * k, a.y + b.y * k, a.z + b.z * k}; }
Vec3 cross(Vec3 a, Vec3 b) { return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
double len(Vec3 a) { return std::sqrt(a.x * a.x + a.y * a.y + a.z * a.z); }
Vec3 unit(Vec3 a) {
  const double l = len(a);
  return l > 1e-9 ? Vec3{a.x / l, a.y / l, a.z / l} : Vec3{1, 0, 0};
}
}  // namespace

Stage::Stage(const Plan& plan) : look(lookNames.at(plan.look)), plan_(plan), choreo_(plan), CH_(CW / plan.aspect()) {
  auto push = [&](Item it) {
    items.push_back(std::move(it));
    return items.size() - 1;
  };
  auto body = [&](double w, double h, double r, double d) {
    Item it;
    it.mesh = roundedSlab(w, h, r, d);
    return push(std::move(it));
  };
  auto screen = [&](double w, double h, double r) {
    Item it;
    it.kind = Item::Screen;
    it.mesh = plane(w, h, r);
    return push(std::move(it));
  };

  body(CW, CH_, R, DEPTH);
  items[screen(CW - 0.004, CH_ - 0.004, R - 0.002)].pos.z = FRONT + 0.0008;
  // 浅色：地面上一团软影子
  if (look == "light") {
    Item f = softShadow(CW * 1.1, CW * 0.32, CW * 0.16, 0.18, 0.32);
    f.flat = true;
    f.onBoard = false;
    f.pos = {0.12, -CH_ / 2 - 0.45, 0.05};
    push(std::move(f));
  }

  // 聚光、放大镜、分层浮起：每处重点剪成一块单独的板
  if (choreo_.usesLayers()) {
    for (size_t fi = 0; fi < plan.focus.size(); fi++) {
      const auto& b = plan.focus[fi].box;
      if (b.size() != 4) continue;
      const double lw = b[2] * CW, lh = b[3] * CH_;
      if (lw < 0.03 || lh < 0.03) continue;  // 小得放不下圆角的不单独浮起
      Layer l;
      l.box = b;
      l.focus = fi;
      l.body = body(lw, lh, 0.012, 0.008);
      l.screen = screen(lw - 0.002, lh - 0.002, 0.011);
      Item& s = items[l.screen];
      for (int k = 0; k < 2; k++) {
        s.uvScale[k] = float(b[2 + k]);
        s.uvOffset[k] = float(b[k]);
      }
      Item sh = softShadow(lw, lh, 0.012, 0.02, 0.55);
      sh.opacity = 0;
      l.shadow = push(std::move(sh));
      l.dim = 0;
      if (choreo_.style == "spot") {
        Item d = dimPlane(b, plan.aspect(), CH_);
        d.pos.z = FRONT + 0.0045;
        d.opacity = 0;
        l.dim = push(std::move(d));
      }
      layers_.push_back(l);
    }
  }

  // 点击光圈
  for (const auto& c : plan.clicks) {
    Item r = ringPlane();
    r.pos = {(c.u - 0.5) * CW, (0.5 - c.v) * CH_, FRONT + 0.003};
    r.opacity = 0;
    rings_.push_back({push(std::move(r)), c.t});
  }
}

Vec3 Stage::layerHome(const std::vector<double>& b) const {
  return {(b[0] + b[2] / 2 - 0.5) * CW, (0.5 - b[1] - b[3] / 2) * CH_, FRONT + 0.002};
}

Lens Stage::update(double t) {
  const Moment m = choreo_.at(t);
  const View& w = m.view;
  bob = m.bob;
  std::optional<Vec3> focusAt;
  for (const Layer& l : layers_) {
    const Vec3 home = layerHome(l.box);
    const LayerState& st = m.layers[l.focus];
    const Vec3 at{home.x * (1 - st.pull), home.y * (1 - st.pull), home.z + st.lift};
    Item &b = items[l.body], &s = items[l.screen], &sh = items[l.shadow];
    b.pos = at;
    s.pos = {at.x, at.y, at.z + 0.0046};
    b.sx = b.sy = s.sx = s.sy = st.scale;
    if (l.dim) items[l.dim].opacity = st.dim;
    if (m.focusLayer == int(l.focus)) focusAt = Vec3{at.x, at.y + bob, at.z};
    // 光从左上前方来：影子往右下挪，块越高影子越远、越淡、越大
    sh.pos = {at.x + st.lift * 0.22, at.y - st.lift * 0.3, FRONT + 0.0012};
    sh.sx = sh.sy = st.scale * (1 + st.lift * 1.2);
    sh.opacity = std::min(1.0, st.lift / 0.02) * std::max(0.25, 1 - st.lift * 1.5);
  }
  for (const Ring& r : rings_) {
    Item& it = items[r.item];
    const double q = (t - r.t) / 0.6;
    if (q < 0 || q > 1) {
      it.opacity = 0;
      continue;
    }
    it.sx = it.sy = lerpd(0.008, 0.07, smooth(q)) * 2;
    it.opacity = 0.95 * std::pow(1 - q, 1.4);
  }

  // 镜头：看画面上 (u, v) 这一点，从 yaw、pitch 的方向，距离按推近倍数
  Lens lens;
  lens.look = {(w.u - 0.5) * CW, (0.5 - w.v) * CH_ + bob, FRONT};
  // 先绕 X 轴抬头（pitch），再绕 Y 轴转（yaw）
  const Vec3 up{0, std::sin(w.pitch), std::cos(w.pitch)};
  const Vec3 dir{up.z * std::sin(w.yaw), up.y, up.z * std::cos(w.yaw)};
  const double dist = 3.25 / w.Z;
  lens.pos = add(lens.look, dir, dist);
  lens.focus = focusAt ? len(add(lens.pos, *focusAt, -1)) : dist;
  static const double base[] = {0.012, 0.022, 0.035};
  lens.blur = base[ampNames.at(plan_.amp)] * (choreo_.style == "push" ? 0.3 : 1);
  lens.roll = w.roll;
  return lens;
}

Camera Stage::place(const Lens& lens, double ax, double ay) {
  auto basis = [](Vec3 from, Vec3 to, Vec3& r, Vec3& u) {
    const Vec3 f = unit(add(to, from, -1));
    r = unit(cross(f, {0, 1, 0}));
    u = cross(r, f);
    return f;
  };
  Vec3 r, u;
  const Vec3 f = basis(lens.pos, lens.look, r, u);
  const Vec3 target = add(lens.pos, f, lens.focus);
  Camera c;
  c.eye = add(add(lens.pos, r, ax * lens.blur), u, ay * lens.blur);
  const Vec3 f2 = basis(c.eye, target, r, u);
  const double cs = std::cos(lens.roll), sn = std::sin(lens.roll);
  c.right = add({r.x * cs, r.y * cs, r.z * cs}, u, sn);
  c.up = add({u.x * cs, u.y * cs, u.z * cs}, r, -sn);
  c.back = {-f2.x, -f2.y, -f2.z};
  return c;
}
