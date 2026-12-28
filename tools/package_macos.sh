#!/bin/sh
# 打 Mac 的两个安装包：dist/非丨剪-<版本>-macos-M芯片.zip 和 dist/非丨剪-<版本>-macos-Intel.zip，
# 解压后把 feijian.app 拖进“应用程序”就能用；一键更新下载的也是它们。
#
# 构建出来的 .app 两种芯片都能跑，这里各去掉另一种芯片用的那一半，每个包小三分之一以上。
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
[ -s "$APP/Contents/Resources/Licenses/licenses/ffmpeg-GPL-3.0.txt" ] || { echo "软件里缺 FFmpeg 的许可证：加 --build 重新构建" >&2; exit 1; }
codesign --verify --deep --strict "$APP" || { echo "签名核对不过：重新构建" >&2; exit 1; }
# 试更新流程的包连的是本机，不能当正式包发出去。
if [ -z "$TEST" ] && ! grep -aq 'https://feige177.com/feijian/version.json' "$APP/Contents/Frameworks/App.framework/Versions/A/App"; then
  echo "这是试更新流程的包（不连正式网站）：加 --build 重新构建" >&2
  exit 1
fi

# 一个 .app 里所有的程序和动态库（快捷方式不算）。
machos() { find "$1" -type f | while read -r f; do lipo -archs "$f" >/dev/null 2>&1 && echo "$f"; done; }

# 两种芯片都要有才能分：少一种的先停下，免得打出一个在那种电脑上用不了的包。
machos "$APP" | while read -r f; do
  for arch in arm64 x86_64; do
    lipo "$f" -verify_arch "$arch" || { echo "${f#"$APP"/} 里没有 $arch 的：ffmpeg 见 third_party/ffmpeg/README.md" >&2; exit 1; }
  done
done || exit 1

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$ROOT/dist"
for one in arm64:M芯片 x86_64:Intel; do
  arch="${one%%:*}"
  THIN="$WORK/$arch/feijian.app"
  mkdir -p "$WORK/$arch"
  ditto --arch "$arch" "$APP" "$THIN"
  machos "$THIN" | while read -r f; do
    [ "$(lipo -archs "$f")" = "$arch" ] || { echo "${f#"$THIN"/} 没去干净" >&2; exit 1; }
  done || exit 1
  # 内容变了要重新签：先里面的动态库和小程序，最后是软件本身（权限照旧）。
  IDENTITY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
  set --
  if [ -n "$IDENTITY" ]; then set -- --timestamp; fi
  for f in "$THIN/Contents/Frameworks"/*; do
    codesign --force --sign "${IDENTITY:--}" --preserve-metadata=identifier,entitlements,flags "$@" "$f" 2>/dev/null
  done
  for f in "$THIN/Contents/MacOS"/*; do
    [ "$(basename "$f")" = feijian ] || codesign --force --sign "${IDENTITY:--}" --preserve-metadata=identifier,entitlements,flags "$@" "$f" 2>/dev/null
  done
  codesign --force --sign "${IDENTITY:--}" --preserve-metadata=identifier,entitlements,flags "$@" "$THIN" 2>/dev/null
  codesign --verify --deep --strict "$THIN" || { echo "$arch 的签名核对不过" >&2; exit 1; }

  ZIP="$ROOT/dist/非丨剪-$NAME-macos-${one##*:}.zip"
  rm -f "$ZIP"
  # ditto 保得住签名和里面的快捷方式；普通的 zip 会弄坏。
  ditto -c -k --sequesterRsrc --keepParent "$THIN" "$ZIP"
  echo "已打包 -> $ZIP（$(($(stat -f %z "$ZIP") / 1048576)) MB）"
done
