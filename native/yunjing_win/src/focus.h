#pragma once
#include "media.h"
#include "plan.h"

/// 截图里字、图标挤在一起的块，取最大的几块。全是规则，不用 AI。和 Mac 版的 Focus.swift 对应。
std::vector<Plan::Focus> findBlocks(const Image& img, double zmax, int most = 3);
