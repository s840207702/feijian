import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/app_update.dart';
import 'package:feijian/src/services/app_updater.dart';
import 'package:feijian/src/shell/update_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

Map<String, Object?> versionFile({
  String latest = '5.6.0',
  String? min,
  Object? download = 'https://feige177.com/feijian/#download',
  List<Object?> notes = const ['封面页加了检查更新'],
  Map<String, Object?>? platforms,
}) => {
  'format': 'feijian-version/0.1',
  'latest': latest,
  'released': '2026-12-20',
  'minSupported': ?min,
  'download': download,
  'notes': notes,
  'platforms': ?platforms,
};

void main() {
  group('版本文件解析', () {
    test('正常文件；按平台取 latest / download', () {
      final info = UpdateInfo.parse(
        versionFile(
          platforms: {
            'windows': {'latest': '5.5.0', 'download': 'https://www.feige177.com/feijian/win'},
          },
        ),
        platform: 'macos',
      )!;
      expect(info.latest, '5.6.0');
      expect(info.download, 'https://feige177.com/feijian/#download');
      expect(info.notes, ['封面页加了检查更新']);
      final win = UpdateInfo.parse(
        versionFile(
          platforms: {
            'windows': {'latest': '5.5.0', 'download': 'https://www.feige177.com/feijian/win'},
          },
        ),
        platform: 'windows',
      )!;
      expect(win.latest, '5.5.0');
      expect(win.download, 'https://www.feige177.com/feijian/win');
    });

    test('Mac 的两种芯片各拿各的安装包；没有自己那份时不拿另一种的', () {
      expect(AppUpdate.macPlatform(Abi.macosArm64), 'macos');
      expect(AppUpdate.macPlatform(Abi.macosX64), 'macos-intel');
      Map<String, Object?> one(String name) => {
        'package': {'url': 'https://github.com/s840207702/feijian/$name.zip', 'size': 100, 'sha256': 'a' * 64},
      };
      final both = versionFile(platforms: {'macos': one('arm64'), 'macos-intel': one('intel')});
      expect(UpdateInfo.parse(both, platform: 'macos')!.package!.url, endsWith('/arm64.zip'));
      expect(UpdateInfo.parse(both, platform: 'macos-intel')!.package!.url, endsWith('/intel.zip'));
      final only = UpdateInfo.parse(versionFile(platforms: {'macos': one('arm64')}), platform: 'macos-intel')!;
      expect(only.latest, '5.6.0');
      expect(only.package, isNull, reason: '没有 Intel 的包就去网页下载');
    });

    test('格式不对的当没查到', () {
      expect(UpdateInfo.parse('<html>', platform: 'macos'), isNull);
      expect(UpdateInfo.parse({'latest': '5.6.0'}, platform: 'macos'), isNull, reason: '没有 format');
      expect(UpdateInfo.parse(versionFile(latest: '5.6'), platform: 'macos'), isNull);
      expect(UpdateInfo.parse(versionFile(latest: '5.6.0-beta'), platform: 'macos'), isNull);
      expect(UpdateInfo.parse(versionFile(min: 'abc'), platform: 'macos')!.minSupported, isNull);
    });

    test('下载地址只认非哥网站的 https，其余换成落地页', () {
      String dl(Object? url) => UpdateInfo.parse(versionFile(download: url), platform: 'macos')!.download;
      expect(dl('https://feige177.com/feijian/#download'), 'https://feige177.com/feijian/#download');
      expect(dl('https://pan.feige177.com/x'), 'https://pan.feige177.com/x');
      expect(dl('http://feige177.com/feijian/'), AppUpdate.downloadPage);
      expect(dl('https://feige177.com.evil.cn/'), AppUpdate.downloadPage);
      expect(dl('https://evilfeige177.com/'), AppUpdate.downloadPage);
      expect(dl('https://a@feige177.com/'), AppUpdate.downloadPage);
      expect(dl('file:///etc/passwd'), AppUpdate.downloadPage);
      expect(dl(null), AppUpdate.downloadPage);
    });

    test('安装包只认非哥网站、或和版本文件放在一起的；三样缺一样就当没有', () {
      const source = 'https://feige177.com/feijian/version.json';
      final sha = 'a' * 64;
      UpdatePackage? pkg(Object? json, {String from = source}) => UpdatePackage.parse(json, source: from);
      final ok = {'url': 'https://dl.feige177.com/feijian/x.zip', 'size': 100, 'sha256': sha};
      expect(pkg(ok)!.url, 'https://dl.feige177.com/feijian/x.zip');
      for (final bad in [
        'https://evil.cn/x.zip',
        'http://feige177.com/x.zip',
        'https://feige177.com.evil.cn/x.zip',
        'https://a@feige177.com/x.zip',
        'file:///tmp/x.zip',
        'x.zip',
      ]) {
        expect(pkg({...ok, 'url': bad}), isNull, reason: bad);
      }
      expect(pkg({...ok, 'size': 0}), isNull);
      expect(pkg({...ok, 'size': UpdatePackage.maxSize + 1}), isNull);
      expect(pkg({...ok, 'size': '100'}), isNull);
      expect(pkg({...ok, 'sha256': 'A' * 64}), isNull);
      expect(pkg({...ok}..remove('sha256')), isNull);
      expect(pkg(null), isNull);
      // 试流程的包：版本文件在本机，安装包也在本机同一个地址。
      const local = 'http://127.0.0.1:8123/version.json';
      expect(pkg({...ok, 'url': 'http://127.0.0.1:8123/a/x.zip'}, from: local), isNotNull);
      expect(pkg({...ok, 'url': 'http://127.0.0.1:9999/x.zip'}, from: local), isNull);
    });

    test('整包可以放自己的 GitHub 发布页，别人的不认', () {
      String? url(String u) => UpdateInfo.parse(
        {
          'format': 'feijian-version/0.1',
          'latest': '5.6.0',
          'platforms': {
            'macos': {
              'package': {'url': u, 'size': 100, 'sha256': 'a' * 64},
            },
          },
        },
        platform: 'macos',
        source: 'https://feige177.com/feijian/version.json',
      )!.package?.url;
      const mine = 'https://github.com/s840207702/feijian/releases/download/v5.6.0/feijian-5.6.0-macos.zip';
      expect(url(mine), mine);
      for (final bad in [
        'https://github.com/other/feijian/releases/download/v1/x.zip',
        'https://github.com/s840207702/../other/x.zip',
        'https://github.com.evil.cn/s840207702/x.zip',
        'http://github.com/s840207702/x.zip',
        'https://a@github.com/s840207702/x.zip',
      ]) {
        expect(url(bad), isNull, reason: bad);
      }
    });

    test('更新说明最多 8 条，太长的截断，空的和非文字的去掉', () {
      final info = UpdateInfo.parse(
        versionFile(notes: ['  ', 3, 'a' * 200, for (var i = 0; i < 10; i++) '第 $i 条']),
        platform: 'macos',
      )!;
      expect(info.notes.length, 6, reason: '先取前 8 项，再去掉空白和数字');
      expect(info.notes.first.length, UpdateInfo.maxNoteLength + 1);
      expect(info.notes.first, endsWith('…'));
    });
  });

  group('检查更新', () {
    late Directory tmp;
    late HttpServer server;
    late AppSettings settings;
    var requests = 0;
    Object body = versionFile();
    var status = 200;
    var now = DateTime(2026, 12, 20, 9);
    String? userAgent;

    AppUpdate make({String current = '5.5.0'}) => AppUpdate(
      currentVersion: current,
      platform: 'macos',
      settings: settings,
      now: () => now,
      url: 'http://127.0.0.1:${server.port}/feijian/version.json',
    );

    // flutter_test 默认拦掉所有真实 HTTP；这组要连本机的假网站。
    setUpAll(() => HttpOverrides.global = null);

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('feijian_update_');
      settings = AppSettings(File(p.join(tmp.path, 'settings.json')));
      requests = 0;
      body = versionFile();
      status = 200;
      now = DateTime(2026, 12, 20, 9);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        requests++;
        userAgent = req.headers.value('user-agent');
        req.response.statusCode = status;
        req.response.write(body is String ? body : jsonEncode(body));
        req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      await tmp.delete(recursive: true);
    });

    test('有新版：亮标记；重启后用存下的结果', () async {
      final u = make();
      expect(await u.check(), UpdateCheckResult.available);
      expect(u.hasUpdate, isTrue);
      expect(userAgent, 'feijian/5.5.0 (macos)', reason: '只带版本号和平台');
      final again = make();
      expect(again.hasUpdate, isFalse, reason: '还没读到版本信息');
      await again.checkOnLaunch();
      expect(again.hasUpdate, isTrue);
      expect(requests, 1);
    });

    test('已经是最新 / 本机更新：不亮', () async {
      expect(await make(current: '5.6.0').check(), UpdateCheckResult.upToDate);
      final newer = make(current: '5.7.1');
      expect(await newer.check(), UpdateCheckResult.upToDate);
      expect(newer.hasUpdate, isFalse);
    });

    test('低于最低可用版本：必须更新', () async {
      body = versionFile(min: '5.5.1');
      final u = make();
      await u.check();
      expect(u.mustUpdate, isTrue);
    });

    test('网站返回网页、404、太大、连不上：都当没查到，不留下错误信息', () async {
      body = '<!doctype html><html>落地页</html>';
      final u = make();
      expect(await u.check(), UpdateCheckResult.failed);
      expect(u.info, isNull);
      status = 404;
      body = versionFile();
      expect(await u.check(), UpdateCheckResult.failed);
      status = 200;
      body = 'x' * (AppUpdate.maxBytes + 1);
      expect(await u.check(), UpdateCheckResult.failed);
      final offline = AppUpdate(
        currentVersion: '5.5.0',
        platform: 'macos',
        settings: settings,
        url: 'http://127.0.0.1:1/version.json',
      );
      expect(await offline.check(), UpdateCheckResult.failed);
      expect(offline.hasUpdate, isFalse);
      expect(u.checking, isFalse);
    });

    test('启动时一天最多查一次；没到时间就用上次的结果', () async {
      await make().checkOnLaunch();
      expect(requests, 1);
      now = now.add(const Duration(hours: 3));
      final second = make();
      await second.checkOnLaunch();
      expect(requests, 1, reason: '3 小时内不再联网');
      expect(second.hasUpdate, isTrue, reason: '用上次存下的结果');
      now = now.add(AppUpdate.interval);
      await make().checkOnLaunch();
      expect(requests, 2);
      now = now.subtract(const Duration(days: 3));
      await make().checkOnLaunch();
      expect(requests, 3, reason: '时间往回调过，重新查');
    });

    test('同时点几次只发一个请求', () async {
      final u = make();
      final results = await Future.wait([u.check(), u.check(), u.check()]);
      expect(results.toSet(), {UpdateCheckResult.available});
      expect(requests, 1);
    });
  });

  group('欢迎页的版本号', () {
    late Directory tmp;
    late AppSettings settings;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('feijian_update_ui_');
      settings = AppSettings(File(p.join(tmp.path, 'settings.json')));
    });
    // Windows 上刚写完的设置文件可能还被占着一会儿：删不掉就稍等再试。
    tearDown(() async {
      for (var i = 0; ; i++) {
        try {
          return await tmp.delete(recursive: true);
        } on FileSystemException {
          if (i == 9) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    });

    Future<AppUpdate> cached(WidgetTester tester, Map<String, Object?>? file) async {
      await tester.runAsync(() async {
        if (file != null) {
          await settings.setString('update.cache', jsonEncode(file));
          await settings.setString('update.checkedAt', DateTime.now().toIso8601String());
        }
      });
      final u = AppUpdate(currentVersion: '5.5.0', platform: 'macos', settings: settings, url: 'http://127.0.0.1:1/x');
      if (file != null) await tester.runAsync(u.checkOnLaunch);
      return u;
    }

    Widget host(AppUpdate u) => MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topRight,
          child: UpdateBadge(updater: AppUpdater(u)),
        ),
      ),
    );

    testWidgets('没新版时什么都不显示（版本号在窗口标题上）', (tester) async {
      final u = await cached(tester, versionFile(latest: '5.5.0'));
      await tester.pumpWidget(host(u));
      expect(find.textContaining('5.5.0'), findsNothing);
      expect(tester.getSize(find.byType(UpdateBadge)), Size.zero);
    });

    testWidgets('有新版、没有能一键更新的安装包：点开看到更新内容，只能去网页下载', (tester) async {
      final u = await cached(tester, versionFile(notes: ['封面页加了检查更新', '修好拖进文件夹的问题']));
      await tester.pumpWidget(host(u));
      expect(find.text('新版本 5.6.0'), findsOneWidget);
      await tester.tap(find.text('新版本 5.6.0'));
      await tester.pumpAndSettle();
      expect(find.text('有新版本 5.6.0'), findsOneWidget);
      expect(find.text('你现在用的是 5.5.0'), findsOneWidget);
      expect(find.text('修好拖进文件夹的问题'), findsOneWidget);
      expect(find.text('去下载'), findsOneWidget);
      expect(find.text('更新'), findsNothing);
      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      expect(find.text('有新版本 5.6.0'), findsNothing);
      expect(find.text('新版本 5.6.0'), findsOneWidget, reason: '标记还在，想更新时再点');
    });

    testWidgets('必须更新：自动弹出', (tester) async {
      final u = await cached(tester, versionFile(min: '5.6.0'));
      await tester.pumpWidget(host(u));
      await tester.pumpAndSettle();
      expect(find.text('有新版本 5.6.0'), findsOneWidget);
      expect(find.textContaining('已经用不了'), findsOneWidget);
    });
  });
}
