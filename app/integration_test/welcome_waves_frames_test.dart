import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/app.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/welcome_waves.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 把欢迎页的浪一帧一帧截下来（每帧 1/30 秒），拼成视频看动起来的样子：
///
/// flutter test integration_test/welcome_waves_frames_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');
const _frames = int.fromEnvironment('FEIJIAN_FRAMES', defaultValue: 150);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WelcomeWaves.still = true;

  testWidgets('欢迎页的浪：逐帧截图', (tester) async {
    expect(_out, isNotEmpty);
    final dir = Directory(_out)..createSync(recursive: true);
    await DesktopWindow.setUp();
    await tester.pumpWidget(FeijianApp(engine: await EngineService.create()));
    await tester.pump(const Duration(milliseconds: 500));
    for (var i = 0; i < _frames; i++) {
      WelcomeWaves.stillTime.value = 6 + i / 30;
      await tester.pump();
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(dir.path, 'f_${i.toString().padLeft(4, '0')}.png')).writeAsBytes(png!.buffer.asUint8List());
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
