#include "resample.h"

#include <ppl.h>

namespace {
double lanczos(double x, int n) {
  if (x == 0) return 1;
  if (std::abs(x) >= n) return 0;
  const double p = kPi * x;
  return n * std::sin(p) * std::sin(p / n) / (p * p);
}

struct Taps {
  int n = 0;                 // 每个输出点用几个输入点
  std::vector<int> start;
  std::vector<float> w;
};

Taps makeTaps(int s, int d, Kernel k) {
  const int lobes = k == Kernel::MacImage ? 2 : 5;
  const double ratio = double(s) / d, scale = std::max(1.0, ratio), sup = lobes * scale;
  Taps t;
  t.n = std::min(s, int(std::ceil(sup)) * 2 + 1);
  t.start.resize(d);
  t.w.assign(size_t(d) * t.n, 0);
  for (int i = 0; i < d; i++) {
    const double c = k == Kernel::MacImage && d > 1 ? i * double(s - 1) / (d - 1) + 0.5 : (i + 0.5) * ratio;
    const int a = std::clamp(int(std::floor(c - sup + 0.5)), 0, s - t.n);
    t.start[i] = a;
    double sum = 0;
    float* w = &t.w[size_t(i) * t.n];
    for (int j = 0; j < t.n; j++) {
      const double x = (a + j + 0.5 - c) / scale;
      const double v = lanczos(x, lobes);
      w[j] = float(v);
      sum += v;
    }
    for (int j = 0; j < t.n; j++) w[j] = float(w[j] / sum);
  }
  return t;
}

template <class T>
void run(const T* src, int sw, int sh, T* dst, int dw, int dh, Kernel k) {
  const Taps tx = makeTaps(sw, dw, k), ty = makeTaps(sh, dh, k);
  const int chunk = 16;
  concurrency::parallel_for(0, (dh + chunk - 1) / chunk, [&](int c) {
    std::vector<float> row(sw);
    for (int y = c * chunk; y < std::min(dh, (c + 1) * chunk); y++) {
      std::fill(row.begin(), row.end(), 0.f);
      const float* w = &ty.w[size_t(y) * ty.n];
      for (int j = 0; j < ty.n; j++) {
        const T* s = src + size_t(ty.start[y] + j) * sw;
        const float wj = w[j];
        if (wj == 0) continue;
        float* r = row.data();
        for (int x = 0; x < sw; x++) r[x] += wj * float(s[x]);
      }
      T* d = dst + size_t(y) * dw;
      for (int x = 0; x < dw; x++) {
        const float* wx = &tx.w[size_t(x) * tx.n];
        const float* r = row.data() + tx.start[x];
        float s = 0;
        for (int j = 0; j < tx.n; j++) s += wx[j] * r[j];
        if constexpr (std::is_same_v<T, uint8_t>) {
          d[x] = uint8_t(std::min(255.f, std::max(0.f, s)) + 0.5f);
        } else {
          d[x] = s;
        }
      }
    }
  });
}
}  // namespace

std::vector<float> resample(const std::vector<float>& src, int sw, int sh, int dw, int dh, Kernel k) {
  std::vector<float> o(size_t(dw) * dh);
  run(src.data(), sw, sh, o.data(), dw, dh, k);
  return o;
}
std::vector<uint8_t> resample8(const std::vector<uint8_t>& src, int sw, int sh, int dw, int dh, Kernel k) {
  std::vector<uint8_t> o(size_t(dw) * dh);
  run(src.data(), sw, sh, o.data(), dw, dh, k);
  return o;
}
