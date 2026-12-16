import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    // 与 4.0 一致的 520×590 小窗。置顶、跟随鼠标位置由 Dart 侧 DesktopWindow 处理。
    self.title = "非丨剪"
    self.setContentSize(NSSize(width: 520, height: 590))
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
