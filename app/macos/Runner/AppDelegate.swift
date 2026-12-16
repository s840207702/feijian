import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// 退出时结束非剪启动的子进程（Codex / Claude Code / Gemini 出方案、出图，ffmpeg 等），连同它们的子进程，
  /// 免得退出后还在后台用掉订阅额度。Dart 那边也会做一次，这里兜底。
  override func applicationWillTerminate(_ notification: Notification) {
    let script = """
      me=$$
      kill_tree() { for c in $(pgrep -P "$1"); do kill_tree "$c"; done; [ "$1" != "$me" ] && kill -TERM "$1" 2>/dev/null; }
      for c in $(pgrep -P \(ProcessInfo.processInfo.processIdentifier)); do [ "$c" != "$me" ] && kill_tree "$c"; done
      exit 0
      """
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    task.arguments = ["-c", script]
    try? task.run()
    task.waitUntilExit()
    super.applicationWillTerminate(notification)
  }
}
