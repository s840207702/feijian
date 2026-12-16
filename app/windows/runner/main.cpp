#include <flutter/dart_project.h>
#include <flutter/flutter_engine.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <algorithm>

#include "flutter_window.h"
#include "update_apply.h"
#include "utils.h"

namespace {

// AI 在后台调用非剪（见 app/lib/src/agent/agent_main.dart）。
bool ForAgent(const std::vector<std::string>& args) {
  return std::any_of(args.begin(), args.end(), [](const std::string& a) {
    return a == "--mcp" || a == "--call" || a == "--tools";
  });
}

void RunMessageLoop() {
  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // 一键更新：旧版退出后由新版来换文件，不开窗口。
  if (RunUpdateApply()) return EXIT_SUCCESS;

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  const bool for_agent = ForAgent(command_line_arguments);

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  // AI 调用时标准输入输出是它接好的管道，不去碰。
  if (!for_agent && !::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  if (for_agent) {
    // 只跑程序，不开窗口；做完（或者那边关了）由 Dart 那边退出。
    // 插件（拖放、打开网页）都是给窗口用的，不装。
    flutter::FlutterEngine engine(project);
    if (!engine.Run()) return EXIT_FAILURE;
    RunMessageLoop();
    return EXIT_SUCCESS;
  }

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(520, 590);
  if (!window.Create(L"\u975E\u4E28\u526A", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  RunMessageLoop();

  // 软件自己退出时（一键更新的“重新打开”）窗口还在：先把它关好，不然收尾时会崩，
  // 系统还要花几秒记下来才放它走。点 × 关掉的，到这里窗口已经没了，不受影响。
  window.Destroy();

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
