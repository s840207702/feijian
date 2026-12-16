import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../services/batch_watch.dart';
import '../theme.dart';
import 'fj_dialog.dart';

/// 完成对话框里的“失败”一栏：几个没成，下面一个个列文件名和原因，各占一行（复审 B12：
/// 以前名字和原因挤在三行里，名字一长原因就看不见了）。
///
/// 先列两个，多的点“看全部”展开（里面自己滚，不把对话框撑出窗口）；“复制”把全部名字和原因原样复制走。
class FailureList extends StatefulWidget {
  const FailureList({super.key, required this.count, required this.errors});

  /// 几个没成，带量词，例如“3 个片段”。
  final String count;
  final List<BatchError> errors;

  static const _few = 2;

  @override
  State<FailureList> createState() => _FailureListState();
}

class _FailureListState extends State<FailureList> {
  bool _all = false, _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(
      ClipboardData(text: [for (final e in widget.errors) '${e.name}\n${e.reason}'].join('\n\n')),
    );
    if (!mounted) return;
    setState(() => _copied = true);
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 1600), () => setState(() => _copied = false));
  }

  Widget _link(String key, String label, VoidCallback onPressed) => TextButton(
    key: ValueKey(key),
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: FjColors.purple,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      minimumSize: const Size(0, 28),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
    ),
    child: Text(label),
  );

  static final _name = FjType.caption.copyWith(color: FjInk.body);

  /// 一行放得下就写全，放不下省中间：一批片段常常只有最后的“第几段”不同。
  String _fit(BuildContext context, String name, double width) {
    final style = DefaultTextStyle.of(context).style.merge(_name), scaler = MediaQuery.textScalerOf(context);
    for (var n = 80; n > 8; n -= 2) {
      final text = shortName(name, width: n);
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout();
      final fits = painter.width <= width;
      painter.dispose();
      if (fits) return text;
    }
    return shortName(name, width: 8);
  }

  Widget _item(BatchError e, {required bool full}) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (full)
          Text(e.name, style: _name)
        else
          LayoutBuilder(
            builder: (context, box) =>
                Text(_fit(context, e.name, box.maxWidth), maxLines: 1, overflow: TextOverflow.ellipsis, style: _name),
          ),
        Text(full ? e.reason.trim() : shortReason(e.reason), style: FjType.caption.copyWith(color: FjInk.warning)),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final errors = widget.errors;
    final more = errors.length > FailureList._few;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          alignment: Alignment.centerRight,
          children: [
            FjInfoRow(icon: Icons.warning_amber_rounded, label: '失败', value: widget.count, warn: true),
            if (errors.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (more)
                      _link('failures-all', _all ? '收起' : '看全部 ${errors.length} 个', () => setState(() => _all = !_all)),
                    _link('failures-copy', _copied ? '已复制' : '复制', _copy),
                  ],
                ),
              ),
          ],
        ),
        if (errors.isNotEmpty)
          Padding(
            // 左边和上一行的“失败”两个字对齐。
            padding: const EdgeInsets.only(left: 38, right: 14, bottom: 4),
            child: _all
                ? ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 200),
                    child: ListView.builder(
                      key: const ValueKey('failures-list'),
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      itemCount: errors.length,
                      itemBuilder: (context, i) => _item(errors[i], full: true),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final e in errors.take(FailureList._few)) _item(e, full: false)],
                  ),
          ),
      ],
    );
  }
}
