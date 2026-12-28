#!/bin/sh
# Xcode 构建阶段调用（见 app/macos/Runner.xcodeproj 的 Run Script）。
# 把 third_party/ffmpeg/macos 下的 ffmpeg / ffprobe 复制进 非丨剪.app/Contents/MacOS 并签名。
# 没准备二进制时只给警告，程序会回退到系统 PATH。
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/third_party/ffmpeg/macos"
DEST="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH"

if [ ! -x "$SRC/ffmpeg" ] || [ ! -x "$SRC/ffprobe" ]; then
  echo "warning: 未找到 $SRC/ffmpeg，先运行 tools/prepare_ffmpeg_macos.sh；本次构建不内置 ffmpeg"
  exit 0
fi

IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
for bin in ffmpeg ffprobe; do
  cp -f "$SRC/$bin" "$DEST/$bin"
  chmod 755 "$DEST/$bin"
  if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - "$DEST/$bin"
  else
    # Developer ID 正式签名：公证要求开启 hardened runtime 和安全时间戳。
    codesign --force --sign "$IDENTITY" --options runtime --timestamp "$DEST/$bin"
  fi
done
echo "已内置 ffmpeg / ffprobe → $DEST"

# 许可证随软件一起分发（非剪自己是 MIT；FFmpeg 是 GPL，全文在 licenses/ffmpeg-GPL-3.0.txt，必须带上）：.app/Contents/Resources/Licenses。
LICENSES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Licenses"
rm -rf "$LICENSES"
mkdir -p "$LICENSES/licenses"
cp -f "$ROOT/LICENSE" "$LICENSES/LICENSE.txt"
cp -f "$ROOT/third_party/第三方软件说明.md" "$LICENSES/THIRD-PARTY.txt"
cp -f "$ROOT"/third_party/licenses/*.txt "$LICENSES/licenses/"

# 可选：yt-dlp 官方独立版（字幕页下载用），见 third_party/yt-dlp/README.md
YTDLP="$ROOT/third_party/yt-dlp/macos/yt-dlp"
if [ -x "$YTDLP" ]; then
  cp -f "$YTDLP" "$DEST/yt-dlp"
  chmod 755 "$DEST/yt-dlp"
  if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - "$DEST/yt-dlp"
  else
    codesign --force --sign "$IDENTITY" --options runtime --timestamp "$DEST/yt-dlp"
  fi
  echo "已内置 yt-dlp → $DEST"
fi

# 运镜小程序（native/yunjing，Swift 写的，用系统自带的 SceneKit 渲 3D）：Apple 芯片和 Intel 两种都编进一个文件。
# 本机没有 Swift 工具链时跳过，运镜页会显示不可用。
YJ="$ROOT/native/yunjing"
if command -v swift >/dev/null 2>&1; then
  (cd "$YJ" && swift build -c release --arch arm64 --arch x86_64 >/dev/null) || echo "warning: 运镜小程序编译失败"
  YJBIN="$(cd "$YJ" && swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/yunjing"
  if [ -x "$YJBIN" ]; then
    cp -f "$YJBIN" "$DEST/yunjing"
    chmod 755 "$DEST/yunjing"
    if [ "$IDENTITY" = "-" ]; then
      codesign --force --sign - "$DEST/yunjing"
    else
      codesign --force --sign "$IDENTITY" --options runtime --timestamp "$DEST/yunjing"
    fi
    echo "已内置 yunjing → $DEST"
  fi
else
  echo "warning: 没有 swift，本次构建不内置运镜小程序"
fi
