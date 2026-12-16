#pragma once
#include "process.h"

/// 一张图：RGBA，8 位，标准 sRGB，颜色已乘过透明度。
struct Image {
  int w = 0, h = 0;
  std::vector<uint8_t> px;
};

bool isImageFile(const std::string& path);
/// 读截图（系统自带的解码，HEIC、WebP 看系统装没装扩展）。longest > 0 时最长边缩到这么大。
Image loadImage(const std::string& path, int longest = 0);
/// 图里记的方向（EXIF 1～8，loadImage 已经按它摆正）；没记的是 1。
int imageOrientation(const std::string& path);
void savePng(const Image& img, const std::string& path);

struct VideoInfo {
  int w = 0, h = 0;
  double duration = 0;      // 画面多长（音轨常比画面长，不按整个文件算）；文件里没写时是 0，读完才知道
  double fileDuration = 0;  // 整个文件多长
  double fps = 30;
  bool fullChroma = false;  // 4:4:4 或 RGB
  std::string inMatrix;     // 没标的时候按高清的规矩猜
};
VideoInfo videoInfo(const std::string& ffprobe, const std::string& path);

/// 解码出来的一帧：三个平面，BT.709，普通范围（16～235）。
struct YuvFrame {
  int w = 0, h = 0, cw = 0, ch = 0;
  double pts = 0;
  std::vector<uint8_t> px;  // Y、U、V 依次排
  const uint8_t* y() const { return px.data(); }
  const uint8_t* u() const { return px.data() + size_t(w) * h; }
  const uint8_t* v() const { return u() + size_t(cw) * ch; }
};

/// 用 ffmpeg 按顺序解码，每帧带着自己的时间。
class Decoder {
 public:
  /// select：ffmpeg 的 select 表达式，空的就是每帧都要；longest > 0 时最长边缩到这么大。
  Decoder(const std::string& ffmpeg, const std::string& path, const VideoInfo& info, const std::string& select, int longest);
  bool next(YuvFrame& f);
  std::string errorText() { return child_->errorText(); }
  /// 读完以后问：是不是半路读坏的（文件没录完、没拷完），不是正常结尾。
  bool damaged() {
    child_->wait();
    return damaged_;
  }

 private:
  int w_, h_;
  bool full_, damaged_ = false;
  std::mutex m_;
  std::condition_variable cv_;
  std::deque<double> pts_;
  bool done_ = false;
  std::unique_ptr<Child> child_;  // 放最后：先关它，再拆上面那些
};

/// 读到的最后一帧离画面该结束的地方还差一截、而且文件是坏的：抛错。
void checkComplete(Decoder& dec, double last, double duration);

/// 按时间顺序取视频帧：要第 t 秒的画面，取不晚于 t 的最后一帧（快进时跳过中间的帧）。
class FrameReader {
 public:
  FrameReader(const std::string& ffmpeg, const std::string& path, const VideoInfo& info) : dec_(ffmpeg, path, info, "", 4096) {}
  /// 画面换了返回新的一帧，没换返回 nullptr。
  const YuvFrame* at(double t);
  /// 出完以后问一句：要到第 t 秒，真读到那里了吗。半路读坏的抛错，不拿最后一帧一直充数。
  void check(double t);

 private:
  Decoder dec_;
  YuvFrame current_, pending_;
  bool hasPending_ = false, ended_ = false, started_ = false;
};
