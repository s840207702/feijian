#!/bin/zsh
# 用 Codex CLI 生成一张海报原图（1536×1024 PNG）。
#
# 用法：tools/posters/gen.sh <工作目录> <海报名> [参考图]
#   海报名对应 subjects/<海报名>.txt，例如 miyin_1；结果是 <工作目录>/<海报名>.png。
#   除母版外都传参考图（母版 miyin_1.png），让整套图的材质、颜色、光线、视角一致；加壳的另外 3 张用 image_single.png 作参考，手机才是同一款。
#   竖版海报（加壳）设 SIZE="竖向 1024×1536"。Codex 默认的模型用不了时设 MODEL（例如 MODEL=gpt-6.2-sol）。构图默认用 composition.txt，subjects/<海报名>.composition.txt 可单独覆盖。
# 一张大约 10 分钟，可以开多个并行。工作目录放在 ~/Scratch 下，原图不进 git。
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$1"; NAME="$2"; REF="${3:-}"; SIZE="${SIZE:-横向 1536×1024}"
mkdir -p "$WORK"
COMP="$HERE/subjects/$NAME.composition.txt"
[ -f "$COMP" ] || COMP="$HERE/composition.txt"
PROMPT="请使用你的图像生成工具生成 1 张图（$SIZE，高质量），生成后把图片文件复制到当前目录，命名为 $NAME.png。不要做其他事情。如果附带了参考图，只参考它的画风、材质、颜色、光线、视角、物体大小和留白，主体换成下面描述的内容。提示词如下：

Minimalist 3D studio product illustration for a modern light-mode desktop app drop zone.
$(cat "$HERE/subjects/$NAME.txt")
$(cat "$HERE/style_base.txt")
$(cat "$COMP")"
ARGS=()
[ -n "$REF" ] && ARGS=(-i "$REF")
OPTS=()
[ -n "${MODEL:-}" ] && OPTS=(-m "$MODEL")
# 提示词必须放在 -i 前面（-i 会把后面的参数都当成图片）；< /dev/null 否则会一直等标准输入。
codex exec "${OPTS[@]}" --skip-git-repo-check -C "$WORK" -s workspace-write "$PROMPT" "${ARGS[@]}" < /dev/null > "$WORK/log_$NAME.txt" 2>&1
ls -la "$WORK/$NAME.png"
