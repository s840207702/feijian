import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../theme.dart';
import '../../widgets/fj_dialog.dart';
import 'convert_output.dart';

/// 处理面板底下一行：“桌面 ▾”胶囊 [OutputPlaceChip]，后面一句小字 [note]。
/// 转换、觅音、过滤共用（5.33.0 从转换面板拆出来），存放位置也是同一个：哪边改了，别的跟着变。
class OutputPlaceRow extends StatelessWidget {
  const OutputPlaceRow({super.key, required this.note, this.onChanged});

  final String note;

  /// 换了存放位置（面板借此刷新小字）。
  final VoidCallback? onChanged;

  /// 选的文件夹不在了时，小字换成这句（警告色）。
  static const missingNote = '选的文件夹找不到了，先存桌面';

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: ConvertOutput.changes,
    builder: (context, _, _) {
      final missing = ConvertOutput.missing;
      return Row(
        children: [
          OutputPlaceChip(onChanged: onChanged),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              missing ? missingNote : note,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: FjType.caption.copyWith(color: missing ? FjInk.warning : const Color(0xFFA9A6B8)),
            ),
          ),
        ],
      );
    },
  );
}

/// “桌面 ▾”胶囊：点开小菜单——桌面、最近用过的文件夹、选择其他文件夹、在访达中打开。
/// 去水印、加壳、运镜没有面板，单独放在页面上（5.44.0）。
class OutputPlaceChip extends StatefulWidget {
  const OutputPlaceChip({super.key, this.onChanged, this.maxWidth = 230});

  final VoidCallback? onChanged;
  final double maxWidth;

  @override
  State<OutputPlaceChip> createState() => _OutputPlaceChipState();
}

class _OutputPlaceChipState extends State<OutputPlaceChip> {
  void _changed() {
    if (!mounted) return;
    setState(() {});
    widget.onChanged?.call();
  }

  Future<void> _onPlace(String v) async {
    switch (v) {
      case ':desktop':
        await ConvertOutput.reset();
      case ':pick':
        final uri = await FilePicker.pickDirectory(dialogTitle: '选择存放成品的文件夹', initialDirectory: ConvertOutput.base());
        if (uri == null || !uri.isScheme('file')) return;
        await ConvertOutput.choose(uri.toFilePath());
      case ':open':
        await DesktopPaths.openFolder(ConvertOutput.base());
        return;
      default:
        await ConvertOutput.choose(v);
    }
    _changed();
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder(valueListenable: ConvertOutput.changes, builder: (context, _, _) => _chip());

  Widget _chip() {
    final missing = ConvertOutput.missing;
    final chosen = missing ? null : ConvertOutput.chosen;
    final onDesktop = chosen == null;
    PopupMenuItem<String> item(String value, IconData icon, String label, {bool checked = false}) => PopupMenuItem(
      value: value,
      height: 38,
      child: Row(
        children: [
          SizedBox(
            width: 22,
            child: checked ? const Icon(Icons.check_rounded, size: 17, color: FjColors.purple) : null,
          ),
          Icon(icon, size: 17, color: checked ? FjColors.purple : FjInk.body),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, color: checked ? FjColors.purple : FjInk.title),
            ),
          ),
        ],
      ),
    );
    return PopupMenuButton<String>(
      tooltip: ConvertOutput.base(),
      color: Colors.white,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      position: PopupMenuPosition.over,
      constraints: const BoxConstraints(minWidth: 210, maxWidth: 300),
      onSelected: _onPlace,
      itemBuilder: (_) => [
        item(':desktop', Icons.desktop_mac_outlined, '桌面', checked: onDesktop),
        for (final d in ConvertOutput.recent)
          item(d, Icons.folder_outlined, ConvertOutput.nameOf(d), checked: chosen != null && p.equals(d, chosen)),
        const PopupMenuDivider(height: 9),
        item(':pick', Icons.create_new_folder_outlined, '选择其他文件夹…'),
        item(':open', Icons.open_in_new_rounded, '在${DesktopPaths.fileManagerName}中打开'),
      ],
      child: Container(
        constraints: BoxConstraints(maxWidth: widget.maxWidth),
        padding: const EdgeInsets.fromLTRB(9, 4, 6, 4),
        decoration: BoxDecoration(color: const Color(0xFFF3F1F8), borderRadius: BorderRadius.circular(99)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(onDesktop ? Icons.desktop_mac_outlined : Icons.folder_outlined, size: 15, color: FjInk.body),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                ConvertOutput.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: FjInk.body),
              ),
            ),
            const Icon(Icons.expand_more_rounded, size: 17, color: FjInk.caption),
          ],
        ),
      ),
    );
  }
}
