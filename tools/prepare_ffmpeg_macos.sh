#!/bin/sh
# 把一份可分发的 ffmpeg / ffprobe 放进 third_party/ffmpeg/macos/，构建时会自动打进 .app。
#
# 用法：tools/prepare_ffmpeg_macos.sh [ffmpeg 所在目录]
# 不传目录时使用当前 PATH 里的 ffmpeg。
#
# 要求：只依赖系统库的静态构建（例如 martin-riedl.de 或 evermeet.cx 的构建）。
# Homebrew 装的 ffmpeg 依赖 /opt/homebrew 下的动态库，拷到别人机器上跑不起来，脚本会拒绝。
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/third_party/ffmpeg/macos"

if [ $# -ge 1 ]; then
  SRC_DIR="$1"
else
  SRC_DIR="$(dirname "$(command -v ffmpeg)")"
fi

mkdir -p "$DEST"
for bin in ffmpeg ffprobe; do
  src="$SRC_DIR/$bin"
  [ -x "$src" ] || { echo "找不到 $src" >&2; exit 1; }
  if otool -L "$src" | tail -n +2 | grep -vE '^\s*(/usr/lib/|/System/Library/)' | grep -q .; then
    echo "$src 依赖非系统动态库，不能直接分发：" >&2
    otool -L "$src" | tail -n +2 | grep -vE '^\s*(/usr/lib/|/System/Library/)' >&2
    exit 1
  fi
  cp -f "$src" "$DEST/$bin"
  chmod 755 "$DEST/$bin"
  echo "$bin: $(lipo -archs "$DEST/$bin")"
done
"$DEST/ffmpeg" -hide_banner -version | head -1
echo "已准备好 → $DEST"
echo "提醒：只有 arm64 的构建在 Intel Mac 上跑不了；要支持 Intel，换成 universal 构建或分别打包。"
