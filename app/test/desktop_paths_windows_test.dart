import 'dart:io';

import 'package:feijian/src/services/desktop_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Windows 上桌面位置以系统说的为准（OneDrive、企业重定向都算在内），只在 Windows 上跑。
void main() {
  test('桌面位置和系统一致，并且存在', () async {
    await DesktopPaths.init();
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      "[Console]::OutputEncoding=[Text.Encoding]::UTF8; [Environment]::GetFolderPath('Desktop')",
    ]);
    final expected = '${r.stdout}'.trim();
    expect(expected, isNotEmpty);
    expect(p.equals(DesktopPaths.desktop(), expected), isTrue, reason: '${DesktopPaths.desktop()} vs $expected');
    expect(Directory(DesktopPaths.desktop()).existsSync(), isTrue);
  }, skip: Platform.isWindows ? null : '只在 Windows 上跑');

  test('下载文件夹和系统一致（挪到别的盘也认得）', () async {
    await DesktopPaths.init();
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      "[Console]::OutputEncoding=[Text.Encoding]::UTF8; (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path",
    ]);
    final expected = '${r.stdout}'.trim();
    expect(expected, isNotEmpty);
    expect(p.equals(DesktopPaths.downloads(), expected), isTrue, reason: '${DesktopPaths.downloads()} vs $expected');
  }, skip: Platform.isWindows ? null : '只在 Windows 上跑');
}
