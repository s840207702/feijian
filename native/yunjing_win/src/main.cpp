#include <windows.h>
#include <shellapi.h>

#include <set>

#include "analyze.h"
#include "focus.h"
#include "media.h"
#include "motion.h"
#include "ocr.h"
#include "render.h"

// 运镜小程序的 Windows 版。命令、参数、输出和 Mac 版（native/yunjing）一样。

static const char* const usage =
    R"(运镜：把录屏或截图做成 3D 运镜视频。看哪里全靠规则（截图找字块；录屏追鼠标、看画面变化），不用 AI。

用法：
  yunjing plan <录屏或截图> [选项] [--out 方案.json]     只出方案：看哪几处、什么时候看。可以改完再交回来渲染
  yunjing render <录屏或截图 | 方案.json> --out 成片.mp4 [选项]
  yunjing preview <录屏或截图 | 方案.json> [选项] [--fps 30]   给取景器的数据：方案加每一帧镜头怎么摆（不渲染，很快）
  yunjing ocr <图> [<图> …]                       读图上的字（整理起名用）：每张图一行 JSON {"path", "lines"}

选项：
  --style  平推 | 侧滑 | 立起 | 悬浮 | 拉远揭示 | 聚光 | 放大镜 | 分层浮起 | 甩镜 | 跳切   （默认 侧滑）
  --amp    轻 | 中 | 强                     幅度：转多少角度、最近推多近（默认 轻）
  --curve  自动 | 柔和 | 利落 | 弹性 | 匀速 | 甩   镜头怎么过去（默认 自动：每种样式配最顺的）
  --look   深色 | 浅色 | 透明                透明时出 .mov（ProRes 4444，带透明通道）（默认 深色）
  --sec    秒数                             截图做多长（默认按重点数，6～10 秒）
  --size   1920x1080                        成片尺寸
  --samples 16                              每帧叠几次：越多景深、运动模糊越顺，越慢（预览可用 4）
  --plan   方案.json                         用改过的方案（看哪几处）渲染
  --retime yes                              截图的重点改过后，按现在的顺序重新排时间
  --ffmpeg 路径                              不给就找自己旁边和 PATH 里的
  --still  图.png                            截图带着“要转一下”的方向标记时，把摆正的图另存一份（取景器用；没有标记不写）

录屏先分析，每读一段打印一行“分析 0.123”；渲染时每完成一帧打印一行“进度 0.123”。)";

static void put(DWORD which, const std::string& s) {
  const HANDLE h = GetStdHandle(which);
  DWORD n = 0;
  if (GetConsoleMode(h, &n)) {  // 直接在命令行窗口里看：按窗口自己的编码写，中文不会乱
    const std::wstring w = toWide(s);
    WriteConsoleW(h, w.data(), DWORD(w.size()), &n, nullptr);
    return;
  }
  for (size_t at = 0; at < s.size(); at += n) {
    if (!WriteFile(h, s.data() + at, DWORD(std::min<size_t>(s.size() - at, 1 << 20)), &n, nullptr) || !n) return;
  }
}
static void say(const std::string& s) { put(STD_OUTPUT_HANDLE, s); }
static void warn(const std::string& s) { put(STD_ERROR_HANDLE, s); }
static std::string line(const char* what, double p) {
  char b[64];
  snprintf(b, sizeof b, "%s %.3f\n", what, p);
  return b;
}

struct Args {
  std::string cmd, input;
  std::optional<std::string> out;
  std::map<std::string, std::string> opts;

  explicit Args(std::vector<std::string> a) {
    if (a.empty() || a[0] == "-h" || a[0] == "--help" || a[0] == "help") throw UsageError{usage};
    cmd = a[0];
    if (cmd != "plan" && cmd != "render" && cmd != "preview") throw UsageError{"不认识的命令“" + cmd + "”\n\n" + usage};
    static const std::set<std::string> known = {"style", "amp", "curve", "look", "sec", "size", "samples", "plan", "ffmpeg", "fps", "retime", "still"};
    for (size_t i = 1; i < a.size(); i++) {
      if (a[i].rfind("--", 0) == 0) {
        if (i + 1 >= a.size()) throw UsageError{a[i] + " 后面要跟一个值"};
        if (a[i] == "--out") {
          out = a[++i];
          continue;
        }
        const std::string k = a[i].substr(2);
        if (!known.count(k)) throw UsageError{"不认识的选项 --" + k};
        opts[k] = a[++i];
      } else if (input.empty()) {
        input = a[i];
      } else {
        throw UsageError{"多了一个参数“" + a[i] + "”"};
      }
    }
    if (input.empty()) throw UsageError{std::string("要给一个录屏、截图或方案文件\n\n") + usage};
  }
  std::optional<std::string> opt(const char* k) const {
    const auto it = opts.find(k);
    return it == opts.end() ? std::nullopt : std::optional(it->second);
  }
  std::optional<double> number(const char* k) const {
    const auto s = opt(k);
    if (!s) return std::nullopt;
    char* e = nullptr;
    const double v = strtod(s->c_str(), &e);
    if (e == s->c_str() || *e || !(v > 0) || v > 86400) throw UsageError{"--" + std::string(k) + " 要是大于 0 的数（收到“" + *s + "”）"};
    return v;
  }
};

/// 截图做多长：没给就按重点数，6～10 秒。
static double imageSeconds(const Args& a, size_t spots) {
  return a.number("sec").value_or(std::min(10.0, std::max(6.0, 3.2 + 2.2 * double(spots))));
}

/// 按输入做方案：截图找字块；录屏追鼠标、看画面变化排镜头。
static Plan makePlan(const Args& a) {
  Plan plan;
  const bool inputIsPlan = lowerExt(a.input) == "json";
  const auto planPath = a.opt("plan") ? a.opt("plan") : inputIsPlan ? std::optional(a.input) : std::nullopt;
  if (planPath) {
    plan = Plan::fromJson(readFile(*planPath));
    if (!inputIsPlan) plan.source = a.input;
  } else if (isImageFile(a.input)) {
    const Image img = loadImage(a.input);
    if (const auto s = a.opt("still"); s && imageOrientation(a.input) != 1) savePng(loadImage(a.input, 1600), *s);
    const auto amp = a.opt("amp");
    const auto level = amp ? ampNames.find(*amp) : ampNames.end();
    const auto blocks = findBlocks(img, Amp(level == ampNames.end() ? 0 : level->second).zmax);
    plan.source = a.input;
    plan.kind = "image";
    plan.width = img.w;
    plan.height = img.h;
    plan.duration = imageSeconds(a, blocks.size());
    plan.focus = spreadFocus(blocks, plan.duration);
  } else {
    // 只出方案又没给 --out 时方案打在标准输出上，进度就改打到错误输出，免得混在一起
    const bool quiet = a.cmd != "render" && !a.out;
    const VideoPlan vp = analyzeVideo(findTool("ffmpeg", a.opt("ffmpeg")), findTool("ffprobe", a.opt("ffmpeg")), a.input,
                                      [quiet](double p) { quiet ? warn(line("分析", p)) : say(line("分析", p)); });
    for (const auto& l : vp.log) warn(l + "\n");
    plan = vp.plan;
  }
  plan.style = a.opt("style").value_or(plan.style);
  plan.amp = a.opt("amp").value_or(plan.amp);
  plan.curve = a.opt("curve").value_or(plan.curve);
  plan.look = a.opt("look").value_or(plan.look);
  checkChoice(plan.style, styleNames, "样式");
  checkChoice(plan.amp, ampNames, "幅度");
  if (plan.curve != "自动") checkChoice(plan.curve, curveNames, "曲线");
  checkChoice(plan.look, lookNames, "外观");
  if ((a.opt("retime") || (planPath && a.opt("sec"))) && plan.kind == "image") {
    // 截图的重点改过（取景器里点的），或给了新时长：按现在的顺序重新排时间，时长没给就按重点数定
    plan.duration = imageSeconds(a, plan.focus.size());
    plan.focus = spreadFocus(plan.focus, plan.duration);
  }
  std::stable_sort(plan.focus.begin(), plan.focus.end(), [](const auto& x, const auto& y) { return x.t < y.t; });
  return plan;
}

static void render(const Args& a, const Plan& plan) {
  if (!a.out) throw UsageError{"render 要用 --out 指定成片路径"};
  int W = 1920, H = 1080;
  if (const auto s = a.opt("size")) {
    char x = 0, tail = 0;
    if (sscanf_s(s->c_str(), "%d%c%d%c", &W, &x, 1, &H, &tail, 1) != 3 || x != 'x' || W < 64 || H < 64 || W > 8192 || H > 8192) {
      throw UsageError{"--size 写成 1920x1080 这样"};
    }
  }
  const int samples = std::clamp(int(a.number("samples").value_or(16)), 1, 256);
  const std::string ffmpeg = findTool("ffmpeg", a.opt("ffmpeg"));

  Stage stage(plan);
  Renderer r(stage, W, H, samples);
  std::unique_ptr<FrameReader> reader;
  if (plan.kind == "video") {
    reader = std::make_unique<FrameReader>(ffmpeg, plan.source, videoInfo(findTool("ffprobe", a.opt("ffmpeg")), plan.source));
  } else {
    r.setImage(loadImage(plan.source, 4096));  // 4096：4K 录屏、截图原样用
  }

  std::vector<std::string> enc{"-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgba", "-s", std::to_string(W) + "x" + std::to_string(H),
                               "-r", std::to_string(plan.fps), "-i", "-"};
  const std::vector<std::string> codec =
      plan.look == "透明"
          ? std::vector<std::string>{"-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", "-vendor", "apl0"}
          : std::vector<std::string>{"-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                                     "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"};
  enc.insert(enc.end(), codec.begin(), codec.end());
  enc.push_back(*a.out);
  Child ff(ffmpeg, enc, true, false);

  const int n = std::max(1, plan.frameCount());
  int written = 0;
  bool broken = false;
  r.sink = [&](const std::vector<uint8_t>& px) {
    if (broken) return;
    broken = !ff.write(px.data(), px.size());
    if (!broken) say(line("进度", double(++written) / n));
  };
  for (int f = 0; f < n && !broken; f++) {
    const double t = double(f) / plan.fps;
    if (reader) {
      const double st = plan.timeMap.empty() ? t : plan.timeMap[std::min<size_t>(f, plan.timeMap.size() - 1)];
      if (const YuvFrame* y = reader->at(st)) r.setVideoFrame(*y);
    }
    r.frame(t, plan.fps);
  }
  if (reader) reader->check(plan.timeMap.empty() ? plan.duration : plan.timeMap.back());
  r.finish();
  if (ff.wait() != 0 || broken) throw UsageError{"编码失败：" + ff.errorText().substr(0, 600)};
}

int wmain() {
  int n = 0;
  wchar_t** argv = CommandLineToArgvW(GetCommandLineW(), &n);
  std::vector<std::string> raw;
  for (int i = 1; i < n; i++) raw.push_back(toUtf8(argv[i]));
  try {
    if (!raw.empty() && raw[0] == "ocr") {
      runOcr(std::vector<std::string>(raw.begin() + 1, raw.end()), say);
      return 0;
    }
    const Args a(raw);
    const Plan plan = makePlan(a);
    if (a.cmd == "render") {
      render(a, plan);
      return 0;
    }
    std::string text;
    if (a.cmd == "preview") {
      text = previewJson(plan, std::clamp(int(a.number("fps").value_or(30)), 1, 60));
    } else {
      text = plan.json(true);
    }
    if (a.out) {
      writeFile(*a.out, text);
    } else {
      say(text + "\n");
    }
    return 0;
  } catch (const UsageError& e) {
    warn(e.message + "\n");
    return 2;
  } catch (const Failure& e) {
    warn("出错了：" + e.message + "\n");
    return 1;
  } catch (const std::exception& e) {
    warn(std::string("出错了：") + e.what() + "\n");
    return 1;
  }
}
