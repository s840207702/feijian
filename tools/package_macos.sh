#!/bin/sh
# 把 Mac 版打成一个 zip：dist/非丨剪-<版本>-macos.zip，解压后把 feijian.app 拖进“应用程序”就能用；一键更新下载的也是它。
#
# 用法：tools/package_macos.sh [--build]
# --build 时先 flutter build macos --release（版本号读 app/pubspec.yaml）。
# 环境变量 APP=某个.app 时直接打那一份（试更新流程时用，见 tools/update_test.md）。
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FULL="$(sed -n 's/^version:[[:space:]]*//p' "$ROOT/app/pubspec.yaml" | head -1)"
NAME="${FULL%%+*}"
NUMBER="${FULL##*+}"

if [ "${1:-}" = "--build" ]; then
  (cd "$ROOT/app" && flutter build macos --release --build-name="$NAME" --build-number="$NUMBER")
fi

TEST="${APP:+1}"
APP="${APP:-$ROOT/app/build/macos/Build/Products/Release/feijian.app}"
[ -d "$APP" ] || { echo "找不到 $APP：加 --build 先构建" >&2; exit 1; }
BUILT="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' -c 'Print CFBundleVersion' "$APP/Contents/Info.plist" | paste -sd+ -)"
[ "$BUILT" = "$FULL" ] || { echo "构建出来的是 $BUILT，pubspec 里是 $FULL：加 --build 重新构建" >&2; exit 1; }
for f in feijian ffmpeg ffprobe yunjing; do
  [ -x "$APP/Contents/MacOS/$f" ] || { echo "软件里缺 $f" >&2; exit 1; }
done
[ -s "$APP/Contents/Resources/Licenses/LICENSE.txt" ] || { echo "软件里缺许可证：加 --build 重新构建" >&2; exit 1; }
codesign --verify --deep --strict "$APP" || { echo "签名核对不过：重新构建" >&2; exit 1; }
# 试更新流程的包连的是本机，不能当正式包发出去。
if [ -z "$TEST" ] && ! grep -aq 'https://feige177.com/feijian/version.json' "$APP/Contents/Frameworks/App.framework/Versions/A/App"; then
  echo "这是试更新流程的包（不连正式网站）：加 --build 重新构建" >&2
  exit 1
fi

ZIP="$ROOT/dist/非丨剪-$NAME-macos.zip"
mkdir -p "$ROOT/dist"
rm -f "$ZIP"
# ditto 保得住签名和里面的快捷方式；普通的 zip 会弄坏。
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "已打包 -> $ZIP（$(($(stat -f %z "$ZIP") / 1048576)) MB）"
