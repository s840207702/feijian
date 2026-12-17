import 'package:feijian/src/services/mic.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows 隐私设置里关了麦克风：认得出来', () {
    const on = r'''
HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged
    Value    REG_SZ    Allow
''';
    const off = r'''
HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone
    Value    REG_SZ    Deny
''';
    expect(consentDenied(on), isFalse);
    expect(consentDenied(off), isTrue);
    expect(consentDenied(''), isFalse);
  });
}
