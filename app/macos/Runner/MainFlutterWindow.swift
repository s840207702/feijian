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

    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(bringToFront), name: AppDelegate.showWindow, object: Bundle.main.bundleURL.path,
      suspensionBehavior: .deliverImmediately)

    super.awakeFromNib()
  }

  /// 用户又点了一次非剪的图标，系统却交给了后台那份：它转告过来，这里把窗口展开、放到最前。
  @objc private func bringToFront() {
    NSApp.unhide(nil)
    if isMiniaturized { deminiaturize(nil) }
    makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  /// 后台模式下窗口一直不露面。
  override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    if AppDelegate.headless && place != .out { return }
    super.order(place, relativeTo: otherWin)
  }
}
