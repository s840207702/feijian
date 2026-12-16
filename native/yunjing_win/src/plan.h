#pragma once
#include "common.h"

/// 一次运镜的方案，字段和 Mac 版一样（见 native/yunjing/README.md），两边的方案文件可以互相用。
struct Plan {
  struct Focus {
    double t = 0, u = 0, v = 0, zoom = 1;
    std::vector<double> box;  // [左, 上, 宽, 高]；空的就是没有
    bool hasBox() const { return box.size() == 4; }
  };
  struct Click {
    double t = 0, u = 0, v = 0;
  };

  std::string source;
  std::string kind;  // image 或 video
  int width = 0, height = 0;
  double duration = 0;
  int fps = 30;
  std::vector<double> timeMap;  // 空的就是 1:1
  bool hasTimeMap = false;
  std::vector<Focus> focus;
  std::vector<Click> clicks;
  bool hasClicks = false;
  std::string style = "侧滑", amp = "轻", curve = "自动", look = "深色";

  double aspect() const { return double(width) / double(height); }
  int frameCount() const { return int(std::round(duration * fps)); }

  static Plan fromJson(const std::string& text);
  std::string json(bool pretty) const;
};

// 中文名 → 内部名
extern const std::map<std::string, std::string> styleNames;
extern const std::map<std::string, int> ampNames;
extern const std::map<std::string, std::string> curveNames;
extern const std::map<std::string, std::string> lookNames;
std::string resolvedCurve(const Plan& p);

template <class V>
void checkChoice(const std::string& v, const std::map<std::string, V>& table, const std::string& what) {
  if (table.count(v)) return;
  std::string all;
  for (const auto& [k, _] : table) all += (all.empty() ? "" : "、") + k;
  throw UsageError{what + "只能是：" + all + "（收到“" + v + "”）"};
}
