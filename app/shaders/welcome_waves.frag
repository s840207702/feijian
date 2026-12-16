// 欢迎页底部的浪（5.36.2）：四层半透明的紫色浪由浅到深，慢慢起伏、错开着往前涌；
// 每层浪尖一道亮边，浪尖下面一圈碎白的浪花，浪头高的地方往上溅一点水沫。
// 全部由显卡每帧实时算，不放视频文件；uTime 是秒。
#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;

out vec4 fragColor;

float hash(vec2 p) {
  return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
}

float noise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

float fbm(vec2 p) {
  float v = 0.0;
  float a = 0.5;
  for (int i = 0; i < 4; i++) {
    v += a * noise(p);
    p *= 2.03;
    a *= 0.5;
  }
  return v;
}

// 第 k 层浪面离底边多高（按高度的比例）。浪尖尖、浪谷宽（像真的涌浪），再叠一层慢慢变的起伏，不会一圈一圈重复。
float base(float k) {
  return 0.46 - k * 0.115;
}

float surface(float x, float t, float k) {
  float a = x * (2.2 + 0.45 * k) + t * (0.55 + 0.13 * k) + k * 1.9;
  float swell = pow(0.5 + 0.5 * sin(a), 2.4) - 0.30;
  float h = 0.105 * swell;
  h += 0.020 * sin(x * (5.1 + 0.7 * k) - t * (0.95 + 0.10 * k) + k * 3.3);
  h += 0.060 * (fbm(vec2(x * 1.2 + t * (0.18 + 0.05 * k), t * 0.12 + k * 4.7)) - 0.5);
  return base(k) + h;
}

// 每层的颜色，由远到近：#F2EBFF、#DECEFF、#BC9DFF、#814AFF。
vec3 layerColor(int i) {
  if (i == 0) return vec3(0.949, 0.922, 1.000);
  if (i == 1) return vec3(0.871, 0.808, 1.000);
  if (i == 2) return vec3(0.737, 0.616, 1.000);
  return vec3(0.506, 0.290, 1.000);
}

vec4 over(vec4 top, vec4 under) {
  return top + under * (1.0 - top.a);
}

void main() {
  vec2 p = FlutterFragCoord().xy;
  float y = (uSize.y - p.y) / uSize.y;   // 离底边多高，0～1
  float x = p.x / uSize.y;               // 横向按高度算，宽窗口浪不会被拉扁
  float px = 1.0 / uSize.y;               // 一个像素是多少
  float t = uTime;


  vec4 acc = vec4(0.0);
  for (int i = 0; i < 4; i++) {
    float k = float(i);
    float s = surface(x, t, k);
    float d = s - y;                                   // >0 在水里
    float inside = smoothstep(-px, px, d);
    // 毛玻璃似的光泽：靠近浪面亮一点，往下慢慢变深。
    vec3 c = layerColor(i);
    c = mix(c, vec3(1.0), 0.28 * exp(-max(d, 0.0) / (16.0 * px)));
    c *= mix(1.0, 0.88, clamp(d * 3.0, 0.0, 1.0));
    float a = (0.84 + 0.04 * k) * inside;
    acc = over(vec4(c * a, a), acc);

    // 浪头有多高（0～1）：浪尖才有浪花、水沫。
    float crest = smoothstep(0.02, 0.07, s - base(k));
    // 浪尖的亮边，浪头越高越亮。
    float rim = exp(-pow(d / (1.3 * px), 2.0)) * (0.45 + 0.4 * crest);
    // 浪尖下面一窄条碎白的浪花，顺着浪拉长。
    float foamN = fbm(vec2(x * 9.0 - t * 0.7 * (1.0 + k * 0.2), (y - s) * 70.0 + t * 1.3 + k * 7.0));
    float foam = smoothstep(0.56, 0.72, foamN) * exp(-max(d, 0.0) / (4.5 * px)) * inside * crest * 0.9;
    // 浪头往上溅的细小水沫。
    float sprayN = hash(floor(vec2(x * 110.0 + k * 13.0, (y - s) * 110.0 - t * 18.0)));
    float spray = step(0.985, sprayN) * exp(min(d, 0.0) / (7.0 * px)) * (1.0 - inside) * crest * 0.8;
    float w = clamp(max(rim, max(foam, spray)), 0.0, 1.0);
    acc = over(vec4(vec3(w), w), acc);
  }

  // 顶上淡进卡片的白里，不留硬边。
  float fade = smoothstep(0.98, 0.70, y);
  fragColor = acc * fade;
}
