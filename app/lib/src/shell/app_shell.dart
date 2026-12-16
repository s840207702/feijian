import 'package:flutter/gestures.dart' show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:material_ui/material_ui.dart';

import '../features/convert/convert_page.dart';
import '../features/filter/filter_page.dart';
import '../features/review/review_page.dart';
import '../features/tidy/tidy_page.dart';
import '../features/miyin/miyin_page.dart';
import '../features/montage/montage_page.dart';
import '../features/protect/protect_page.dart';
import '../features/yunjing/yunjing_page.dart';
import '../features/split/split_page.dart';
import '../features/subtitle/subtitle_page.dart';
import '../features/watermark/watermark_page.dart';
import '../features/placeholder_page.dart';
import '../features/tongbu/tongbu_page.dart';
import '../modules.dart';
import '../services/engine_service.dart';
import '../theme.dart';
import 'batch_progress_bar.dart';
import 'side_panel.dart';
import '../widgets/window_drag_area.dart';
import '../widgets/drop_gate.dart';

/// 主界面，结构与 4.0 相同：顶部进度条 → 三行功能按钮 → 白色圆角内容区。
class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.engine, this.initialModule = 'split'});

  final EngineService engine;

  /// 与 4.0 一样默认打开“分割”。
  final String initialModule;

  /// 当前显示的功能（水印据此在切走时收起右侧面板）。
  static final ValueNotifier<String> activeModule = ValueNotifier('split');

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  late int _index = modules.indexWhere((m) => m.id == widget.initialModule);
  DateTime _lastWheel = DateTime(0);
  final GlobalKey _mainKey = GlobalKey();

  /// 4.0：鼠标滚轮在窗口内上下滚动即可切换功能。
  /// 触控板滑动在 Flutter 里是平移手势，不会触发这里，避免误切换。
  /// 通过 pointerSignalResolver 认领：滚轮落在能滚动的列表/文本框上时由它们滚动，不切页。
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, _switchByWheel);
  }

  void _switchByWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final now = DateTime.now();
    if (now.difference(_lastWheel) < const Duration(milliseconds: 120)) return;
    _lastWheel = now;
    final step = event.scrollDelta.dy > 0 ? 1 : -1;
    _select((_index + step) % modules.length);
  }

  void _select(int index) {
    setState(() => _index = index);
    AppShell.activeModule.value = modules[index].id;
  }

  @override
  void initState() {
    super.initState();
    AppShell.activeModule.value = modules[_index].id;
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: _onPointerSignal,
      child: Scaffold(
        body: SafeArea(
          child: WindowDragArea(
            child: ValueListenableBuilder<Widget?>(
              valueListenable: SidePanel.content,
              builder: (context, panel, main) => panel == null
                  ? main!
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: kWindowSize.width, child: main),
                        const VerticalDivider(width: 1, color: FjColors.separator),
                        Expanded(child: panel),
                      ],
                    ),
              // GlobalKey：打开/关闭右侧面板时主界面换了父节点，靠它保留各页状态（输入的文字、进度等）。
              child: Padding(
                key: _mainKey,
                // 坐标与 4.0 相同（离屏渲染量得）：进度条 6,6 508×25；按钮 110×45，左起 14、间隔 16，
                // 三行顶边 39/100/161；内容区 18,226 484×356，没有白色卡片，直接在灰色窗口底色上。
                padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    BatchProgressBar(engine: widget.engine),
                    const SizedBox(height: 8),
                    _ModuleGrid(selected: _index, onSelected: _select),
                    const SizedBox(height: 20),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: IndexedStack(
                          index: _index,
                          sizing: StackFit.expand,
                          children: [
                            for (final (i, m) in modules.indexed)
                              ActivePage(
                                active: i == _index,
                                child: switch (m.id) {
                                  'miyin' => MiyinPage(engine: widget.engine),
                                  'split' => SplitPage(engine: widget.engine),
                                  'montage' => MontagePage(engine: widget.engine),
                                  'watermark' => WatermarkPage(engine: widget.engine),
                                  'subtitle' => SubtitlePage(engine: widget.engine),
                                  'protect' => ProtectPage(engine: widget.engine),
                                  'yunjing' => YunjingPage(engine: widget.engine),
                                  'convert' => ConvertPage(engine: widget.engine),
                                  'filter' => FilterPage(engine: widget.engine),
                                  'tongbu' => TongbuPage(engine: widget.engine),
                                  'review' => ReviewPage(engine: widget.engine),
                                  'tidy' => TidyPage(engine: widget.engine),
                                  _ => PlaceholderPage(module: m),
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 三行四列功能按钮。桌面上与 4.0 一样固定 110×45：左起 8、横向间隔 16、行间隔 16；
/// 窗口不够宽（手机）时按宽度平分。
///
/// 选中的紫色底块是单独的一层（5.37.0）：换功能时从原来的按钮滑到新按钮，稍微冲过一点再回正；
/// 滑过别的按钮时，被紫色盖住的字是白的（白字另画一层，只露出紫色块里的部分）。
/// 系统设置了“减弱动态效果”时直接跳过去。
class _ModuleGrid extends StatefulWidget {
  const _ModuleGrid({required this.selected, required this.onSelected});

  final int selected;
  final ValueChanged<int> onSelected;

  static const double buttonWidth = 110;
  static const double gap = 16;

  @override
  State<_ModuleGrid> createState() => _ModuleGridState();
}

class _ModuleGridState extends State<_ModuleGrid> with SingleTickerProviderStateMixin {
  /// 稍微冲过头一点再回来，像被吸过去。
  static const _curve = Cubic(0.3, 1.22, 0.4, 1);

  late final _move = AnimationController(vsync: this, duration: const Duration(milliseconds: 380));

  /// 从哪里滑过来；上一次画的位置（正在滑时又点了别的，从这里接着滑）。
  Rect? _from;
  Rect? _shown;
  int? _hovered;

  @override
  void initState() {
    super.initState();
    _move.value = 1;
  }

  @override
  void didUpdateWidget(_ModuleGrid old) {
    super.didUpdateWidget(old);
    if (old.selected == widget.selected) return;
    // 正在滑的时候又点了别的：从现在停的位置接着滑，不跳回去。
    _from = _shown;
    if (MediaQuery.disableAnimationsOf(context)) {
      _move.value = 1;
    } else {
      _move.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _move.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final fixed = constraints.maxWidth >= 8 + 4 * _ModuleGrid.buttonWidth + 3 * _ModuleGrid.gap;
        final width = fixed ? _ModuleGrid.buttonWidth : (constraints.maxWidth - 3 * 8) / 4;
        Rect rect(int i) {
          final (row, col) = moduleCell(i);
          final left = (fixed ? 8 : 0) + col * (width + (fixed ? _ModuleGrid.gap : 8));
          final top = row * (_ModuleButton.height + _ModuleGrid.gap);
          return Rect.fromLTWH(left, top, width, _ModuleButton.height);
        }

        // 一排不满 4 个时，后面的格子空着（不画按钮，位置照留）。
        Widget button(int row, int col) {
          final i = moduleAt(row, col);
          if (i == null) return const SizedBox(height: _ModuleButton.height);
          return _ModuleButton(
            label: modules[i].name,
            selected: widget.selected == i,
            onTap: () => widget.onSelected(i),
            onHover: (on) => setState(() => _hovered = on ? i : (_hovered == i ? null : _hovered)),
          );
        }

        final grid = Column(
          children: [
            for (var row = 0; row < 3; row++) ...[
              if (row > 0) const SizedBox(height: _ModuleGrid.gap),
              Padding(
                padding: EdgeInsets.only(left: fixed ? 8 : 0),
                child: Row(
                  children: [
                    for (var col = 0; col < 4; col++) ...[
                      if (col > 0) SizedBox(width: fixed ? _ModuleGrid.gap : 8),
                      if (fixed)
                        SizedBox(width: _ModuleGrid.buttonWidth, child: button(row, col))
                      else
                        Expanded(child: button(row, col)),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
        final labels = [for (var i = 0; i < modules.length; i++) (rect(i), modules[i].name)];
        return Stack(
          children: [
            grid,
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: _move,
                  builder: (context, _) => CustomPaint(
                    painter: _SelectionPainter(
                      rect: _shown = Rect.lerp(
                        _from ?? rect(widget.selected),
                        rect(widget.selected),
                        _curve.transform(_move.value),
                      )!,
                      color: _hovered == widget.selected ? FjColors.purpleHover : FjColors.purple,
                      labels: labels,
                      style: TextStyle(fontSize: pt(11), fontWeight: FontWeight.bold, color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 紫色底块，和底块里的白字（只画在底块范围内，滑过别的按钮时那个按钮的字也变白）。
class _SelectionPainter extends CustomPainter {
  _SelectionPainter({required this.rect, required this.color, required this.labels, required this.style});

  final Rect rect;
  final Color color;
  final List<(Rect, String)> labels;
  final TextStyle style;

  @override
  void paint(Canvas canvas, Size size) {
    final box = RRect.fromRectAndRadius(rect, const Radius.circular(8));
    canvas
      ..save()
      ..clipRRect(box)
      ..drawRRect(box, Paint()..color = color);
    for (final (r, text) in labels) {
      if (!r.overlaps(rect)) continue;
      final tp = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, r.center - Offset(tp.width / 2, tp.height / 2));
      tp.dispose();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SelectionPainter old) => old.rect != rect || old.color != color || old.style != style;
}

class _ModuleButton extends StatefulWidget {
  const _ModuleButton({required this.label, required this.selected, required this.onTap, required this.onHover});

  static const double height = 45;

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final ValueChanged<bool> onHover;

  @override
  State<_ModuleButton> createState() => _ModuleButtonState();
}

class _ModuleButtonState extends State<_ModuleButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    // 选中的紫色底块和白字由 [_SelectionPainter] 盖在上面画；按钮自己一律是灰底。
    final (bg, fg) = _hover && !widget.selected
        ? (FjColors.buttonHover, FjColors.purple)
        : (FjColors.button, FjColors.textMuted);
    return Semantics(
      button: true,
      selected: widget.selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          setState(() => _hover = true);
          widget.onHover(true);
        },
        onExit: (_) {
          setState(() => _hover = false);
          widget.onHover(false);
        },
        child: GestureDetector(
          // 4.0：按钮自己接收鼠标，按住按钮拖动不会移动窗口。
          onPanStart: isDesktop ? (_) {} : null,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: _ModuleButton.height,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(8)),
            child: Text(
              widget.label,
              style: TextStyle(fontSize: pt(11), fontWeight: FontWeight.bold, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}
