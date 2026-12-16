#pragma once
#include "motion.h"

// 3D 摄影棚：一块画面板（薄板 + 画面），按样式加上浮起的块、压暗罩、点击光圈；每一刻摆好镜头。
// 和 Mac 版的 Stage.swift 对应。这里只管“有什么、摆在哪”，怎么画在 render.cpp。

struct Vec3 {
  double x = 0, y = 0, z = 0;
};

struct Vertex {
  float p[3], n[3], uv[2];
};
struct Mesh {
  std::vector<Vertex> v;
  std::vector<uint32_t> i;
};
/// 一张只有深浅的图（软影子、压暗罩、光圈）。
struct MaskImage {
  int w = 0, h = 0;
  std::vector<float> a;
};

struct Item {
  enum Kind { Body, Screen, Mask } kind = Body;
  Mesh mesh;
  MaskImage mask;
  float color[3] = {0, 0, 0};       // Mask 用，线性
  float uvScale[2] = {1, 1}, uvOffset[2] = {0, 0};  // Screen 用：取画面的哪一块
  int order = 0;                    // Mask 用：先画小的
  bool onBoard = true;              // 跟着画面板上下浮
  bool flat = false;                // 平躺在地上
  Vec3 pos;
  double sx = 1, sy = 1;
  double opacity = 1;
};

struct Lens {
  Vec3 pos, look;
  double focus = 1, blur = 0, roll = 0;
};

/// 相机：位置和三个方向。
struct Camera {
  Vec3 eye, right, up, back;
};

class Stage {
 public:
  explicit Stage(const Plan& plan);

  /// 摆好 t 秒时的场景，返回这一刻的镜头。
  Lens update(double t);
  /// 把镜头摆到 lens，再按光圈上的一点 (ax, ay) 挪一下：对焦面上的东西不动，前后的就虚了。
  static Camera place(const Lens& lens, double ax, double ay);

  std::string look;
  std::vector<Item> items;
  double bob = 0;
  static constexpr double kHalfFovTan = 18.0 / 50.0;  // 50 毫米镜头，按横向算

 private:
  struct Layer {
    size_t body, screen, shadow, dim;
    std::vector<double> box;
    size_t focus;
  };
  struct Ring {
    size_t item;
    double t;
  };
  Vec3 layerHome(const std::vector<double>& b) const;

  const Plan& plan_;
  Choreo choreo_;
  double CH_;
  std::vector<Layer> layers_;
  std::vector<Ring> rings_;
};
