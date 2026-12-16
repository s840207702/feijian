import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// AI 在后台调用非剪时（`--mcp`、`--call`、`--tools`，见 app/lib/src/agent/）：不开窗口、不进程序坞、不抢焦点。
  static let headless = CommandLine.arguments.dropFirst().contains { headlessFlags.contains($0) }

  private static let headlessFlags: Set = ["--mcp", "--call", "--tools"]

  private static var activity: NSObjectProtocol?

  /// 后台那份请有窗口的那份到前面来（见 MainFlutterWindow），带上软件的位置，免得叫错装在别处的另一份。
  static let showWindow = Notification.Name("com.feige177.feijian.showWindow")

  static func main() {
    if headless {
      NSApplication.shared.setActivationPolicy(.prohibited)
      // 没有窗口的程序会被系统放慢，干活时要照常快。
      activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "AI 调用非剪")
    }
    _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return !AppDelegate.headless
  }

  /// 后台那份在系统眼里也是“正在运行的非剪”，用户双击图标时，系统会把“打开”交给它，而不是另开一份。
  /// 所以由它来：窗口已经开着就带到前面，没有就另开一份有窗口的。
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard AppDelegate.headless else { return true }
    let url = Bundle.main.bundleURL
    // 系统交过来时会把它改成普通软件，程序坞里多出一个点了没用的图标：改回去。
    sender.setActivationPolicy(.prohibited)
    if let open = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
      .first(where: { $0.bundleURL?.path == url.path && AppDelegate.hasWindow($0.processIdentifier) }) {
      // 激活只能让它露面，收进程序坞的窗口要它自己展开。
      open.activate(options: [.activateAllWindows])
      DistributedNotificationCenter.default().postNotificationName(
        AppDelegate.showWindow, object: url.path, userInfo: nil, deliverImmediately: true)
      return false
    }
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
      if let error = error { NSLog("非剪的窗口没打开：%@", error.localizedDescription) }
    }
    return false
  }

  /// 这一份非剪有没有窗口：看它启动时带没带后台参数。读不到就当没有，宁可多开一个窗口，也别打不开。
  private static func hasWindow(_ pid: pid_t) -> Bool {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return false }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return false }
    // 前 4 个字节是参数个数，接着是程序路径、补齐用的 0、各个参数，最后是环境变量。
    let count = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
    let parts = buffer[4..<size].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    return !parts.dropFirst().prefix(count).contains { headlessFlags.contains($0) }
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
