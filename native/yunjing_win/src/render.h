#pragma once
#include <functional>

#include "media.h"
#include "stage.h"

/// 用 Windows 自带的 Direct3D 11 画。有独立显卡用独立显卡，没有能用的显卡时退到系统自带的软件画法（慢，但能出）。
class Renderer {
 public:
  Renderer(Stage& stage, int width, int height, int samples);
  ~Renderer();

  void setImage(const Image& img);
  void setVideoFrame(const YuvFrame& f);

  /// 画第 t 秒这一帧。画好的帧按顺序交给 sink（RGBA，不预乘）；显卡和编码错开干活，所以会晚两帧。
  void frame(double t, int fps);
  /// 把还没交出去的都交出去。
  void finish();
  std::function<void(const std::vector<uint8_t>&)> sink;
  std::string adapterName;

 private:
  struct Impl;
  std::unique_ptr<Impl> d_;
};
