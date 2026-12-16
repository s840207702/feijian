import 'dart:async';
import 'dart:ui' show AppExitType;

import 'package:flutter/services.dart' show ServicesBinding;
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_update.dart';
import '../services/app_updater.dart';
import '../theme.dart';
import '../widgets/fj_dialog.dart';
import '../widgets/focus_tap.dart';

/// 打开下载页（网站上的非剪落地页），由用户自己下载新版安装。
Future<void> openDownloadPage([String? url]) => launchUrl(
  Uri.parse(url ?? AppUpdate.instance?.downloadUrl ?? AppUpdate.downloadPage),
  mode: LaunchMode.externalApplication,
);

/// 写在窗口标题后面的一句；没什么要说时为 null。
String? updateHint(AppUpdater updater) => switch (updater.phase) {
  UpdatePhase.downloading => '新版下载中 ${updater.percent}%',
  UpdatePhase.ready => '新版下好了，退出时换',
  _ when updater.update.hasUpdate => '有新版本 ${updater.update.info!.latest}',
  _ => null,
};

/// 更新窗口（2026-12-15 你看过设计图定的）：发现新版、下载中、下好了、没下载下来都是这一个窗口，大小不变，
/// 只换标题、下面那行字和按钮。下载时关掉窗口照样接着下。
Future<void> showUpdateDialog(BuildContext context, AppUpdater updater) async {
  if (updater.update.info == null) return;
  await showFjDialog<void>(context, builder: (_) => _UpdateDialog(updater));
}

class _UpdateDialog extends StatelessWidget {
  const _UpdateDialog(this.updater);

  final AppUpdater updater;

  static String _mb(int bytes) => (bytes / 1024 / 1024).round().clamp(1, 1 << 20).toString();

  Future<void> _reopen() async {
    // 换的活交出去了才退出；交不出去时窗口会写“没换成”。
    if (await updater.prepareReopen()) await ServicesBinding.instance.exitApplication(AppExitType.cancelable);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([updater, updater.update]),
      builder: (context, _) {
        final info = updater.update.info!;
        final version = updater.stagedVersion ?? info.latest;
        void close() => Navigator.pop(context);
        final web = FjAction(updater.canInstall ? '去网页下载' : '去下载', () {
          close();
          unawaited(openDownloadPage(info.download));
        });
        final (String title, IconData icon, Widget slot, List<FjAction> actions) = switch (updater.phase) {
          UpdatePhase.idle when !updater.canInstall => (
            '有新版本 $version',
            Icons.rocket_launch_outlined,
            const _Line('会打开非剪的网页，下载后换上，设置都在。'),
            [FjAction.secondary('以后再说', close), web],
          ),
          UpdatePhase.idle => (
            '有新版本 $version',
            Icons.rocket_launch_outlined,
            _Line(
              updater.target!.moved
                  ? '共 ${_mb(updater.total)} MB，新版会放进“应用程序”文件夹，设置都在。'
                  : '共 ${_mb(updater.total)} MB，换好后自动打开，设置都在。',
            ),
            [FjAction.secondary('以后再说', close), FjAction('更新', updater.start)],
          ),
          UpdatePhase.downloading => (
            '正在下载 $version',
            Icons.rocket_launch_outlined,
            _Progress(
              value: updater.percent / 100,
              left:
                  '${updater.received == 0 ? 0 : _mb(updater.received)} / ${_mb(updater.total)} MB'
                  '${updater.slow
                      ? '，太慢的话可以去网页用网盘下'
                      : updater.usingFull
                      ? '，改下完整安装包'
                      : ''}',
              // 小包几秒就下完，接着要拼好、核对：别让人对着 100% 干等。
              right: updater.finishing ? '快好了' : '${updater.percent}%',
            ),
            [
              // 太慢时换成去网页（那里有网盘），这边就不接着下了。
              FjAction.secondary(updater.slow ? '去网页下载' : '取消', () {
                final web = updater.slow;
                updater.cancel();
                close();
                if (web) unawaited(openDownloadPage(info.download));
              }),
              FjAction('后台下载', close),
            ],
          ),
          UpdatePhase.ready => (
            '$version 下好了',
            Icons.rocket_launch_outlined,
            const _Line('重新打开就是新版，只要几秒。', icon: Icons.check_circle_rounded, color: FjInk.success),
            [FjAction.secondary('退出时再换', close), FjAction('重新打开', _reopen)],
          ),
          UpdatePhase.failed => (
            updater.applyFailed ? '没换成新版' : '没下载下来',
            updater.applyFailed ? Icons.sync_problem_rounded : Icons.cloud_off_rounded,
            _Line('${updater.error}。现在的版本照常能用。', icon: Icons.error_rounded, color: FjInk.danger),
            [FjAction.secondary(web.label, web.onPressed), if (updater.canInstall) FjAction('重试', updater.start)],
          ),
        };
        return FjDialog(
          width: 400,
          onEnter: actions.last.onPressed,
          children: [
            FjDialogHeader(title, subtitle: '你现在用的是 ${updater.update.currentVersion}', icon: icon),
            if (updater.update.mustUpdate) ...[
              const FjNote('这个版本有些功能已经用不了，建议尽快更新。', color: FjInk.warning),
              const SizedBox(height: 14),
            ],
            if (info.notes.isNotEmpty) ...[
              const Text('这次更新', style: FjType.label),
              const SizedBox(height: 8),
              for (final n in info.notes) _Note(n),
              const SizedBox(height: 10),
            ],
            const Divider(height: 1, thickness: 1, color: FjInk.line),
            // 固定高度：换状态时窗口不跳。
            SizedBox(height: 60, child: Center(child: slot)),
            // 换状态时按钮整组重建，焦点回到主按钮上。
            FjDialogActions(key: ValueKey(updater.phase), actions, top: 8),
          ],
        );
      },
    );
  }
}

/// “这次更新”里的一条。
class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 5,
          height: 5,
          margin: const EdgeInsets.only(top: 10, right: 10, left: 2),
          decoration: const BoxDecoration(color: FjColors.purple, shape: BoxShape.circle),
        ),
        Expanded(child: Text(text, style: FjType.body.copyWith(fontSize: 15, height: 1.6))),
      ],
    ),
  );
}

/// 按钮上面那一行字；带图标时是结果（下好了、没成）。
class _Line extends StatelessWidget {
  const _Line(this.text, {this.icon, this.color});

  final String text;
  final IconData? icon;
  final Color? color;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      if (icon != null) ...[Icon(icon, size: 18, color: color), const SizedBox(width: 8)],
      Expanded(
        child: Text(
          text,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: FjType.body.copyWith(fontSize: 14.5, height: 1.5, color: icon == null ? FjInk.caption : FjInk.body),
        ),
      ),
    ],
  );
}

class _Progress extends StatelessWidget {
  const _Progress({required this.value, required this.left, required this.right});

  final double value;
  final String left;
  final String right;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisAlignment: MainAxisAlignment.center,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: value,
          minHeight: 6,
          color: FjColors.purple,
          backgroundColor: FjColors.button,
        ),
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(child: Text(left, style: FjType.caption)),
          Text(right, style: FjType.caption),
        ],
      ),
    ],
  );
}

/// 欢迎页右上角的小标记：有新版才亮，点开是更新窗口；放到后台下载时写下到多少，下好了写“退出时换”。
/// 本机版本已低于最低可用版本时，每次启动自动弹一次更新窗口。
class UpdateBadge extends StatefulWidget {
  const UpdateBadge({super.key, required this.updater});

  final AppUpdater updater;

  @override
  State<UpdateBadge> createState() => _UpdateBadgeState();
}

class _UpdateBadgeState extends State<UpdateBadge> {
  /// 必须更新的提示每次运行只自动弹一次。
  static bool _promptedThisRun = false;

  late final _changes = Listenable.merge([widget.updater, widget.updater.update]);

  @override
  void initState() {
    super.initState();
    _changes.addListener(_changed);
    _maybePrompt();
  }

  @override
  void dispose() {
    _changes.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    _maybePrompt();
  }

  void _maybePrompt() {
    final u = widget.updater.update;
    if (_promptedThisRun || !u.mustUpdate || !u.hasUpdate) return;
    _promptedThisRun = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(showUpdateDialog(context, widget.updater));
    });
  }

  @override
  Widget build(BuildContext context) {
    final updater = widget.updater;
    // 没有新版时什么都不显示：当前版本号窗口标题上已经有了。
    if (!updater.update.hasUpdate) return const SizedBox.shrink();
    final label = switch (updater.phase) {
      UpdatePhase.downloading => '正在下载 ${updater.percent}%',
      UpdatePhase.ready => '下好了，退出时换',
      _ => '新版本 ${updater.update.info!.latest}',
    };
    return Tooltip(
      message: '有新版本，点开看看',
      waitDuration: const Duration(milliseconds: 400),
      child: FocusTap(
        label: label,
        onTap: () => showUpdateDialog(context, updater),
        builder: (context, hover, focused) => AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: hover ? FjColors.purpleTintHover : FjColors.purpleTint,
            borderRadius: BorderRadius.circular(14),
            border: focused ? Border.all(color: FjColors.purple.withValues(alpha: 0.5), width: 1.5) : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(color: FjColors.purple, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(fontSize: 14, height: 1, color: FjColors.purple, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
