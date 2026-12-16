import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/gestures.dart' show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show rootBundle;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../convert/convert_output.dart';
import '../convert/output_place.dart';
import '../../services/app_settings.dart';
import '../../services/desktop_paths.dart';
import '../../services/desktop_window.dart';
import '../../services/engine_service.dart';
import '../../theme.dart';
import '../../widgets/drop_gate.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/toast.dart';
import 'yunjing_controller.dart';

/// 运镜（2026-12-14 改成取景器）：页面就是一台相机。
///
/// 拖进来的截图或录屏变成取景器里一块浮着的板，当场按选中的运镜在动（镜头走法由小程序算，和成片一样，
/// 只是没有景深和动态模糊）。下面一排风格名像手机相机切模式：滚轮、左右拖或点一下就换；在取景器上
/// 往上拖幅度更猛、往下拖更收；截图上点想看的那块标 1、2、3，再点去掉；底色三个小圆点；按快门出高清成片。
/// 没拖东西时播一张示例图。看哪里全靠规则（截图找字块；录屏追鼠标、看画面变化），不用 AI。
class YunjingPage extends StatefulWidget {
  const YunjingPage({super.key, required this.engine, this.controller});

  final EngineService engine;

  /// 测试里传进来（指定小程序、小尺寸出片）。
  final YunjingController? controller;

  @override
  State<YunjingPage> createState() => YunjingPageState();
}

class YunjingPageState extends State<YunjingPage> {
  late final YunjingController _controller =
      widget.controller ??
      YunjingController(
        widget.engine,
        settings: AppSettings.instance,
        demoImage: _demoImage,
        outputBase: ConvertOutput.base,
      );

  @visibleForTesting
  YunjingController get debugController => _controller;

  static Future<String> _demoImage() async {
    final f = File(p.join(yunjingTempRoot(), 'demo.png'));
    if (!f.existsSync()) {
      final data = await rootBundle.load('assets/yunjing/demo.png');
      await f.parent.create(recursive: true);
      await f.writeAsBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
    }
    return f.path;
  }

  @override
  void initState() {
    super.initState();
    _controller.start();
  }

  @override
  void dispose() {
    if (widget.controller == null) _controller.dispose();
    super.dispose();
  }

  /// 拖进来（测试里直接调）。
  @visibleForTesting
  Future<void> debugDrop(List<String> paths) async {
    final skipped = await _controller.load(paths);
    if (!mounted) return;
    final bad = _controller.unreadable.keys.map(p.basename).toList();
    if (bad.isNotEmpty && _controller.preview != null) {
      showToast(context, bad.length == 1 ? '${bad.single} 读不了，先看后面的' : '前面 ${bad.length} 个读不了，先看后面的');
    }
    if (skipped < paths.length) return;
    await showInfoDialog(context, '提示', '📝 没有能运镜的文件\n\n✅ 截图：PNG、JPG、WEBP、HEIC\n✅ 录屏：MP4、MOV', error: true);
  }

  /// 按快门（测试里直接调）：出完在访达里选中成片；停了、做完了进度条上都写着，不另外弹提示。
  @visibleForTesting
  Future<void> debugShoot() async {
    final c = _controller;
    if (c.shooting != null) return c.cancel();
    final r = await c.shoot();
    if (!mounted) return;
    if (r.errors.isNotEmpty) {
      await showErrorDialog(
        context,
        '错误',
        '❌ 有 ${r.errors.length} 个没做成\n\n${[for (final (n, e) in r.errors) '$n：$e'].join('\n')}',
      );
      if (!mounted) return;
    }
    if (r.outputs.isNotEmpty && !DesktopPaths.suppressAutoReveal) await DesktopPaths.revealFile(r.outputs.last);
  }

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
                child: _Viewfinder(controller: c, onPaths: debugDrop),
              ),
            ),
            const SizedBox(height: 10),
            _StyleDial(value: c.style, onChanged: c.setStyle),
            const SizedBox(height: 4),
            SizedBox(
              height: 66,
              child: Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 14),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: _LookDots(value: c.look, onChanged: c.setLook),
                      ),
                    ),
                  ),
                  _Shutter(
                    enabled: !c.isDemo && c.preview != null && c.analyzing == null,
                    progress: c.shooting,
                    onTap: debugShoot,
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 10),
                      // 右边：放进来的文件名，底下是“存到哪”（5.44.0）。
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          if (!c.isDemo) SizedBox(height: 30, child: _FileTag(controller: c)),
                          const OutputPlaceChip(maxWidth: 120),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

// MARK: 取景器

/// 和出片的小程序一样的摄影棚尺寸：板宽 2.0，镜头 50mm（横向视角一半的正切 0.36），整屏时距离 3.25。
const _boardW = 2.0;
const _tanHalf = 0.36;
const _fullDist = 3.25;
const _front = 0.009;

class _Viewfinder extends StatefulWidget {
  const _Viewfinder({required this.controller, required this.onPaths});

  final YunjingController controller;
  final ValueChanged<List<String>> onPaths;

  @override
  State<_Viewfinder> createState() => _ViewfinderState();
}

class _ViewfinderState extends State<_Viewfinder> with TickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final _clock = ValueNotifier<double>(0);
  Duration _origin = Duration.zero;
  Duration _now = Duration.zero;
  int _generation = -1;

  bool _hover = false;
  bool _dropHover = false;
  double? _dragAcc;
  DateTime _lastWheel = DateTime(0);

  /// 换风格时风格名在取景器中间亮一下。
  late final _flash = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
  late String _flashed = widget.controller.style;

  YunjingController get c => widget.controller;

  void _tick(Duration now) {
    _now = now;
    if (c.generation != _generation) {
      _generation = c.generation;
      _origin = now;
    }
    _clock.value = (now - _origin).inMicroseconds / 1e6;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(_Viewfinder old) {
    super.didUpdateWidget(old);
    _syncTicker();
    if (c.style != _flashed) {
      _flashed = c.style;
      _flash.forward(from: 0);
    }
  }

  /// 页面不显示、还没有能播的东西时不走（功能页叠在一起，藏着的也会收到时钟）。
  void _syncTicker() {
    final page = context.dependOnInheritedWidgetOfExactType<ActivePage>();
    final on = (page?.active ?? true) && !MediaQuery.disableAnimationsOf(context) && c.preview != null;
    if (on && !_ticker.isActive) {
      _ticker.start();
      // 重新开始时接着原来的进度播
      _origin -= _now;
    } else if (!on && _ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _flash.dispose();
    _clock.dispose();
    super.dispose();
  }

  void _wheel(PointerSignalEvent e) {
    if (e is! PointerScrollEvent) return;
    final d = e.scrollDelta.dy != 0 ? e.scrollDelta.dy : e.scrollDelta.dx;
    if (d == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(e, (_) {
      final now = DateTime.now();
      if (now.difference(_lastWheel) < const Duration(milliseconds: 160)) return;
      _lastWheel = now;
      _stepStyle(c, d > 0 ? 1 : -1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final reason = c.unavailableReason;
    final accepting = reason == null && c.shooting == null;
    final canDrop = accepting && canAcceptDrop(context);
    if (!canDrop && _dropHover) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _dropHover = false);
      });
    }
    final dark = c.look == '深色';
    final ink = dark ? Colors.white : FjColors.textStrong;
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
        child: MouseRegion(
          cursor: _dragAcc != null ? SystemMouseCursors.resizeUpDown : MouseCursor.defer,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            // 在画面上上下拖：往上更猛、往下更收（拖 36 点换一档）。也挡住了按住拖窗口。
            onPanStart: (_) => setState(() => _dragAcc = 0),
            onPanUpdate: (d) {
              var acc = (_dragAcc ?? 0) - d.delta.dy;
              if (acc.abs() >= 36) {
                c.stepAmp(acc > 0 ? 1 : -1);
                acc = 0;
              }
              setState(() => _dragAcc = acc);
            },
            onPanEnd: (_) => setState(() => _dragAcc = null),
            onPanCancel: () => setState(() => _dragAcc = null),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(20),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _Backdrop(look: c.look),
                  // 透视变换下读屏的范围会算出无穷大；板子本身也不用读
                  ExcludeSemantics(
                    child: LayoutBuilder(
                      builder: (context, box) =>
                          AnimatedBuilder(animation: _clock, builder: (context, _) => _scene(box.biggest)),
                    ),
                  ),
                  // 风格名亮一下
                  IgnorePointer(
                    child: AnimatedBuilder(
                      animation: _flash,
                      builder: (context, _) {
                        final v = _flash.value;
                        if (!_flash.isAnimating) return const SizedBox.shrink();
                        final o = v < 0.15 ? v / 0.15 : (v > 0.6 ? (1 - v) / 0.4 : 1.0);
                        return Center(
                          child: Opacity(
                            opacity: o.clamp(0, 1),
                            child: Transform.scale(
                              scale: 1 + 0.06 * (1 - v),
                              child: Text(
                                c.style,
                                style: TextStyle(
                                  fontSize: 30,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                  letterSpacing: 2,
                                  shadows: const [
                                    Shadow(color: Color(0x99000000), blurRadius: 18),
                                    Shadow(color: Color(0x66000000), blurRadius: 4),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Positioned(
                    right: 12,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: _AmpMeter(value: c.amp, dark: dark, lit: _hover || _dragAcc != null, onChanged: c.setAmp),
                    ),
                  ),
                  if (c.isDemo && c.preview != null && reason == null && !_dropHover)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 7,
                      child: IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                            decoration: BoxDecoration(
                              color: dark ? const Color(0x66000000) : const Color(0xB3FFFFFF),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              isDesktop ? '示例 · 拖入你的截图或录屏' : '示例',
                              style: TextStyle(fontSize: 13.5, color: ink.withValues(alpha: 0.75)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (c.analyzing case final a?)
                    _Status(text: '正在看录屏 ${(a * 100).floor()}%', dark: dark, spinner: true)
                  else if (c.error case final e? when reason == null)
                    _Status(text: e, dark: dark, icon: Icons.warning_amber_rounded),
                  if (c.shooting case final s?)
                    Positioned(
                      left: 14,
                      top: 12,
                      child: IgnorePointer(
                        child: _Tag(text: '● 正在出片 ${(s * 100).floor()}%', dark: dark, color: const Color(0xFFFF4D4F)),
                      ),
                    ),
                  if (_dropHover)
                    IgnorePointer(
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0x406200EE),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: FjColors.purple, width: 2),
                        ),
                        alignment: Alignment.center,
                        child: const _Tag(text: '松开放进取景器', dark: true),
                      ),
                    ),
                  if (reason != null) _Status(text: reason, dark: dark, icon: Icons.warning_amber_rounded),
                  IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: dark ? const Color(0x22FFFFFF) : FjColors.posterBorder),
                      ),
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

  /// 摆好这一刻的板子、浮起的块、影子和重点的序号。
  Widget _scene(Size size) {
    final pv = c.preview;
    if (pv == null || pv.frames.isEmpty || size.isEmpty) return const SizedBox.shrink();
    // 播完停 0.8 秒再从头
    final loop = pv.duration + 0.8;
    final t = math.min(_clock.value % loop, pv.duration);
    final fi = math.min(pv.frames.length - 1, (t * pv.fps).floor());
    final row = pv.frames[fi];
    final image = pv.isVideo ? c.frameAt(fi) : c.still;
    final cam = _Camera(row, size, pv.aspect);
    final focus = pv.focus;
    final dark = c.look == '深色';

    final children = <Widget>[];
    // 浅色底：板子下面地上的一片影子
    if (c.look == '浅色') {
      final w = _boardW * 1.1, d = _boardW * 0.32;
      final floor = cam.plane(
        _mat([
          [w / 200, 0, 0, 0.12 - w / 2],
          [0, 0, 1, -cam.ch / 2 - 0.45],
          [0, d / 100, 0, 0.05 - d / 2],
          [0, 0, 0, 1],
        ]),
      );
      children.add(
        _placed(
          floor,
          const SizedBox(
            width: 200,
            height: 100,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(colors: [Color(0x40000000), Color(0x00000000)], stops: [0.2, 1]),
              ),
            ),
          ),
        ),
      );
    }

    final layers = <int, List<double>>{};
    if (pv.layers) {
      final n = (row.length - 7) ~/ 4;
      for (var k = 0; k < n && k < focus.length; k++) {
        if (focus[k].box != null) layers[k] = row.sublist(7 + k * 4, 11 + k * 4);
      }
    }
    final editing = c.canEditFocus;
    final boardM = cam.board();
    children.add(
      _placed(
        boardM,
        GestureDetector(
          onTapUp: editing ? (d) => c.toggleFocusAt(d.localPosition.dx / cam.bw, d.localPosition.dy / cam.bh) : null,
          child: CustomPaint(
            size: Size(cam.bw, cam.bh),
            painter: _BoardPainter(
              image: image,
              dark: dark,
              radius: cam.bw * 0.0175,
              dims: [for (final e in layers.entries) (focus[e.key].box!, e.value[3])],
              rings: [
                for (final (ct, u, v) in pv.clicks)
                  if (t >= ct && t <= ct + 0.6) (u, v, (t - ct) / 0.6),
              ],
              outlines: editing && _hover ? [for (final f in focus) ?f.box] : const [],
            ),
          ),
        ),
      ),
    );

    // 浮起的块：先画影子（贴在板上），再画块
    for (final MapEntry(key: k, value: st) in layers.entries) {
      final b = focus[k].box!;
      final (lift, scale, pull) = (st[0], st[1], st[2]);
      if (lift < 0.002 && scale < 1.002) continue;
      final lw = b[2] * cam.bw, lh = b[3] * cam.bh;
      final hx = (b[0] + b[2] / 2 - 0.5) * _boardW, hy = (0.5 - b[1] - b[3] / 2) * cam.ch;
      final grow = 1 + lift * 1.2;
      final shM = cam.layer(
        hx * (1 - pull) + lift * 0.22,
        hy * (1 - pull) - lift * 0.3,
        _front + 0.0012,
        scale * grow,
        lw,
        lh,
      );
      final shO = math.min(1.0, lift / 0.02) * math.max(0.25, 1 - lift * 1.5);
      children.add(
        _placed(
          shM,
          Container(
            width: lw,
            height: lh,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(cam.bw * 0.006),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.5 * shO),
                  blurRadius: lw * 0.06,
                ),
              ],
            ),
          ),
        ),
      );
      final m = cam.layer(hx * (1 - pull), hy * (1 - pull), _front + 0.002 + lift, scale, lw, lh);
      children.add(
        _placed(
          m,
          CustomPaint(
            size: Size(lw, lh),
            painter: _CropPainter(image: image, box: b, radius: cam.bw * 0.006, dark: dark),
          ),
        ),
      );
    }

    // 重点的序号：画在屏幕上，大小不跟着推近变
    if (editing) {
      for (final (k, f) in focus.indexed) {
        final b = f.box;
        if (b == null) continue;
        final at = MatrixUtils.transformPoint(boardM, Offset((b[0] + 0.012) * cam.bw, (b[1] + 0.02) * cam.bh));
        children.add(
          Positioned(
            left: at.dx - 11,
            top: at.dy - 11,
            child: IgnorePointer(child: _Badge(k + 1)),
          ),
        );
      }
    }
    return Stack(clipBehavior: Clip.none, children: children);
  }

  static Widget _placed(Matrix4 m, Widget child) => Positioned(
    left: 0,
    top: 0,
    child: Transform(transform: m, child: child),
  );
}

/// 风格往前或往后一个（到头接着绕）。
void _stepStyle(YunjingController c, int step) {
  final i = yunjingStyles.indexOf(c.style);
  c.setStyle(yunjingStyles[(i + step) % yunjingStyles.length]);
}

/// 行优先写 4×4 矩阵。
Matrix4 _mat(List<List<double>> r) => Matrix4(
  r[0][0],
  r[1][0],
  r[2][0],
  r[3][0], //
  r[0][1],
  r[1][1],
  r[2][1],
  r[3][1],
  r[0][2],
  r[1][2],
  r[2][2],
  r[3][2],
  r[0][3],
  r[1][3],
  r[2][3],
  r[3][3],
);

/// 这一帧的镜头：和小程序里一样，看板上 (u, v)，从 yaw、pitch 的方向，距离按推近倍数；
/// 再投到取景器上（取景器里按 16:9 的画框算，铺满宽或高）。给出“板上像素 → 取景器像素”的矩阵。
class _Camera {
  _Camera(List<double> f, Size view, double aspect) : ch = _boardW / aspect {
    final (u, v, z, yaw, pitch, roll) = (f[0], f[1], f[2], f[3], f[4], f[5]);
    bob = f[6];
    // 画框比取景器小一圈：四周留出放提示、幅度的地方
    final fw = math.min(view.width, view.height * 16 / 9) * 0.84;
    bw = fw * _boardW / (2 * _fullDist * _tanHalf);
    bh = bw / aspect;
    final look = [(u - 0.5) * _boardW, (0.5 - v) * ch + bob, _front];
    final dir = [math.cos(pitch) * math.sin(yaw), math.sin(pitch), math.cos(pitch) * math.cos(yaw)];
    final dist = _fullDist / z;
    final pos = [for (var i = 0; i < 3; i++) look[i] + dir[i] * dist];
    final fwd = [-dir[0], -dir[1], -dir[2]];
    var r = [-fwd[2], 0.0, fwd[0]];
    final rl = math.sqrt(r[0] * r[0] + r[2] * r[2]);
    r = rl < 1e-9 ? [1.0, 0.0, 0.0] : [r[0] / rl, 0.0, r[2] / rl];
    final up = [r[1] * fwd[2] - r[2] * fwd[1], r[2] * fwd[0] - r[0] * fwd[2], r[0] * fwd[1] - r[1] * fwd[0]];
    double dot(List<double> a, List<double> b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    final viewM = _mat([
      [r[0], r[1], r[2], -dot(r, pos)],
      [up[0], up[1], up[2], -dot(up, pos)],
      [-fwd[0], -fwd[1], -fwd[2], dot(fwd, pos)],
      [0, 0, 0, 1],
    ]);
    final cs = math.cos(roll), sn = math.sin(roll);
    final rollM = _mat([
      [cs, sn, 0, 0],
      [-sn, cs, 0, 0],
      [0, 0, 1, 0],
      [0, 0, 0, 1],
    ]);
    final k = (fw / 2) / _tanHalf, cx = view.width / 2, cy = view.height / 2 - 4;
    final proj = _mat([
      [k, 0, -cx, 0],
      [0, -k, -cy, 0],
      [0, 0, 0, 1],
      [0, 0, -1, 0],
    ]);
    _vp = proj..multiply(rollM..multiply(viewM));
  }

  final double ch;
  late final double bob;
  late final double bw, bh;
  late final Matrix4 _vp;

  /// 世界里的一块平面（世界矩阵把它自己的像素坐标摆进摄影棚）。
  Matrix4 plane(Matrix4 world) => _vp.clone()..multiply(world);

  /// 画面板：像素 (0,0)～(bw,bh) 摆成板宽 2.0、正面朝镜头。
  Matrix4 board() => plane(
    _mat([
      [_boardW / bw, 0, 0, -_boardW / 2],
      [0, -ch / bh, 0, ch / 2 + bob],
      [0, 0, 1, _front],
      [0, 0, 0, 1],
    ]),
  );

  /// 一块浮起的重点：中心在 (x, y, z)，放大 s 倍，自己的大小 lw×lh 像素。
  Matrix4 layer(double x, double y, double z, double s, double lw, double lh) {
    final sx = s * _boardW / bw, sy = s * ch / bh;
    return plane(
      _mat([
        [sx, 0, 0, x - sx * lw / 2],
        [0, -sy, 0, y + bob + sy * lh / 2],
        [0, 0, 1, z],
        [0, 0, 0, 1],
      ]),
    );
  }
}

/// 画面板：画面、聚光压暗、点击光圈、可以点的重点框。
class _BoardPainter extends CustomPainter {
  _BoardPainter({
    required this.image,
    required this.dark,
    required this.radius,
    required this.dims,
    required this.rings,
    required this.outlines,
  });

  final ui.Image? image;
  final bool dark;
  final double radius;
  final List<(List<double>, double)> dims;
  final List<(double, double, double)> rings;
  final List<List<double>> outlines;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    canvas.drawRRect(
      rr.shift(Offset(0, size.height * 0.02)),
      Paint()
        ..color = Colors.black.withValues(alpha: dark ? 0.5 : 0.18)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, size.width * 0.025),
    );
    canvas.save();
    canvas.clipRRect(rr);
    if (image case final img?) {
      canvas.drawImageRect(
        img,
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        rect,
        Paint()..filterQuality = FilterQuality.medium,
      );
    } else {
      canvas.drawRect(rect, Paint()..color = dark ? const Color(0xFF2A2A31) : const Color(0xFFDCDCE0));
    }
    for (final (b, on) in dims) {
      if (on <= 0.001) continue;
      final path = Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(rect)
        ..addRRect(RRect.fromRectAndRadius(_box(b, size), Radius.circular(radius * 0.35)));
      canvas.drawPath(path, Paint()..color = Colors.black.withValues(alpha: 0.62 * on));
    }
    for (final (u, v, q) in rings) {
      final s = q * q * (3 - 2 * q);
      final r = size.width * (0.004 + 0.031 * s);
      final a = 0.95 * math.pow(1 - q, 1.4);
      final at = Offset(u * size.width, v * size.height);
      canvas.drawCircle(
        at,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = size.width * 0.004
          ..color = const Color(0xFF7722EE).withValues(alpha: a * 0.5),
      );
      canvas.drawCircle(
        at,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = size.width * 0.002
          ..color = Colors.white.withValues(alpha: a),
      );
    }
    for (final b in outlines) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(_box(b, size), Radius.circular(radius * 0.4)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.5, size.width * 0.0025)
          ..color = FjColors.purpleBright.withValues(alpha: 0.85),
      );
    }
    canvas.restore();
    canvas.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = dark ? const Color(0x26FFFFFF) : const Color(0x1F000000),
    );
  }

  static Rect _box(List<double> b, Size s) =>
      Rect.fromLTWH(b[0] * s.width, b[1] * s.height, b[2] * s.width, b[3] * s.height);

  @override
  bool shouldRepaint(_BoardPainter old) => true;
}

/// 浮起的一块：画面上剪下来的那一块。
class _CropPainter extends CustomPainter {
  _CropPainter({required this.image, required this.box, required this.radius, required this.dark});

  final ui.Image? image;
  final List<double> box;
  final double radius;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final rr = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.save();
    canvas.clipRRect(rr);
    if (image case final img?) {
      final iw = img.width.toDouble(), ih = img.height.toDouble();
      canvas.drawImageRect(
        img,
        Rect.fromLTWH(box[0] * iw, box[1] * ih, box[2] * iw, box[3] * ih),
        Offset.zero & size,
        Paint()..filterQuality = FilterQuality.medium,
      );
    } else {
      canvas.drawRect(Offset.zero & size, Paint()..color = dark ? const Color(0xFF34343C) : const Color(0xFFE6E6EA));
    }
    canvas.restore();
    canvas.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = const Color(0x22000000),
    );
  }

  @override
  bool shouldRepaint(_CropPainter old) => true;
}

class _Badge extends StatelessWidget {
  const _Badge(this.n);

  final int n;

  @override
  Widget build(BuildContext context) => Container(
    width: 22,
    height: 22,
    alignment: Alignment.center,
    decoration: const BoxDecoration(
      color: FjColors.purple,
      shape: BoxShape.circle,
      boxShadow: [BoxShadow(color: Color(0x55000000), blurRadius: 6, offset: Offset(0, 2))],
    ),
    child: Text(
      '$n',
      style: const TextStyle(fontSize: 13.5, height: 1, color: Colors.white, fontWeight: FontWeight.w600),
    ),
  );
}

/// 取景器右边的幅度：强、中、轻竖着排，当前那档亮；可以点，也可以在画面上上下拖。
class _AmpMeter extends StatelessWidget {
  const _AmpMeter({required this.value, required this.dark, required this.lit, required this.onChanged});

  final String value;
  final bool dark;
  final bool lit;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final ink = dark ? Colors.white : FjColors.textStrong;
    return AnimatedOpacity(
      opacity: lit ? 1 : 0.55,
      duration: const Duration(milliseconds: 200),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
        decoration: BoxDecoration(
          color: dark ? const Color(0x1FFFFFFF) : const Color(0xB3FFFFFF),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final a in yunjingAmps.reversed)
              Semantics(
                button: true,
                selected: a == value,
                label: '幅度$a',
                child: GestureDetector(
                  onTap: () => onChanged(a),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: 28,
                    height: 28,
                    margin: const EdgeInsets.symmetric(vertical: 1),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: a == value ? FjColors.purple : Colors.transparent,
                      shape: BoxShape.circle,
                    ),
                    child: Text(
                      a,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1,
                        color: a == value ? Colors.white : ink.withValues(alpha: 0.75),
                        fontWeight: a == value ? FontWeight.w600 : FontWeight.normal,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 取景器上的小标签（出片中、拖进来）。
class _Tag extends StatelessWidget {
  const _Tag({required this.text, required this.dark, this.color});

  final String text;
  final bool dark;
  final Color? color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(
      color: dark ? const Color(0x99000000) : const Color(0xE6FFFFFF),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Text(text, style: TextStyle(fontSize: 14, color: color ?? (dark ? Colors.white : FjColors.textStrong))),
  );
}

/// 取景器中间的状态：分析录屏、出错、不能用。
class _Status extends StatelessWidget {
  const _Status({required this.text, required this.dark, this.icon, this.spinner = false});

  final String text;
  final bool dark;
  final IconData? icon;
  final bool spinner;

  @override
  Widget build(BuildContext context) {
    final ink = dark ? Colors.white : FjColors.textStrong;
    return IgnorePointer(
      // 左右让出“强中轻”那一条（宽 36、离边 12），字长了折行，不压住它（5.47.5）。
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 60),
        alignment: Alignment.center,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 420),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: dark ? const Color(0xB3000000) : const Color(0xF2FFFFFF),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (spinner)
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: dark ? Colors.white : FjColors.purple),
                )
              else if (icon != null)
                Icon(icon, size: 18, color: dark ? const Color(0xFFFFB74D) : FjColors.error),
              const SizedBox(width: 8),
              Flexible(
                child: Text(text, style: TextStyle(fontSize: 14.5, color: ink)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 取景器下面铺的底：和成片一样的深色、浅色，透明就铺棋盘格。
class _Backdrop extends StatelessWidget {
  const _Backdrop({required this.look});

  final String look;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: const Duration(milliseconds: 260),
    // 默认布局给的是松约束，底会缩成 0；铺满才看得见。
    layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
    child: switch (look) {
      '浅色' => const ColoredBox(key: ValueKey('浅色'), color: Color(0xFFE8E6E2)),
      '透明' => const CustomPaint(key: ValueKey('透明'), painter: _Checker(), child: SizedBox.expand()),
      _ => const DecoratedBox(key: ValueKey('深色'), decoration: _darkBackdrop),
    },
  );
}

const _darkBackdrop = BoxDecoration(
  gradient: RadialGradient(center: Alignment(0, -0.6), radius: 1.3, colors: [Color(0xFF34333B), Color(0xFF15151A)]),
);

class _Checker extends CustomPainter {
  const _Checker({this.cell = 12, this.strong = false});

  final double cell;

  /// 小圆点里的格子对比强一点，看得出是棋盘格。
  final bool strong;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = strong ? Colors.white : const Color(0xFFF4F4F6));
    final dark = Paint()..color = strong ? const Color(0xFFBDBDC6) : const Color(0xFFE2E2E8);
    for (var y = 0; y * cell < size.height; y++) {
      for (var x = y % 2; x * cell < size.width; x += 2) {
        canvas.drawRect(Rect.fromLTWH(x * cell, y * cell, cell, cell), dark);
      }
    }
  }

  @override
  bool shouldRepaint(_Checker oldDelegate) => false;
}

// MARK: 下面的控制

/// 风格转盘：像手机相机切模式，选中的在正中、紫色，别的往两边排、越远越淡。
/// 点一下、滚轮、左右拖都能换。
class _StyleDial extends StatefulWidget {
  const _StyleDial({required this.value, required this.onChanged});

  final String value;
  final ValueChanged<String> onChanged;

  @override
  State<_StyleDial> createState() => _StyleDialState();
}

class _StyleDialState extends State<_StyleDial> {
  static const _gap = 26.0;
  static const _style = TextStyle(fontSize: 15, fontWeight: FontWeight.w600, height: 1);
  late final List<double> _widths = [
    for (final s in yunjingStyles)
      (TextPainter(
        text: TextSpan(text: s, style: _style),
        textDirection: TextDirection.ltr,
      )..layout()).width,
  ];
  double _drag = 0;
  DateTime _lastWheel = DateTime(0);

  int get _index => yunjingStyles.indexOf(widget.value);

  /// 第 i 个名字的中心离第一个名字左边多远。
  double _center(int i) {
    var x = 0.0;
    for (var k = 0; k < i; k++) {
      x += _widths[k] + _gap;
    }
    return x + _widths[i] / 2;
  }

  void _step(int d) {
    final i = (_index + d).clamp(0, yunjingStyles.length - 1);
    if (i != _index) widget.onChanged(yunjingStyles[i]);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: (e) {
        if (e is! PointerScrollEvent) return;
        final d = e.scrollDelta.dy != 0 ? e.scrollDelta.dy : e.scrollDelta.dx;
        if (d == 0) return;
        GestureBinding.instance.pointerSignalResolver.register(e, (_) {
          final now = DateTime.now();
          if (now.difference(_lastWheel) < const Duration(milliseconds: 160)) return;
          _lastWheel = now;
          _step(d > 0 ? 1 : -1);
        });
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => _drag = 0,
        onHorizontalDragUpdate: (d) {
          _drag += d.delta.dx;
          if (_drag.abs() > 42) {
            _step(_drag < 0 ? 1 : -1);
            _drag = 0;
          }
        },
        child: SizedBox(
          height: 34,
          child: ShaderMask(
            shaderCallback: (r) => const LinearGradient(
              colors: [Color(0x00000000), Color(0xFF000000), Color(0xFF000000), Color(0x00000000)],
              stops: [0, 0.18, 0.82, 1],
            ).createShader(r),
            blendMode: BlendMode.dstIn,
            child: LayoutBuilder(
              builder: (context, box) => TweenAnimationBuilder<double>(
                tween: Tween(end: box.maxWidth / 2 - _center(_index)),
                duration: const Duration(milliseconds: 280),
                curve: Curves.easeOutCubic,
                builder: (context, x, _) => Stack(
                  clipBehavior: Clip.none,
                  children: [
                    for (final (i, s) in yunjingStyles.indexed)
                      Positioned(
                        left: x + _center(i) - _widths[i] / 2 - _gap / 2,
                        top: 0,
                        bottom: 0,
                        child: Semantics(
                          button: true,
                          selected: i == _index,
                          label: '风格$s',
                          child: GestureDetector(
                            onTap: () => widget.onChanged(s),
                            child: Container(
                              width: _widths[i] + _gap,
                              alignment: Alignment.center,
                              color: Colors.transparent,
                              child: AnimatedDefaultTextStyle(
                                duration: const Duration(milliseconds: 200),
                                style: _style.copyWith(
                                  color: i == _index ? FjColors.purple : FjColors.textFaint,
                                  fontWeight: i == _index ? FontWeight.w600 : FontWeight.normal,
                                ),
                                child: Text(s),
                              ),
                            ),
                          ),
                        ),
                      ),
                    // 选中的下面一个小点
                    Positioned(
                      left: box.maxWidth / 2 - 2,
                      bottom: 1,
                      child: Container(
                        width: 4,
                        height: 4,
                        decoration: const BoxDecoration(color: FjColors.purple, shape: BoxShape.circle),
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

/// 底色三个小圆点：深色、浅色、透明（棋盘格）。选中的外面一圈紫。
class _LookDots extends StatelessWidget {
  const _LookDots({required this.value, required this.onChanged});

  final String value;
  final ValueChanged<String> onChanged;

  static const _tips = {'深色': '深色底，出 MP4', '浅色': '浅色底带影子，出 MP4', '透明': '透明底，出 MOV，能叠在别的画面上'};

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final l in yunjingLooks)
        Tooltip(
          message: _tips[l]!,
          waitDuration: const Duration(milliseconds: 400),
          child: Semantics(
            button: true,
            selected: l == value,
            label: '背景$l',
            child: GestureDetector(
              onTap: () => onChanged(l),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                width: 30,
                height: 30,
                margin: const EdgeInsets.only(right: 6),
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: l == value ? FjColors.purple : Colors.transparent, width: 2),
                ),
                child: ClipOval(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0x40000000)),
                    ),
                    child: switch (l) {
                      '浅色' => const ColoredBox(color: Color(0xFFFFFFFF)),
                      '透明' => const CustomPaint(painter: _Checker(cell: 5, strong: true), child: SizedBox.expand()),
                      _ => const DecoratedBox(decoration: _darkBackdrop),
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

/// 快门：紫色实心圆外一圈环。出片时环变成进度、中间变成方块，再按就停。示例时灰着。
class _Shutter extends StatefulWidget {
  const _Shutter({required this.enabled, required this.progress, required this.onTap});

  final bool enabled;
  final double? progress;
  final VoidCallback onTap;

  @override
  State<_Shutter> createState() => _ShutterState();
}

class _ShutterState extends State<_Shutter> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final shooting = widget.progress != null;
    final live = widget.enabled || shooting;
    final color = live ? (_hover ? FjColors.purpleBright : FjColors.purple) : const Color(0xFFC9C6D3);
    return Semantics(
      button: true,
      enabled: live,
      label: shooting ? '停止出片' : '出片',
      child: Tooltip(
        message: shooting ? '停止' : (widget.enabled ? '出高清成片，放在${ConvertOutput.name}' : '先拖入截图或录屏'),
        waitDuration: const Duration(milliseconds: 500),
        child: MouseRegion(
          cursor: live ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            onTapDown: live ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: live
                ? (_) {
                    setState(() => _down = false);
                    widget.onTap();
                  }
                : null,
            child: AnimatedScale(
              scale: _down ? 0.92 : 1,
              duration: const Duration(milliseconds: 90),
              child: SizedBox(
                width: 60,
                height: 60,
                child: CustomPaint(
                  painter: _ShutterRing(color: color, progress: widget.progress),
                  child: Center(
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      width: shooting ? 20 : 46,
                      height: shooting ? 20 : 46,
                      decoration: BoxDecoration(
                        color: shooting ? const Color(0xFFFF4D4F) : color,
                        borderRadius: BorderRadius.circular(shooting ? 5 : 23),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShutterRing extends CustomPainter {
  _ShutterRing({required this.color, required this.progress});

  final Color color;
  final double? progress;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 1.5;
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = progress == null ? color : const Color(0x33FF4D4F),
    );
    if (progress case final p?) {
      canvas.drawArc(
        Rect.fromCircle(center: c, radius: r),
        -math.pi / 2,
        2 * math.pi * p.clamp(0.02, 1),
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..strokeCap = StrokeCap.round
          ..color = const Color(0xFFFF4D4F),
      );
    }
  }

  @override
  bool shouldRepaint(_ShutterRing old) => old.color != color || old.progress != progress;
}

/// 快门右边：取景器里是哪个文件（几个文件就写几个），点 × 回到示例。
class _FileTag extends StatelessWidget {
  const _FileTag({required this.controller});

  final YunjingController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.isDemo) return const SizedBox.shrink();
    final shown = p.basename(c.files[c.previewIndex]);
    final name = c.files.length == 1 ? shown : '$shown 等 ${c.files.length} 个';
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13.5, color: FjColors.textMuted),
          ),
        ),
        if (c.shooting == null)
          IconButton(
            tooltip: '拿掉，回到示例',
            onPressed: c.clear,
            iconSize: 16,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close_rounded, color: FjColors.textFaint),
          ),
      ],
    );
  }
}
