#pragma once
#include "plan.h"

// 镜头怎么动，和 Mac 版的 Motion.swift、Choreo.swift 一一对应：改一边时另一边也要改。

double clampd(double x, double a = 0, double b = 1);
double lerpd(double a, double b, double p);
double smooth(double x);
double curveValue(const std::string& name, double p);

/// 一个镜头：看画面上 (u, v) 这一点，推近 Z 倍，从左右 yaw、上下 pitch 的方向看（弧度）。
struct View {
  double u = 0.5, v = 0.5, Z = 1, yaw = 0, pitch = 0, roll = 0;
};

struct Key {
  double t;
  View view;
  std::string curve;  // move：用户选的曲线；drift：匀速慢移
};

/// 幅度三档：转多少角度、最近推多近。
struct Amp {
  double tilt, push, zmax;
  explicit Amp(int level);
  double z(double raw) const { return std::min(zmax, 1 + std::max(0.0, raw - 1) * push); }
};

struct Motion {
  std::vector<Key> keys;
  std::vector<std::pair<double, double>> spans;
  std::string userCurve = "soft";

  View viewAt(double t) const;
  double active(size_t k, double t, double fade = 0.6) const;
};

Motion buildMotion(const Plan& plan);
std::vector<Plan::Focus> spreadFocus(std::vector<Plan::Focus> blocks, double duration);

/// 一块重点此刻的样子：浮起多高、放大多少倍、往中心挪几成、别处压暗多少。
struct LayerState {
  double lift = 0, scale = 1, pull = 0, dim = 0;
};

struct Moment {
  View view;
  double bob = 0;
  std::vector<LayerState> layers;
  int focusLayer = -1;
};

struct Choreo {
  const Plan& plan;
  Motion motion;
  std::string style;
  Amp amp;

  explicit Choreo(const Plan& p);
  bool usesLayers() const { return style == "spot" || style == "magnify" || style == "explode"; }
  Moment at(double t) const;
};

std::string previewJson(const Plan& plan, int fps);
