#pragma once
#include "common.h"

/// MacImage：和 Mac 缩图片的办法一样（Lanczos2，两头的像素对齐），截图找重点才会和 Mac 版选中同样的几块。
/// Lanczos5：和 Mac 缩视频帧的办法一样。
enum class Kernel { MacImage, Lanczos5 };

/// 单通道缩图（缩小时先滤波）。
std::vector<float> resample(const std::vector<float>& src, int sw, int sh, int dw, int dh, Kernel k);
std::vector<uint8_t> resample8(const std::vector<uint8_t>& src, int sw, int sh, int dw, int dh, Kernel k);
