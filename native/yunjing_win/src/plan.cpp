#include "plan.h"

#include "json.h"

const std::map<std::string, std::string> styleNames = {
    {"平推", "push"},  {"侧滑", "slide"},     {"立起", "rise"},        {"悬浮", "float"}, {"拉远揭示", "reveal"},
    {"聚光", "spot"},  {"放大镜", "magnify"}, {"分层浮起", "explode"}, {"甩镜", "whip"},  {"跳切", "jump"},
};
const std::map<std::string, int> ampNames = {{"轻", 0}, {"中", 1}, {"强", 2}};
const std::map<std::string, std::string> curveNames = {
    {"柔和", "soft"}, {"利落", "out"}, {"弹性", "spring"}, {"匀速", "linear"}, {"甩", "whip"}};
const std::map<std::string, std::string> lookNames = {{"深色", "dark"}, {"浅色", "light"}, {"透明", "clear"}};

/// 节奏选“自动”（默认）时每种样式用的节奏：各配最顺的那种。
static const std::map<std::string, std::string> styleCurves = {
    {"平推", "柔和"}, {"侧滑", "柔和"},   {"立起", "利落"},     {"悬浮", "柔和"}, {"拉远揭示", "柔和"},
    {"聚光", "利落"}, {"放大镜", "柔和"}, {"分层浮起", "弹性"}, {"甩镜", "甩"},   {"跳切", "柔和"},
};

std::string resolvedCurve(const Plan& p) {
  if (p.curve != "自动") return p.curve;
  const auto it = styleCurves.find(p.style);
  return it == styleCurves.end() ? "柔和" : it->second;
}

namespace {
double num(const Json& j, const char* key) {
  const Json* v = j.get(key);
  if (!v || v->type != Json::Number) throw UsageError{std::string("方案里缺 ") + key + "，或者不是数字"};
  return v->n;
}
std::string text(const Json& j, const char* key) {
  const Json* v = j.get(key);
  if (!v || v->type != Json::String) throw UsageError{std::string("方案里缺 ") + key};
  return v->s;
}
}  // namespace

Plan Plan::fromJson(const std::string& t) {
  const Json j = Json::parse(t);
  Plan p;
  p.source = text(j, "source");
  p.kind = text(j, "kind");
  p.width = int(num(j, "width"));
  p.height = int(num(j, "height"));
  p.duration = num(j, "duration");
  p.fps = int(num(j, "fps"));
  if (p.width < 1 || p.height < 1 || p.fps < 1 || p.duration <= 0 || p.duration > 24 * 3600) {
    throw UsageError{"方案里的尺寸、时长或帧率不对"};
  }
  if (const Json* m = j.get("timeMap")) {
    p.hasTimeMap = true;
    for (const Json& x : m->a) p.timeMap.push_back(x.n);
  }
  if (const Json* fs = j.get("focus")) {
    for (const Json& f : fs->a) {
      Focus o;
      o.t = num(f, "t");
      o.u = num(f, "u");
      o.v = num(f, "v");
      o.zoom = num(f, "zoom");
      if (const Json* b = f.get("box")) {
        for (const Json& x : b->a) o.box.push_back(x.n);
      }
      p.focus.push_back(o);
    }
  } else {
    throw UsageError{"方案里缺 focus"};
  }
  if (const Json* cs = j.get("clicks")) {
    p.hasClicks = true;
    for (const Json& c : cs->a) p.clicks.push_back({num(c, "t"), num(c, "u"), num(c, "v")});
  }
  p.style = text(j, "style");
  p.amp = text(j, "amp");
  p.curve = text(j, "curve");
  p.look = text(j, "look");
  return p;
}

std::string Plan::json(bool pretty) const {
  const std::string nl = pretty ? "\n  " : "", in = pretty ? "\n    " : "", sp = pretty ? " " : "";
  auto list = [&](const std::vector<std::string>& items) {
    if (items.empty()) return std::string("[]");
    std::string o = "[";
    for (size_t i = 0; i < items.size(); i++) o += (i ? "," : "") + in + items[i];
    return o + nl + "]";
  };
  auto nums = [&](const std::vector<double>& v) {
    std::string o = "[";
    for (size_t i = 0; i < v.size(); i++) o += (i ? "," + sp : "") + jsonNumber(v[i]);
    return o + "]";
  };
  std::vector<std::pair<std::string, std::string>> f;
  f.push_back({"amp", jsonString(amp)});
  if (hasClicks) {
    std::vector<std::string> cs;
    for (const Click& c : clicks) {
      cs.push_back("{\"t\":" + sp + jsonNumber(c.t) + "," + sp + "\"u\":" + sp + jsonNumber(c.u) + "," + sp + "\"v\":" + sp +
                   jsonNumber(c.v) + "}");
    }
    f.push_back({"clicks", list(cs)});
  }
  f.push_back({"curve", jsonString(curve)});
  f.push_back({"duration", jsonNumber(duration)});
  std::vector<std::string> fs;
  for (const Focus& x : focus) {
    fs.push_back("{" + (x.box.empty() ? "" : "\"box\":" + sp + nums(x.box) + "," + sp) + "\"t\":" + sp + jsonNumber(x.t) + "," +
                 sp + "\"u\":" + sp + jsonNumber(x.u) + "," + sp + "\"v\":" + sp + jsonNumber(x.v) + "," + sp + "\"zoom\":" + sp +
                 jsonNumber(x.zoom) + "}");
  }
  f.push_back({"focus", list(fs)});
  f.push_back({"fps", std::to_string(fps)});
  f.push_back({"height", std::to_string(height)});
  f.push_back({"kind", jsonString(kind)});
  f.push_back({"look", jsonString(look)});
  f.push_back({"source", jsonString(source)});
  f.push_back({"style", jsonString(style)});
  if (hasTimeMap) f.push_back({"timeMap", nums(timeMap)});
  f.push_back({"width", std::to_string(width)});
  std::string o = "{";
  for (size_t i = 0; i < f.size(); i++) o += (i ? "," : "") + nl + jsonString(f[i].first) + ":" + sp + f[i].second;
  return o + (pretty ? "\n}" : "}");
}
