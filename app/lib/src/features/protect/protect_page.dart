import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart' show collectFiles;
import 'package:flutter/gestures.dart' show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../convert/convert_output.dart';
import '../convert/output_place.dart';
import '../../services/batch_watch.dart';
import '../../services/app_settings.dart';
import '../../services/desktop_paths.dart';
import '../../services/desktop_window.dart';
import '../../services/engine_service.dart';
import '../../services/file_clipboard.dart';
import '../../theme.dart';
import '../../widgets/drop_gate.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart' show GlassPill, ModeSwitch;
import '../../widgets/toast.dart';
import 'phone_frame_painter.dart';
import 'protect_controller.dart';

/// 加壳（2026-12-14 改成“展台”）：中间一台大手机就是成片的样子，左右露出相邻机型。
///
/// 滚轮、左右拖或点旁边那台换机型；下面一排品牌名点了直接跳过去；颜色是一排小圆点，点了手机当场变色；
/// 单个 / 拼贴是展台顶上的小开关。图片和视频拖到同一个展台上，自动分开处理，拖进来照旧马上出成片；
/// 展台上的手机一直是经典锁屏的样子；出过一次之后换了机型、颜色或模式，出现“按这个再出一张”。
class ProtectPage extends StatefulWidget {
  const ProtectPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<ProtectPage> createState() => ProtectPageState();
}

class ProtectPageState extends State<ProtectPage> {
  late final ProtectController _controller = ProtectController(
    widget.engine,
    frameFor: _frameFile,
    settings: AppSettings.instance,
    outputBase: ConvertOutput.base,
  );

  @visibleForTesting
  ProtectController get debugController => _controller;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 壳图按机型现画，存在临时目录里给 FFmpeg 用。
  static Future<String> _frameFile(PhoneModel model) =>
      phoneFrameFile(model, Directory(p.join(Directory.systemTemp.path, 'feijian_protect')));

  void _toast(String message) {
    if (mounted) showToast(context, message);
  }

  Future<void> _message(String body, {bool warning = false}) => showInfoDialog(context, '提示', body, error: warning);

  /// 拖到展台上（测试里直接调）：图片、视频各走各的，可以一起拖。
  @visibleForTesting
  Future<void> debugDrop(List<String> paths) async {
    final files = await collectFiles(paths, skipped: []);
    final images = files.where(isProtectImage).toList(), videos = files.where(isProtectVideo).toList();
    if (images.isEmpty && videos.isEmpty) {
      if (mounted) {
        await _message('📝 没有能加壳的文件\n\n✅ 图片：PNG、JPG、JPEG、BMP、WEBP、GIF\n✅ 视频：MP4、AVI、MOV、MKV、WMV、FLV');
      }
      return;
    }
    final c = _controller;
    c.remember(paths);
    if (images.isNotEmpty) await _images(paths);
    if (videos.isNotEmpty) await _videos(paths);
  }

  /// 换了机型、颜色或模式后，把上一次拖进来的东西按现在的样子再出一遍。
  @visibleForTesting
  Future<void> debugRedo() async {
    if (_controller.lastDrop case final paths?) await debugDrop(paths);
  }

  Future<void> _images(List<String> paths) async {
    try {
      final r = await _controller.handleImages(paths, chooseCompress: _chooseCompress);
      if (r == null) return;
      final notes = r.notes.isEmpty ? '' : '\n${r.notes.join('\n')}';
      if (r.copiedToClipboard != null) {
        final copied = await FileClipboard.copyFile(r.copiedToClipboard!);
        _toast(
          copied
              ? '已加壳：${p.basename(r.copiedToClipboard!)}\n图片已复制到剪贴板$notes'
              : '已加壳：${p.basename(r.copiedToClipboard!)}\n已保存到${ConvertOutput.placeOf(r.copiedToClipboard!)}，但没能复制到剪贴板$notes',
        );
      } else if (r.folder != null) {
        final lines = [if (r.failed > 0) '${r.outputs.length} 张完成，${r.failed} 张失败', ...r.notes];
        if (lines.isNotEmpty) _toast(lines.join('\n'));
        if (!DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(r.folder!);
      } else if (r.outputs.isEmpty && mounted) {
        await _message(r.failed > 0 ? '❌ ${r.failed} 张都处理失败了$notes' : '📝 没有可处理的图片$notes');
      }
    } catch (e) {
      if (mounted) await showErrorDialog(context, '错误', '❌ 处理失败\n\n${'$e'.replaceFirst('Exception: ', '')}');
    }
  }

  Future<void> _videos(List<String> paths) async {
    try {
      final msg = await _controller.handleVideos(paths, onDone: _onVideosDone);
      if (msg != null && mounted) await _message(msg);
    } catch (e) {
      if (mounted) await showErrorDialog(context, '错误', '启动视频处理失败: ${'$e'.replaceFirst('Exception: ', '')}');
    }
  }

  void _onVideosDone(ProtectResult r) {
    final notes = r.notes.isEmpty ? '' : '\n${r.notes.join('\n')}';
    // 停了、做完了进度条上都写着；多个的会打开文件夹。只有失败的、只出一个（不开文件夹）的才弹。
    if (r.failed > 0) {
      final parts = [
        if (r.outputs.isNotEmpty) '${r.outputs.length} 个完成',
        if (r.failed > 0) '${r.failed} 个失败',
        if (r.cancelled > 0) '${r.cancelled} 个已取消',
      ];
      _toast('${parts.join('，')}${r.errors.isNotEmpty ? '\n${batchErrorLines(r.errors)}' : ''}$notes');
    } else if (r.folder == null && r.outputs.length == 1) {
      final out = r.outputs.single;
      _toast('已保存到${ConvertOutput.placeOf(out)}：${p.basename(out)}$notes');
    } else if (r.notes.isNotEmpty) {
      _toast(r.notes.join('\n'));
    }
    // 4.0：批量视频处理完自动打开输出目录。
    if (r.folder != null && r.outputs.isNotEmpty && !DesktopPaths.suppressAutoReveal) {
      DesktopPaths.openFolder(r.folder!);
    }
  }

  /// 4.0 的“压缩选项”：焦点默认在“不压缩”，Tab 切换，回车/空格按下有焦点的按钮，Esc 关闭即取消。
  Future<bool?> _chooseCompress() => showFjDialog<bool>(
    context,
    builder: (context) => FjDialog(
      width: 400,
      children: [
        const FjDialogHeader('压缩组合图片？', tone: FjTone.question),
        const FjDialogBody('压缩到 2MB 以内，方便直接发微信、贴文档；不压缩保留原始清晰度。'),
        FjDialogActions([
          FjAction.secondary('不压缩', () => Navigator.pop(context, false), autofocus: true),
          FjAction('压缩', () => Navigator.pop(context, true)),
        ]),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        return Column(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(5, 5, 5, 0),
                child: _Stage(
                  controller: c,
                  disabledText: widget.engine.isAvailable ? null : widget.engine.unavailableReason,
                  onPaths: debugDrop,
                  onRedo: debugRedo,
                ),
              ),
            ),
            const SizedBox(height: 8),
            _Brands(value: c.model.spec.brand, onChanged: (b) => c.setModel(_firstOf(b, c.model))),
            const SizedBox(height: 2),
            // 配色一排居中，“存到哪”贴在右边（5.44.0）。
            Stack(
              alignment: Alignment.center,
              children: [
                _FinishDots(model: c.model, onChanged: c.setModel),
                const Positioned(right: 10, child: OutputPlaceChip(maxWidth: 104)),
              ],
            ),
            const SizedBox(height: 6),
          ],
        );
      },
    );
  }

  /// 点品牌：跳到这个品牌的第一台；已经在这个品牌里就不动。
  static PhoneModel _firstOf(String brand, PhoneModel current) =>
      current.spec.brand == brand ? current : PhoneModel(phoneSpecs.firstWhere((s) => s.brand == brand));
}

// MARK: 展台

class _Stage extends StatefulWidget {
  const _Stage({required this.controller, required this.disabledText, required this.onPaths, required this.onRedo});

  final ProtectController controller;
  final String? disabledText;
  final ValueChanged<List<String>> onPaths;
  final VoidCallback onRedo;

  @override
  State<_Stage> createState() => _StageState();
}

class _StageState extends State<_Stage> {
  bool _dropHover = false;
  double _drag = 0;
  DateTime _lastWheel = DateTime(0);

  ProtectController get c => widget.controller;

  int get _index => phoneSpecs.indexOf(c.model.spec);

  void _step(int d) {
    final i = (_index + d).clamp(0, phoneSpecs.length - 1);
    if (i != _index) c.setModel(PhoneModel(phoneSpecs[i]));
  }

  void _wheel(PointerSignalEvent e) {
    if (e is! PointerScrollEvent) return;
    final d = e.scrollDelta.dy != 0 ? e.scrollDelta.dy : e.scrollDelta.dx;
    if (d == 0) return;
    // 认领这次滚轮：在展台上滚是换机型，不切功能页
    GestureBinding.instance.pointerSignalResolver.register(e, (_) {
      final now = DateTime.now();
      if (now.difference(_lastWheel) < const Duration(milliseconds: 140)) return;
      _lastWheel = now;
      _step(d > 0 ? 1 : -1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.disabledText == null;
    final canDrop = enabled && canAcceptDrop(context);
    if (!canDrop && _dropHover) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _dropHover = false);
      });
    }
    final busy = c.imagesBusy;
    return DropTarget(
      enable: canDrop,
      onDragEntered: (_) => setState(() => _dropHover = true),
      onDragExited: (_) => setState(() => _dropHover = false),
      onDragDone: (d) {
        setState(() => _dropHover = false);
        final paths = d.files.map((f) => f.path).where((s) => s.isNotEmpty).toList();
        if (paths.isEmpty) return;
        if (isDesktop) DesktopWindow.bringToFront();
        widget.onPaths(paths);
      },
      child: Listener(
        onPointerSignal: _wheel,
        child: GestureDetector(
          // 左右拖换机型（拖 46 点换一台）；也挡住了按住拖窗口。
          onHorizontalDragStart: (_) => _drag = 0,
          onHorizontalDragUpdate: (d) {
            _drag += d.delta.dx;
            if (_drag.abs() > 46) {
              _step(_drag < 0 ? 1 : -1);
              _drag = 0;
            }
          },
          child: Container(
            decoration: BoxDecoration(
              color: FjColors.dropIdle,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: _dropHover ? FjColors.purple : FjColors.posterBorder,
                width: _dropHover ? 2 : 1,
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(19),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  LayoutBuilder(
                    builder: (context, box) => TweenAnimationBuilder<double>(
                      tween: Tween(end: _index.toDouble()),
                      duration: const Duration(milliseconds: 380),
                      curve: Curves.easeOutCubic,
                      builder: (context, pos, _) => _carousel(box.biggest, pos),
                    ),
                  ),
                  Positioned(
                    top: 12,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: ModeSwitch(
                        modes: const ['单个', '拼贴'],
                        index: c.collage ? 1 : 0,
                        onSelected: (i) => c.setCollage(i == 1),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 12,
                    child: Center(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 200),
                        child: busy
                            ? const _Pill(key: ValueKey('busy'), text: '正在加壳…', spinner: true)
                            : c.encoding
                            // 视频交给队列以后也能停（审查 R12）。
                            ? _Pill(
                                key: const ValueKey('protect-stop'),
                                text: '视频正在加壳 · 停止',
                                icon: Icons.stop_rounded,
                                onTap: c.stopEncoding,
                              )
                            : c.canRedo
                            ? _Pill(key: const ValueKey('redo'), text: '按这个再出一张', onTap: widget.onRedo)
                            : Text(
                                key: const ValueKey('hint'),
                                isDesktop ? (c.collage ? '拖入几张图片或几个视频，拼在一起' : '拖入图片或视频') : '',
                                style: TextStyle(fontSize: pt(7.5), color: FjColors.posterHint),
                              ),
                      ),
                    ),
                  ),
                  if (_dropHover)
                    IgnorePointer(
                      child: Container(
                        color: const Color(0x146200EE),
                        alignment: Alignment.center,
                        child: const _Pill(text: '松开就加壳'),
                      ),
                    ),
                  if (!enabled)
                    Container(
                      color: const Color(0xD9FAF9FE),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        widget.disabledText!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 15, color: FjColors.textMuted),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 机型一字排开，[pos] 那台在正中（换机型时 pos 慢慢滑过去）。正中的大、清楚，两边的小一圈、淡、往里侧一点。
  Widget _carousel(Size size, double pos) {
    // 正中那台占的框：上面给开关、下面给名字和提示留地方
    final boxH = size.height - 124;
    final boxW = size.width * 0.4;
    final gap = boxW * 0.9;
    final cx = size.width / 2, cy = 58 + boxH / 2;
    final children = <Widget>[];
    final order = [for (var k = 0; k < phoneSpecs.length; k++) k]
      ..sort((a, b) => (b - pos).abs().compareTo((a - pos).abs()));
    for (final k in order) {
      final off = k - pos, a = off.abs();
      if (a > 1.9) continue;
      final spec = phoneSpecs[k];
      final current = k == _index;
      final scale = 1 - 0.3 * math.min(a, 1.0);
      final opacity = a <= 1 ? 1 - 0.55 * a : 0.45 * (1.9 - a) / 0.9;
      final finish = current ? c.model.finish : spec.finishes.first;
      final m = Matrix4.identity()
        ..setEntry(3, 2, 0.0012)
        ..translateByDouble(cx + off * gap - boxW / 2, cy - boxH / 2, 0, 1)
        ..translateByDouble(boxW / 2, boxH / 2, 0, 1)
        ..rotateY(-off.clamp(-1.0, 1.0) * 0.35)
        ..scaleByDouble(scale, scale, 1, 1)
        ..translateByDouble(-boxW / 2, -boxH / 2, 0, 1);
      Widget phone = CustomPaint(
        size: Size(boxW, boxH),
        painter: _PhonePainter(spec: spec, finish: finish),
      );
      if (c.collage && a < 0.5) {
        // 拼贴：同一台摆两部，一左一右斜着
        phone = SizedBox(
          width: boxW,
          height: boxH,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Transform(
                transform: Matrix4.identity()
                  ..translateByDouble(-boxW * 0.2, boxH * 0.04, 0, 1)
                  ..rotateZ(-0.09)
                  ..scaleByDouble(0.88, 0.88, 1, 1),
                alignment: Alignment.center,
                child: phone,
              ),
              Transform(
                transform: Matrix4.identity()
                  ..translateByDouble(boxW * 0.2, 0, 0, 1)
                  ..rotateZ(0.09)
                  ..scaleByDouble(0.88, 0.88, 1, 1),
                alignment: Alignment.center,
                child: phone,
              ),
            ],
          ),
        );
      }
      children.add(
        Positioned(
          left: 0,
          top: 0,
          child: Transform(
            transform: m,
            child: Opacity(
              opacity: opacity.clamp(0.0, 1.0),
              child: Semantics(
                button: !current,
                label: spec.label,
                selected: current,
                child: GestureDetector(
                  onTap: current ? null : () => c.setModel(PhoneModel(spec)),
                  child: MouseRegion(
                    cursor: current ? MouseCursor.defer : SystemMouseCursors.click,
                    child: RepaintBoundary(child: phone),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    // 名字放在手机下面
    children.add(
      Positioned(
        left: 0,
        right: 0,
        top: cy + boxH / 2 + 8,
        child: Text(
          c.model.label,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: FjColors.textStrong),
        ),
      ),
    );
    return Stack(clipBehavior: Clip.none, children: children);
  }
}

/// 画一部手机：屏幕里是经典的锁屏（渐变壁纸、9:41 大时钟、日期、底部横条），上面盖上和成片同一套画法的壳，下面一片影子。
/// 展台上的手机永远是这个样子，不换成拖进来的画面（2026-12-14 你说的）。
class _PhonePainter extends CustomPainter {
  _PhonePainter({required this.spec, required this.finish});

  final PhoneSpec spec;
  final PhoneFinish finish;

  static const _weekdays = ['一', '二', '三', '四', '五', '六', '日'];

  @override
  void paint(Canvas canvas, Size size) {
    final l = spec.layout;
    final w = l.frameWidth.toDouble(), h = l.frameHeight.toDouble();
    final s = math.min(size.width / w, size.height / h);
    canvas.save();
    canvas.translate((size.width - w * s) / 2, (size.height - h * s) / 2);
    canvas.scale(s);
    // 影子
    canvas.drawOval(
      Rect.fromCenter(center: Offset(w / 2, h * 0.985), width: w * 0.8, height: h * 0.05),
      Paint()
        ..color = const Color(0x2A301A60)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.04),
    );
    final scr = Rect.fromLTWH(l.screenX, l.screenY, l.screenWidth, l.screenHeight);
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(scr.inflate(2), Radius.circular(l.screenRadius)));
    _paintLockScreen(canvas, scr.inflate(2));
    canvas.restore();
    paintPhoneFrame(canvas, spec, finish);
    canvas.restore();
  }

  void _paintLockScreen(Canvas canvas, Rect r) {
    final sw = r.width;
    // 壁纸：上深下暖的底色，叠几团柔和的光
    canvas.drawRect(
      r,
      Paint()
        ..shader = ui.Gradient.linear(
          r.topCenter,
          r.bottomCenter,
          const [Color(0xFF1B1F5C), Color(0xFF4B3A9E), Color(0xFFC0679E), Color(0xFFF2A779)],
          const [0, 0.38, 0.72, 1],
        ),
    );
    void glow(double x, double y, double radius, Color color) {
      final c = Offset(r.left + r.width * x, r.top + r.height * y);
      canvas.drawCircle(
        c,
        sw * radius,
        Paint()..shader = ui.Gradient.radial(c, sw * radius, [color, color.withValues(alpha: 0)]),
      );
    }

    glow(0.95, 0.18, 0.75, const Color(0x9934A4F0));
    glow(0.05, 0.62, 0.8, const Color(0x99E0408A));
    glow(0.85, 0.9, 0.7, const Color(0xAAFFB86B));
    glow(0.3, 0.35, 0.5, const Color(0x557A6CFF));

    void text(String t, double size, FontWeight weight, double top, Color color) {
      final tp = TextPainter(
        text: TextSpan(
          text: t,
          style: TextStyle(fontSize: size, fontWeight: weight, color: color, height: 1),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(r.center.dx - tp.width / 2, r.top + top));
      tp.dispose();
    }

    final now = DateTime.now();
    text(
      '${now.month}月${now.day}日 星期${_weekdays[now.weekday - 1]}',
      sw * 0.055,
      FontWeight.w500,
      r.height * 0.085,
      const Color(0xE6FFFFFF),
    );
    text('9:41', sw * 0.24, FontWeight.w600, r.height * 0.115, Colors.white);
    // 底部横条
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(r.center.dx, r.bottom - r.height * 0.018), width: sw * 0.34, height: sw * 0.014),
        Radius.circular(sw * 0.007),
      ),
      Paint()..color = const Color(0xCCFFFFFF),
    );
  }

  @override
  bool shouldRepaint(_PhonePainter old) => old.spec != spec || old.finish != finish;
}

/// 展台上的小胶囊：正在加壳、按这个再出一张、松开就加壳。
class _Pill extends StatelessWidget {
  const _Pill({super.key, required this.text, this.onTap, this.spinner = false, this.icon = Icons.refresh_rounded});

  final String text;
  final VoidCallback? onTap;
  final bool spinner;

  /// 能点时前面的小图标。
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final pill = GlassPill(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (spinner) ...[
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: FjColors.purple),
            ),
            const SizedBox(width: 8),
          ] else if (onTap != null) ...[
            Icon(icon, size: 16, color: FjColors.purple),
            const SizedBox(width: 5),
          ],
          Text(text, style: const TextStyle(fontSize: 14, color: FjColors.purple)),
        ],
      ),
    );
    if (onTap == null) return pill;
    return Semantics(
      button: true,
      label: text,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(onTap: onTap, child: pill),
      ),
    );
  }
}

// MARK: 下面的品牌和颜色

/// 品牌名一排：点了跳到这个品牌的第一台，当前的紫色。
class _Brands extends StatelessWidget {
  const _Brands({required this.value, required this.onChanged});

  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 28,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final b in phoneBrands)
          Semantics(
            button: true,
            selected: b == value,
            label: '品牌$b',
            excludeSemantics: true,
            child: GestureDetector(
              onTap: () => onChanged(b),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Container(
                  color: Colors.transparent,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  alignment: Alignment.center,
                  child: AnimatedDefaultTextStyle(
                    duration: const Duration(milliseconds: 180),
                    style: TextStyle(
                      fontSize: 14,
                      color: b == value ? FjColors.purple : FjColors.textFaint,
                      fontWeight: b == value ? FontWeight.w600 : FontWeight.normal,
                    ),
                    child: Text(b),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

/// 这台手机的配色：一排小圆点，选中的外面一圈紫；后面写着颜色名。
class _FinishDots extends StatelessWidget {
  const _FinishDots({required this.model, required this.onChanged});

  final PhoneModel model;
  final ValueChanged<PhoneModel> onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 34,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final f in model.spec.finishes)
          Tooltip(
            message: f.name,
            waitDuration: const Duration(milliseconds: 400),
            child: Semantics(
              button: true,
              selected: f == model.finish,
              label: '颜色${f.name}',
              excludeSemantics: true,
              child: GestureDetector(
                onTap: () => onChanged(PhoneModel(model.spec, f)),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 30,
                    height: 30,
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: f == model.finish ? FjColors.purple : Colors.transparent, width: 2),
                    ),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Color(f.metal),
                        shape: BoxShape.circle,
                        border: Border.all(color: const Color(0x33000000)),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(width: 6),
        SizedBox(
          width: 0,
          child: OverflowBox(
            maxWidth: 200,
            alignment: Alignment.centerLeft,
            child: Text(model.finish.name, style: const TextStyle(fontSize: 13.5, color: FjColors.textMuted)),
          ),
        ),
      ],
    ),
  );
}
