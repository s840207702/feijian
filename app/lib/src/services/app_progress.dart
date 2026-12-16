import 'package:material_ui/material_ui.dart';

/// 不经过 FFmpeg 任务队列的进度（例如语音识别、链接下载），显示在顶部进度条上，
/// 文字格式与 4.0 相同：`65% - 正在识别文案...`。
class AppProgress {
  AppProgress._();

  static final ValueNotifier<AppProgressValue?> current = ValueNotifier(null);

  static void set(int percent, String status) =>
      current.value = AppProgressValue(percent.clamp(0, 100), status, DateTime.now());

  /// 自己点停的：停在哪就是哪，写“已停止 · 做好 3 个”，和任务队列停下来时一样（不再另外弹提示）。
  /// [note] 是另外要说的一句，例如做好的也删掉了。
  static void stopped({int made = 0, String? note}) {
    final last = current.value;
    final at = last == null || last.percent >= 100 ? 0 : last.percent;
    final status = ['已停止', if (made > 0) '做好 $made 个', ?note].join(' · ');
    current.value = AppProgressValue(at, status, DateTime.now(), stopped: true);
  }

  /// 4.0 出错时把进度条归零。
  static void reset() => current.value = AppProgressValue(0, '', DateTime.now());
}

class AppProgressValue {
  const AppProgressValue(this.percent, this.status, this.at, {this.stopped = false});

  final int percent;
  final String status;
  final DateTime at;

  /// 停下来了：只写状态，不写百分比。
  final bool stopped;

  String get label => labelAt(percent);

  /// 进度条走到 [shown]% 时写的字（数字跟着紫色一起走，不会先跳过去）。
  String labelAt(int shown) => stopped ? status : (status.isEmpty ? '$shown%' : '$shown% - $status');
}
