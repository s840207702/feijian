import 'dart:io';

import 'package:path/path.dart' as p;

/// 用系统自带的中文语音念一段话，存成声音文件，返回路径（Mac 是 AIFF，Windows 是 WAV）。
/// Mac 用 say，Windows 用 Microsoft Huihui；Windows 上文字经 UTF-8 文件传，不进命令行。
Future<String> synthesizeSpeech(String text, Directory dir, {String macVoice = 'Tingting'}) async {
  final out = p.join(dir.path, Platform.isWindows ? 'speech.wav' : 'speech.aiff');
  final ProcessResult r;
  if (Platform.isWindows) {
    final file = File(p.join(dir.path, 'speech.txt'))..writeAsStringSync(text);
    r = await Process.run(
      'powershell',
      [
        '-NoProfile',
        '-Command',
        r"Add-Type -AssemblyName System.Speech; $s = New-Object System.Speech.Synthesis.SpeechSynthesizer; "
            r"$v = $s.GetInstalledVoices() | Where-Object { $_.VoiceInfo.Culture.Name -eq 'zh-CN' } | Select-Object -First 1; "
            r"if ($v) { $s.SelectVoice($v.VoiceInfo.Name) }; $s.SetOutputToWaveFile($env:FEIJIAN_SPEECH_OUT); "
            r"$s.Speak([IO.File]::ReadAllText($env:FEIJIAN_SPEECH_TEXT, [Text.Encoding]::UTF8)); $s.Dispose()",
      ],
      environment: {'FEIJIAN_SPEECH_OUT': out, 'FEIJIAN_SPEECH_TEXT': file.path},
    );
  } else {
    r = await Process.run('say', ['-v', macVoice, '-o', out, text]);
  }
  if (r.exitCode != 0) throw StateError('合成语音失败：${r.stderr}');
  return out;
}
