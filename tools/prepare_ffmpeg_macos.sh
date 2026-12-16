#!/bin/sh
# 把可分发的 ffmpeg / ffprobe 放进 third_party/ffmpeg/macos/，构建时会自动打进 .app。
#
# 用法：tools/prepare_ffmpeg_macos.sh [ffmpeg 所在目录] [另一种芯片的 ffmpeg 所在目录]
# 不传目录时使用当前 PATH 里的 ffmpeg。给两个目录时，把 Apple 芯片和 Intel 的合成一个文件（打安装包要两种都有）。
#
# 要求：只依赖系统库的静态构建（例如 martin-riedl.de 或 evermeet.cx 的构建）。
# Homebrew 装的 ffmpeg 依赖 /opt/homebrew 下的动态库，拷到别人机器上跑不起来，脚本会拒绝。
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/third_party/ffmpeg/macos"
[ $# -ge 1 ] || set -- "$(dirname "$(command -v ffmpeg)")"
[ $# -le 2 ] || { echo "最多给两个目录" >&2; exit 1; }

for dir in "$@"; do
  for bin in ffmpeg ffprobe; do
    src="$dir/$bin"
    [ -x "$src" ] || { echo "找不到 $src" >&2; exit 1; }
    if otool -L "$src" | grep -vE '^\s*(/usr/lib/|/System/Library/)' | grep -q '^\s'; then
      echo "$src 依赖非系统动态库，不能直接分发：" >&2
      otool -L "$src" | grep -vE '^\s*(/usr/lib/|/System/Library/)' | grep '^\s' >&2
      exit 1
    fi
  done
done

mkdir -p "$DEST"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
for bin in ffmpeg ffprobe; do
  if [ $# -eq 2 ]; then
    lipo -create "$1/$bin" "$2/$bin" -output "$TMP/$bin"
  else
    cp -f "$1/$bin" "$TMP/$bin"
  fi
  chmod 755 "$TMP/$bin"
  mv -f "$TMP/$bin" "$DEST/$bin"
  echo "$bin: $(lipo -archs "$DEST/$bin")"
done
"$DEST/ffmpeg" -hide_banner -version | head -1
echo "已准备好 → $DEST"
for arch in arm64 x86_64; do
  lipo "$DEST/ffmpeg" -verify_arch "$arch" || echo "提醒：没有 $arch 的，能在自己电脑上跑，打安装包要两种都有。"
done
