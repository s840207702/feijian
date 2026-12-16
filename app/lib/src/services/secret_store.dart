import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'app_settings.dart';

/// 保存模型 key，不进设置文件。
/// macOS 存系统钥匙串；Windows 用系统的 DPAPI（只有当前 Windows 用户能解开）加密后存进 secrets.json。
abstract class SecretStore {
  Future<String?> read(String account);
  Future<void> write(String account, String value);
  Future<void> delete(String account);

  static SecretStore? _instance;
  static SecretStore get instance => _instance ??= Platform.isMacOS
      ? KeychainSecretStore()
      : Platform.isWindows
      ? DpapiSecretStore()
      : FileSecretStore();

  /// 测试时替换成内存实现。
  static set instance(SecretStore value) => _instance = value;
}

class KeychainSecretStore implements SecretStore {
  static const service = 'com.feige177.feijian.model-key';

  @override
  Future<String?> read(String account) async {
    final r = await Process.run('security', ['find-generic-password', '-s', service, '-a', account, '-w']);
    if (r.exitCode != 0) return null;
    final v = '${r.stdout}'.replaceAll(RegExp(r'\n$'), '');
    return v.isEmpty ? null : v;
  }

  /// 通过标准输入交给 `security -i`，key 不出现在进程参数里。
  @override
  Future<void> write(String account, String value) async {
    String q(String s) => '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
    if (value.contains('\n') || value.contains('\r')) throw ArgumentError('key 不能换行');
    final process = await Process.start('security', ['-i']);
    process.stdin.writeln('add-generic-password -U -s ${q(service)} -a ${q(account)} -w ${q(value)}');
    await process.stdin.close();
    final err = await process.stderr.transform(utf8.decoder).join();
    await process.stdout.drain<void>();
    if (await process.exitCode != 0 || err.trim().isNotEmpty) {
      throw FileSystemException('存进钥匙串失败：${err.trim()}');
    }
  }

  @override
  Future<void> delete(String account) async {
    await Process.run('security', ['delete-generic-password', '-s', service, '-a', account]);
  }
}

class FileSecretStore implements SecretStore {
  FileSecretStore([File? file]) : file = file ?? File(p.join(AppSettings.defaultDirectory(), 'secrets.json'));

  final File file;

  Map<String, Object?> _load() {
    try {
      return (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return {};
    }
  }

  @override
  Future<String?> read(String account) async {
    final v = _load()[account];
    return v is String ? v : null;
  }

  @override
  Future<void> write(String account, String value) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode({..._load(), account: value}), flush: true);
  }

  @override
  Future<void> delete(String account) async {
    if (!file.existsSync()) return;
    await file.writeAsString(jsonEncode(_load()..remove(account)), flush: true);
  }
}

/// 测试用。
class MemorySecretStore implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String account) async => values[account];
  @override
  Future<void> write(String account, String value) async => values[account] = value;
  @override
  Future<void> delete(String account) async => values.remove(account);
}

/// Windows：用 DPAPI 加密后存文件（`{"dpapi": "base64"}`）。旧版存的明文读到时顺手加密。
/// 加解密通过 PowerShell 完成，key 走标准输入，不出现在命令行参数里。PowerShell 5 默认按系统代码页（中文系统是 GBK）
/// 读写标准输入输出，这里统一改成 UTF-8。
class DpapiSecretStore extends FileSecretStore {
  DpapiSecretStore([super.file]);

  static const _protect =
      r"[Console]::InputEncoding=[Text.Encoding]::UTF8; [Console]::OutputEncoding=[Text.Encoding]::UTF8; "
      r"$in=[Console]::In.ReadToEnd(); Add-Type -AssemblyName System.Security; "
      r"[Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($in),$null,'CurrentUser'))";
  static const _unprotect =
      r"[Console]::InputEncoding=[Text.Encoding]::UTF8; [Console]::OutputEncoding=[Text.Encoding]::UTF8; "
      r"$in=[Console]::In.ReadToEnd().Trim(); Add-Type -AssemblyName System.Security; "
      r"[Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($in),$null,'CurrentUser'))";

  static Future<String> _powershell(String script, String input) async {
    final process = await Process.start('powershell', ['-NoProfile', '-NonInteractive', '-Command', script]);
    process.stdin.add(utf8.encode(input));
    await process.stdin.close();
    final out = await process.stdout.transform(utf8.decoder).join();
    final err = await process.stderr.transform(utf8.decoder).join();
    if (await process.exitCode != 0) throw FileSystemException('系统加密失败：${err.trim()}');
    return out.trim();
  }

  @override
  Future<String?> read(String account) async {
    final v = _load()[account];
    if (v is Map && v['dpapi'] is String) return _powershell(_unprotect, v['dpapi'] as String);
    if (v is String && v.isNotEmpty) {
      await write(account, v); // 旧版的明文：加密后重写
      return v;
    }
    return null;
  }

  @override
  Future<void> write(String account, String value) async {
    final sealed = await _powershell(_protect, value);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        ..._load(),
        account: {'dpapi': sealed},
      }),
      flush: true,
    );
  }
}
