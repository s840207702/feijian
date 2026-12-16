#pragma once
#include <functional>

#include "plan.h"

struct VideoPlan {
  Plan plan;
  std::vector<std::string> log;
};

/// 分析录屏，做出方案（全是规则，不用 AI）。和 Mac 版的 Analyze.swift 对应：改一边时另一边也要改。
VideoPlan analyzeVideo(const std::string& ffmpeg, const std::string& ffprobe, const std::string& path,
                       const std::function<void(double)>& progress);
