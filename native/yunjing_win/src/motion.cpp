#include "motion.h"

#include "json.h"

double clampd(double x, double a, double b) { return std::max(a, std::min(b, x)); }
double lerpd(double a, double b, double p) { return a + (b - a) * p; }
/// 两头都慢的平滑（五次）。
double smooth(double x) {
  x = clampd(x);
  return x * x * x * (x * (6 * x - 15) + 10);
}

double curveValue(const std::string& name, double p) {
  if (p <= 0) return 0;
  if (p >= 1) return 1;
  if (name == "out") return (1 - std::pow(2, -9 * p)) / (1 - std::pow(2, -9));
  if (name == "spring") return 1 - std::exp(-5.2 * p) * std::cos(9.5 * p) * (1 - p * 0.15);
  if (name == "linear") return p;
  return smooth(p);
}

Amp::Amp(int level) {
  static const double T[] = {0.55, 1.0, 1.7}, P[] = {0.65, 1.0, 1.35}, Z[] = {1.45, 1.8, 2.4};
  tilt = T[level];
  push = P[level];
  zmax = Z[level];
}

View Motion::viewAt(double t) const {
  if (keys.empty()) return {};
  if (t <= keys.front().t) return keys.front().view;
  for (size_t j = 1; j < keys.size(); j++) {
    if (t >= keys[j].t) continue;
    const Key &a = keys[j - 1], &b = keys[j];
    const double raw = (t - a.t) / std::max(1e-6, b.t - a.t);
    const double p = curveValue(b.curve == "move" ? userCurve : b.curve == "drift" ? "linear" : b.curve, raw);
    View v;
    v.u = lerpd(a.view.u, b.view.u, p);
    v.v = lerpd(a.view.v, b.view.v, p);
    v.Z = std::exp(lerpd(std::log(a.view.Z), std::log(b.view.Z), p));
    v.yaw = lerpd(a.view.yaw, b.view.yaw, p);
    v.pitch = lerpd(a.view.pitch, b.view.pitch, p);
    v.roll = lerpd(a.view.roll, b.view.roll, p);
    return v;
  }
  return keys.back().view;
}

double Motion::active(size_t k, double t, double fade) const {
  if (k >= spans.size()) return 0;
  const auto [a, b] = spans[k];
  return smooth((t - a) / fade) * (1 - smooth((t - (b - fade)) / fade));
}

static View mk(double Z, double yaw = 0, double pitch = 0, double roll = 0) { return {0.5, 0.5, Z, yaw, pitch, roll}; }

Motion buildMotion(const Plan& plan) {
  const std::string style = styleNames.at(plan.style);
  const Amp amp(ampNames.at(plan.amp));
  const auto& focus = plan.focus;
  Motion m;
  m.userCurve = curveNames.at(resolvedCurve(plan));
  const double T = plan.duration;
  const double move = 1.1;                       // 一次推移用多久
  const double lead = 0.35;                      // 提前一点起步，到位时动作刚好发生
  const double back = std::min(1.8, T * 0.25);   // 收尾退回整屏用多久

  for (size_t k = 0; k < focus.size(); k++) {
    const double end = k + 1 < focus.size() ? focus[k + 1].t : T - back;
    m.spans.push_back({focus[k].t, std::max(focus[k].t + 0.5, end)});
  }

  const View full;
  const double A = amp.tilt;
  auto at = [&](const Plan::Focus& f, double yaw, double pitch, double zk = 1) {
    return View{f.u, f.v, std::max(1.0, amp.z(f.zoom) * zk), yaw, pitch, 0};
  };
  auto side = [](size_t k) { return k % 2 == 0 ? 1.0 : -1.0; };

  /// 通用：开头整屏 → 依次推到每处（中间慢慢再推近 3%）→ 收尾退回。
  struct Walk {
    View start;
    double yaw = 0, pitch = 0;  // yaw 左右交替
    double zk = 1, moveTime = 1.1;
    std::string curve = "move";
    View endView;
    double startAt = 0;
  };
  auto walk = [&](const Walk& w) {
    std::vector<Key> keys{{w.startAt, w.start, "drift"}};
    View last = w.start;
    for (size_t k = 0; k < focus.size(); k++) {
      const double t0 = std::max(keys.back().t + 0.05, focus[k].t - lead);
      View v = at(focus[k], side(k) * w.yaw, w.pitch, w.zk);
      keys.push_back({t0, last, "drift"});
      keys.push_back({t0 + w.moveTime, v, w.curve});
      v.Z *= 1.03;
      last = v;
    }
    keys.push_back({std::max(keys.back().t + 0.05, T - back), last, "drift"});
    keys.push_back({T, w.endView, w.curve});
    m.keys = keys;
  };

  if (style == "slide") {
    walk({full, 0.38 * A, 0.12 * A, 1, move, "move", mk(0.97, 0.08 * A, 0.03 * A)});
  } else if (style == "rise") {
    // 开场画面平躺，镜头落下来，画面立起；之后像侧滑但角度小
    const View lying = mk(0.8, 0, 1.2), up = mk(0.98, 0, 0.1 * A);
    std::vector<Key> keys{{0, lying, "drift"}, {0.25, lying, "drift"}, {2.3, up, "move"}};
    walk({up, 0.18 * A, 0.08 * A, 1, move, "move", full, 2.3});
    keys.insert(keys.end(), m.keys.begin() + 1, m.keys.end());
    m.keys = keys;
  } else if (style == "float") {
    // 推得浅，角度一直轻轻摆
    walk({mk(0.95), 0, 0, 0.75, 1.8, "move", mk(0.95)});
  } else if (style == "reveal") {
    // 开场贴近第一处，慢慢退开转成斜角；之后像侧滑
    if (!focus.empty()) {
      const auto& f0 = focus.front();
      const View close{f0.u, f0.v, std::max(2.6, amp.z(f0.zoom) * 1.8), 0.04, 0.02, 0};
      const View wide = mk(0.88, 0.5 * A, 0.2 * A, 0.02);
      std::vector<Key> keys{{0, close, "drift"}, {0.5, close, "drift"}, {std::min(4.0, T * 0.6), wide, "out"}};
      const double after = keys.back().t + 0.5;
      View last = wide;
      size_t k = 0;
      for (size_t i = 1; i < focus.size(); i++) {
        if (focus[i].t <= after) continue;
        const double t0 = focus[i].t - lead;
        keys.push_back({t0, last, "drift"});
        View v = at(focus[i], -side(k) * 0.3 * A, 0.1 * A);
        keys.push_back({t0 + move, v, "move"});
        v.Z *= 1.03;
        last = v;
        k++;
      }
      keys.push_back({T, last.Z > 1.05 ? wide : last, k == 0 ? "drift" : "move"});
      m.keys = keys;
    } else {
      m.keys = {{0, mk(1.6), "drift"}, {T, mk(0.9, 0.5 * A, 0.2 * A), "out"}};
    }
  } else if (style == "spot") {
    // 推得浅，重点靠压暗和浮起
    walk({mk(0.96, 0.1 * A, 0.05 * A), 0.13 * A, 0.06 * A, 0.72, move, "move", mk(0.96, -0.08 * A, 0.05 * A)});
  } else if (style == "magnify") {
    // 镜头几乎不动，慢慢摆；重点那块自己飞出来
    m.keys = {{0, mk(0.93, 0.16 * A, 0.06 * A), "drift"}, {T, mk(0.96, -0.08 * A, 0.05 * A), "soft"}};
  } else if (style == "explode") {
    m.keys = {{0, mk(0.92, 0.62 * A, 0.3 * A), "drift"}, {T, mk(1.0, 0.42 * A, 0.24 * A), "soft"}};
  } else if (style == "whip") {
    // 停住看一处，0.35 秒甩到下一处
    walk({mk(0.95, 0.4 * A, 0.14 * A), 0.31 * A, 0.1 * A, 1.1, 0.35, "soft", mk(0.97, 0.38 * A, 0.14 * A)});
  } else if (style == "jump") {
    // 到点硬切一个角度，每个镜头里慢慢推 6%
    static const double ang[][2] = {{-0.18, 0.05}, {0.24, 0.1}, {0.05, 0.02}, {-0.28, 0.08}};
    std::vector<View> views{mk(0.95, 0.32 * A, 0.08 * A)};
    std::vector<double> times{0};
    for (size_t k = 0; k < focus.size(); k++) {
      views.push_back(at(focus[k], ang[k % 4][0] * A, ang[k % 4][1] * A, 1.1));
      times.push_back(std::max(times.back() + 0.6, focus[k].t));
    }
    views.push_back(mk(0.9, -0.3 * A, 0.1 * A));
    times.push_back(std::max(times.back() + 0.6, T - back));
    for (size_t k = 0; k < views.size(); k++) {
      View v = views[k];
      m.keys.push_back({times[k] + (k == 0 ? 0 : 0.001), v, "drift"});
      v.Z *= 1.06;
      m.keys.push_back({k + 1 < times.size() ? times[k + 1] : T, v, "drift"});
    }
  } else {
    walk({full, 0, 0, 1, move, "move", full});
  }
  // 关键镜头时间必须递增
  for (size_t i = 1; i < m.keys.size(); i++) {
    if (m.keys[i].t <= m.keys[i - 1].t) m.keys[i].t = m.keys[i - 1].t + 0.001;
  }
  return m;
}

/// 截图没有时间：几处重点平均排开。
std::vector<Plan::Focus> spreadFocus(std::vector<Plan::Focus> blocks, double duration) {
  if (blocks.empty()) return blocks;
  const double slot = (duration - 3.2) / double(blocks.size());
  for (size_t k = 0; k < blocks.size(); k++) blocks[k].t = 1.4 + double(k) * slot;
  return blocks;
}

Choreo::Choreo(const Plan& p) : plan(p), motion(buildMotion(p)), style(styleNames.at(p.style)), amp(ampNames.at(p.amp)) {}

Moment Choreo::at(double t) const {
  const double A = amp.tilt, T = plan.duration;
  Moment r;
  r.view = motion.viewAt(t);
  if (style == "float") {
    // 一直轻轻摆，画面本身也上下浮
    const double on = smooth(t / 1.2) * (1 - smooth((t - (T - 1.4)) / 1.2));
    r.view.yaw += on * 0.21 * A * std::sin(t / 7 * 2 * kPi);
    r.view.pitch += on * 0.13 * A * (0.7 + 0.4 * std::sin(t / 9 * 2 * kPi + 1));
    r.bob = on * 0.012 * std::sin(t / 5 * 2 * kPi);
  }
  r.layers.resize(plan.focus.size());
  if (!usesLayers()) return r;
  for (size_t k = 0; k < plan.focus.size(); k++) {
    const auto& f = plan.focus[k];
    if (!f.hasBox()) continue;
    LayerState& l = r.layers[k];
    if (style == "explode") {
      const double on = motion.active(k, t, 0.9);
      l.lift = curveValue("spring", on) * (0.16 + 0.06 * double(k % 2)) * A;
    } else if (style == "spot") {
      const double on = motion.active(k, t);
      l.lift = 0.06 * curveValue("out", on);
      l.dim = 0.85 * on;
    } else {
      const auto [a, e] = motion.spans[k];
      const double p = curveValue("spring", clampd((t - a) / 0.9)) * (1 - smooth((t - (e - 0.55)) / 0.55));
      const double sc = std::min(1.9, 0.62 / std::max(f.box[2], f.box[3] * 0.9));
      l.scale = 1 + (sc - 1) * p;
      l.pull = 0.75 * p;
      l.lift = 0.42 * p;
      if (p > 0.05) r.focusLayer = int(k);
    }
  }
  return r;
}

/// 取景器要的数据，格式和 Mac 版一样：每帧 [u, v, Z, yaw, pitch, roll, bob]，
/// 有浮起的重点时后面跟每块的 [lift, scale, pull, dim]。
std::string previewJson(const Plan& plan, int fps) {
  const Choreo ch(plan);
  const int n = int(std::round(plan.duration * fps));
  std::string o = "{\"plan\":" + plan.json(false) + ",\"fps\":" + std::to_string(fps) +
                  ",\"layers\":" + (ch.usesLayers() ? "true" : "false") + ",\"frames\":[";
  auto r4 = [](double x) { return jsonNumber(std::round(x * 10000) / 10000); };
  for (int f = 0; f < n; f++) {
    const Moment m = ch.at(double(f) / fps);
    o += f ? ",[" : "[";
    o += r4(m.view.u) + "," + r4(m.view.v) + "," + r4(m.view.Z) + "," + r4(m.view.yaw) + "," + r4(m.view.pitch) + "," +
         r4(m.view.roll) + "," + r4(m.bob);
    if (ch.usesLayers()) {
      for (const LayerState& l : m.layers) o += "," + r4(l.lift) + "," + r4(l.scale) + "," + r4(l.pull) + "," + r4(l.dim);
    }
    o += "]";
  }
  return o + "]}";
}
