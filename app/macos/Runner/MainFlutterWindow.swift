import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  /// 后台模式用的引擎：没有窗口，也没有画面。
  private var headlessEngine: FlutterEngine?

  override func awakeFromNib() {
    if AppDelegate.headless {
      let engine = FlutterEngine(name: "agent", project: nil, allowHeadlessExecution: true)
      engine.run(withEntrypoint: nil)
      RegisterGeneratedPlugins(registry: engine)
      headlessEngine = engine
      super.awakeFromNib()
      return
    }
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    // 与 4.0 一致的 520×590 小窗。置顶、跟随鼠标位置由 Dart 侧 DesktopWindow 处理。
    self.title = "非丨剪"
    self.setContentSize(NSSize(width: 520, height: 590))
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }

  /// 后台模式下窗口一直不露面。
  override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    if AppDelegate.headless && place != .out { return }
    super.order(place, relativeTo: otherWin)
  }
}
