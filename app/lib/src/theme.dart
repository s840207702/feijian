import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// 4.0 的视觉语言：紫色 #6200EE，浅灰按钮，白色圆角内容区。数值取自 4.0 的 Qt 样式表。
abstract final class FjColors {
  static const purple = Color(0xFF6200EE);
  static const purpleHover = Color(0xFF5000D6);
  static const purpleBright = Color(0xFF7722EE);
  static const purpleTint = Color(0x0D6200EE); // rgba(98,0,238,0.05)
  static const purpleTintHover = Color(0x1A6200EE);
  static const window = Color(0xFFF0F0F0);
  static const button = Color(0xFFF5F5F5);
  static const buttonHover = Color(0xFFEEEEEE);
  static const separator = Color(0xFFE0E0E0);
  static const text = Color(0xFF424242);
  static const textStrong = Color(0xFF333333);
  static const textMuted = Color(0xFF666666);
  static const textFaint = Color(0xFF888888);

  /// 浅色海报（5.1）：细边框和底部提示文字。
  static const posterBorder = Color(0xFFE6E3F0);
  static const posterHint = Color(0xFF7A7590);

  /// 拖放方块（5.1）：空闲底色、虚线、悬停/已放入的淡紫底。
  static const dropIdle = Color(0xFFFAF9FE);
  static const dropBorder = Color(0xFFD4CEE6);
  static const dropActive = Color(0xFFF3EEFF);
  static const success = Color(0xFF2E7D32);
  static const error = Color(0xFFD32F2F);
}

/// 界面的设计尺寸，与 4.0 一致；各页的坐标、尺寸都按它写。
const kWindowSize = Size(520, 590);

/// 整个界面的统一缩放（桌面端）。
///
/// 4.0 在 Windows 150% 下没开 Qt 高分屏缩放，窗口实际是 520×590 物理像素，折合约 347×393 个系统单位；
/// 5.0 若直接按 520×590 逻辑像素显示，每边会是 4.0 的 1.5 倍（偏大）；缩到 2/3 与 4.0 一样大，但在 Mac 上偏小。
/// 作者实看后取 0.8：Mac 上窗口约 416×472。想整体调大调小只改这一个数。
double get kUiScale => isDesktop ? 0.8 : 1;

/// 窗口在屏幕上的实际大小（设计尺寸 × 缩放）。
Size scaledWindowSize([double extraWidth = 0]) => Size(
  ((kWindowSize.width + extraWidth) * kUiScale).roundToDouble(),
  (kWindowSize.height * kUiScale).roundToDouble(),
);

/// Windows 用微软雅黑，Apple 平台用苹方。
String? get platformFontFamily {
  if (Platform.isWindows) return 'Microsoft YaHei';
  if (Platform.isMacOS || Platform.isIOS) return 'PingFang SC';
  return null;
}

bool get isDesktop => Platform.isMacOS || Platform.isWindows || Platform.isLinux;

/// 在测试里跑：一直循环的动效（欢迎页的浪、进度条的流光）停住，不然 pumpAndSettle 会一直等。
bool get underTest =>
    debugUnderTest ?? WidgetsBinding.instance.runtimeType.toString().contains('TestWidgetsFlutterBinding');

/// 逐帧截动图的测试设成 false，让循环动效照常动。
bool? debugUnderTest;

ThemeData buildTheme() {
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(seedColor: FjColors.purple, primary: FjColors.purple),
    scaffoldBackgroundColor: FjColors.window,
    fontFamily: platformFontFamily,
    fontFamilyFallback: const ['PingFang SC', 'Microsoft YaHei', 'Noto Sans CJK SC'],
    splashFactory: NoSplash.splashFactory,
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(bodyColor: FjColors.text, displayColor: FjColors.textStrong),
    tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 500)),
  );
}

/// 4.0 里用 pt 写的字号换算成 5.0 的设计像素。
///
/// 4.0（Qt5，未开高分屏缩放）在 Windows 150% 缩放下：pt 字号按 144 DPI 渲染（1pt = 2px），
/// 而按钮、方块等用 px 写的尺寸不放大。5.0 布局按 4.0 的 px 取值，pt 字号按 1pt = 2px 换算，
/// 字和控件的比例与 4.0 相同；屏幕上的实际大小由 [kUiScale] 统一决定。
double pt(double points) => points * 2;
