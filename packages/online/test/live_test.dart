@Tags(['live'])
library;

import 'dart:io';

import 'package:feijian_online/feijian_online.dart';
import 'package:test/test.dart';

/// 真实联网测试，默认跳过。运行：FEIJIAN_LIVE=1 dart test test/live_test.dart
///
/// * 解析一个公开 B 站视频，确认接口仍然可用。
void main() {
  final live = Platform.environment['FEIJIAN_LIVE'] == '1';
  final skip = live ? null : '设置 FEIJIAN_LIVE=1 才运行联网测试';

  test(
    'B站公开视频解析',
    () async {
      final r = await resolveVideoSource('https://www.bilibili.com/video/BV1GJ411x7h7', HttpFetcher());
      // ignore: avoid_print
      print('标题：${r.title}，直链：${r.mediaUrl == null ? '无' : '有'}');
      expect(r.parserSource, 'bilibili_api');
      expect(r.title, isNotEmpty);
      expect(r.mediaUrl, startsWith('http'));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
