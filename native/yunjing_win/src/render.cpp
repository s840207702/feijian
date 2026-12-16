#include "render.h"

#include <d3d11_1.h>
#include <d3dcompiler.h>
#include <dxgi1_6.h>
#include <wrl/client.h>

#include <DirectXPackedVector.h>
#include <cstring>

using Microsoft::WRL::ComPtr;

namespace {
void check(HRESULT hr, const char* what) {
  if (SUCCEEDED(hr)) return;
  char b[32];
  snprintf(b, sizeof b, "0x%08lX", static_cast<unsigned long>(hr));
  throw Failure{std::string("显卡画不了：") + what + "（" + b + "）"};
}

const char* const kShader = R"(
cbuffer Frame : register(b0) {
  row_major float4x4 viewProj;
  float4 eye;        // xyz
  float4 keyDir;     // xyz 朝灯的方向，w 亮度
  float4 envLevel;   // x 环境光亮度
  float4 baseColor;  // 板身颜色（线性）
};
cbuffer Draw : register(b1) {
  float4 posScaleX;   // xyz 位置，w 横向放大
  float4 scaleYFlat;  // x 竖向放大，y 是不是平躺
  float4 uvRect;      // xy 放大，zw 偏移
  float4 tint;        // rgb，a 不透明度
};
Texture2D tex0 : register(t0);
Texture2D tex1 : register(t1);
Texture2D tex2 : register(t2);
Texture2D envSpec : register(t3);
Texture2D envDiff : register(t4);
Texture2D brdf : register(t5);
SamplerState aniso : register(s0);
SamplerState lin : register(s1);
SamplerState wrapU : register(s2);

struct VIn { float3 p : POSITION; float3 n : NORMAL; float2 uv : TEXCOORD; };
struct V { float4 pos : SV_Position; float3 w : W; float3 n : N; float2 uv : UV; };

V vsMesh(VIn i) {
  V o;
  float3 p = float3(i.p.x * posScaleX.w, i.p.y * scaleYFlat.x, i.p.z);
  float3 n = normalize(float3(i.n.x / posScaleX.w, i.n.y / scaleYFlat.x, i.n.z));
  if (scaleYFlat.y > 0.5) { p = float3(p.x, p.z, -p.y); n = float3(n.x, n.z, -n.y); }
  o.w = p + posScaleX.xyz;
  o.n = n;
  o.pos = mul(float4(o.w, 1), viewProj);
  o.uv = i.uv * uvRect.xy + uvRect.zw;
  return o;
}

struct F { float4 pos : SV_Position; float2 uv : UV; };
F vsFull(uint id : SV_VertexID) {
  F o;
  o.uv = float2((id << 1) & 2, id & 2);
  o.pos = float4(o.uv * float2(2, -2) + float2(-1, 1), 0, 1);
  return o;
}

// 棚灯图的方向：+Z 在 1/4 处，-X 在正中
float2 envUv(float3 d) { return float2(0.5 + atan2(-d.z, -d.x) / 6.28318531, acos(clamp(d.y, -1, 1)) / 3.14159265); }

// 板身：和 SceneKit 的物理材质同一套算法（金属度 0.15，粗糙度 0.45）
float4 psBody(V i) : SV_Target {
  const float metal = 0.15, rough = 0.45, a = rough * rough;
  float3 n = normalize(i.n), v = normalize(eye.xyz - i.w);
  float nv = max(dot(n, v), 1e-3);
  float3 f0 = lerp(0.04.xxx, baseColor.rgb, metal), diff = baseColor.rgb * (1 - metal);
  float2 ab = brdf.SampleLevel(lin, float2(nv, 0.5), 0).rg;
  float3 c = envLevel.x * (diff * envDiff.SampleLevel(wrapU, envUv(n), 0).rgb +
                           envSpec.SampleLevel(wrapU, envUv(reflect(-v, n)), 0).rgb * (f0 * ab.x + ab.y));
  float3 l = keyDir.xyz;
  float nl = dot(n, l);
  if (nl > 0) {
    float3 h = normalize(l + v);
    float nh = saturate(dot(n, h)), vh = saturate(dot(v, h));
    float q = nh * nh * (a * a - 1) + 1, k = (rough + 1) * (rough + 1) / 8;
    float dg = a * a / (q * q) / (4 * (nl * (1 - k) + k) * (nv * (1 - k) + k));
    c += keyDir.w * nl * (diff + dg * (f0 + (1 - f0) * pow(1 - vh, 5)));
  }
  return float4(saturate(c), 1);
}

float4 psScreen(V i) : SV_Target { return float4(tex0.Sample(aniso, i.uv).rgb, 1); }

float4 psMask(V i) : SV_Target {
  float a = tex0.Sample(lin, i.uv).r * tint.a;
  return float4(tint.rgb * a, a);
}

// 深色背景：很深的底，左上一团暖光、右下一团冷光（颜色照 Mac 版出来的画面量的）
float4 psBackdrop(F i) : SV_Target {
  float2 p = float2(i.uv.x * 1920, (1 - i.uv.y) * 1080);
  float warm = 0.16 * saturate(1 - distance(p, float2(0.18 * 1920, 0.75 * 1080)) / 1100);
  float cool = 0.14 * saturate(1 - distance(p, float2(0.85 * 1920, 0.2 * 1080)) / 1200);
  float3 c = float3(0.0404, 0.0437, 0.0582) + warm * float3(0.5755, 0.2906, 0.0711) + cool * float3(0.3194, 0.4043, 0.5148);
  // 渐变很缓、只差一两级，直接取整会看出一圈圈的纹路：取整前随机错开不到一级。
  // 颗粒两像素宽、位置固定，和 Mac 版一样（再细会被视频压缩抹平）。
  uint h = uint(i.pos.x + 1) / 2 * 73856093u ^ uint(i.pos.y) * 19349663u;
  h = (h ^ (h >> 16)) * 0x45d9f3bu;
  h = (h ^ (h >> 16)) * 0x45d9f3bu;
  h ^= h >> 16;
  c += (float(h & 0xffff) / 65536 - 0.5) / 255;
  return float4(pow((c + 0.055) / 1.055, 2.4), 1);  // c 都大于 0.0404，不用管最暗那一小段
}

// 视频帧：BT.709 → RGB（还是编码后的值，贴到 sRGB 贴图里）
float4 psYuv(F i) : SV_Target {
  float y = tex0.SampleLevel(lin, i.uv, 0).r * 255, u = tex1.SampleLevel(lin, i.uv + uvRect.zw, 0).r * 255, v = tex2.SampleLevel(lin, i.uv + uvRect.zw, 0).r * 255;
  y = (y - 16) / 219; u = (u - 128) / 224; v = (v - 128) / 224;
  return float4(saturate(float3(y + 1.5748 * v, y - 0.1873 * u - 0.4681 * v, y + 1.8556 * u)), 1);
}

float4 psCopy(F i) : SV_Target { return tex0.Load(int3(i.pos.xy, 0)); }

// 叠好的几次取平均；预乘 → 不预乘（透明背景要用）
float4 psFinish(F i) : SV_Target {
  float4 c = tex0.Load(int3(i.pos.xy, 0)) * tint.a;
  return c.a > 0.5 / 255 ? float4(saturate(c.rgb / c.a), c.a) : float4(0, 0, 0, c.a);
}
)";

struct FrameCB {
  float viewProj[16];
  float eye[4], keyDir[4], envLevel[4], baseColor[4];
};
struct DrawCB {
  float posScaleX[4], scaleYFlat[4], uvRect[4], tint[4];
};

double srgbToLinear(double c) { return c <= 0.04045 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4); }

// ---------- 棚灯：几块柔光箱，板子的边靠它反光 ----------

struct Rgb {
  double r = 0, g = 0, b = 0;
};
struct EnvMap {
  int w, h;
  std::vector<Rgb> px;
};
Vec3 envDir(double u, double v) {
  const double th = (u - 0.5) * 2 * kPi, el = (0.5 - v) * kPi;
  return {-std::cos(th) * std::cos(el), std::sin(el), -std::sin(th) * std::cos(el)};
}

EnvMap studio(bool light) {
  const int W = 1024, H = 512, K = 8;
  std::vector<Rgb> full(size_t(W) * H);
  // 这几块灯的颜色在 Mac 上按 1.8 的伽马解读，这里照着来
  auto lin = [](double r, double g, double b) { return Rgb{std::pow(r, 1.8), std::pow(g, 1.8), std::pow(b, 1.8)}; };
  const double base = light ? 0.78 : 0.02;
  std::fill(full.begin(), full.end(), lin(base, base, std::min(1.0, base * 1.02)));
  // 方向角、高度角、宽、高、亮度
  static const double boxes[][5] = {{-62, 14, 60, 180, 1}, {72, 8, 40, 190, 0.9}, {0, 70, 300, 80, 0.8}, {168, 20, 160, 90, 0.5}};
  for (const auto& b : boxes) {
    const double x = (b[0] + 180) / 360 * W, y = (90 - b[1]) / 180 * H;
    for (int j = std::max(0, int(y - b[3] / 2)); j < std::min<double>(H, y + b[3] / 2); j++) {
      for (int i = std::max(0, int(x - b[2] / 2)); i < std::min<double>(W, x + b[2] / 2); i++) {
        full[size_t(j) * W + i] = lin(b[4], b[4] * 0.97, b[4] * 0.93);
      }
    }
  }
  EnvMap m{W / K, H / K, std::vector<Rgb>(size_t(W / K) * (H / K))};
  for (int j = 0; j < H; j++) {
    for (int i = 0; i < W; i++) {
      Rgb &o = m.px[size_t(j / K) * m.w + i / K], &s = full[size_t(j) * W + i];
      o.r += s.r / (K * K);
      o.g += s.g / (K * K);
      o.b += s.b / (K * K);
    }
  }
  return m;
}

/// 把棚灯图按一个方向上的权重收成一小张：rough < 0 是漫反射，否则是这个粗糙度的反光。
std::vector<DirectX::PackedVector::HALF> prefilter(const EnvMap& e, int w, int h, double rough) {
  std::vector<Vec3> dir;
  std::vector<double> dw;
  for (int j = 0; j < e.h; j++) {
    for (int i = 0; i < e.w; i++) {
      dir.push_back(envDir((i + 0.5) / e.w, (j + 0.5) / e.h));
      dw.push_back(std::cos((0.5 - (j + 0.5) / e.h) * kPi));
    }
  }
  const double a2 = std::pow(rough, 4);
  std::vector<DirectX::PackedVector::HALF> out;
  for (int j = 0; j < h; j++) {
    for (int i = 0; i < w; i++) {
      const Vec3 n = envDir((i + 0.5) / w, (j + 0.5) / h);
      Rgb s;
      double sum = 0;
      for (size_t k = 0; k < dir.size(); k++) {
        const double c = n.x * dir[k].x + n.y * dir[k].y + n.z * dir[k].z;
        if (c <= 0) continue;
        double f = c * dw[k];
        if (rough >= 0) {
          const double q = (1 + c) / 2 * (a2 - 1) + 1;
          f *= a2 / (q * q);
        }
        s.r += f * e.px[k].r;
        s.g += f * e.px[k].g;
        s.b += f * e.px[k].b;
        sum += f;
      }
      for (const double v : {s.r / sum, s.g / sum, s.b / sum, 1.0}) out.push_back(DirectX::PackedVector::XMConvertFloatToHalf(float(v)));
    }
  }
  return out;
}

/// 反光随角度变化的系数（x 乘本色，y 直接加），按粗糙度 0.45 算好一行。
std::vector<float> brdfRow(int n, double rough) {
  const double a = rough * rough, k = a / 2;
  std::vector<float> o;
  for (int i = 0; i < n; i++) {
    const double nv = (i + 0.5) / n, vx = std::sqrt(1 - nv * nv);
    double A = 0, B = 0;
    const int S = 1024;
    for (int s = 0; s < S; s++) {
      const double ph = 2 * kPi * (s + 0.5) / S, u = std::fmod(s * 0.61803398875, 1.0);
      const double ct = std::sqrt((1 - u) / (1 + (a * a - 1) * u)), st = std::sqrt(1 - ct * ct);
      const double vh = std::max(1e-6, st * std::cos(ph) * vx + ct * nv), nl = 2 * vh * ct - nv;
      if (nl <= 0) continue;
      const double g = nl / (nl * (1 - k) + k) * nv / (nv * (1 - k) + k) * vh / (ct * nv), f = std::pow(1 - vh, 5);
      A += g * (1 - f) / S;
      B += g * f / S;
    }
    o.push_back(float(A));
    o.push_back(float(B));
  }
  return o;
}
}  // namespace

struct Renderer::Impl {
  Stage& stage;
  int W, H, samples;
  ComPtr<ID3D11Device> dev;
  ComPtr<ID3D11DeviceContext> ctx;

  ComPtr<ID3D11VertexShader> vsMesh, vsFull;
  ComPtr<ID3D11PixelShader> psBody, psScreen, psMask, psBackdrop, psYuv, psCopy, psFinish;
  ComPtr<ID3D11InputLayout> layout;
  ComPtr<ID3D11Buffer> frameCB, drawCB;
  ComPtr<ID3D11SamplerState> aniso, linear, wrapU;
  ComPtr<ID3D11RasterizerState> raster;
  ComPtr<ID3D11DepthStencilState> depthWrite, depthRead, depthOff;
  ComPtr<ID3D11BlendState> blendAlpha, blendAdd;

  struct Target {
    ComPtr<ID3D11Texture2D> tex;
    ComPtr<ID3D11RenderTargetView> rtv;
    ComPtr<ID3D11ShaderResourceView> srv;
  };
  Target ms, resolved, accum, done, screen;
  ComPtr<ID3D11DepthStencilView> dsv;
  ComPtr<ID3D11ShaderResourceView> envSpec, envDiff, brdf;
  ComPtr<ID3D11Texture2D> planes[3];
  ComPtr<ID3D11ShaderResourceView> planeSrv[3];
  int screenW = 0, screenH = 0, chromaW = 0;

  struct Gpu {
    ComPtr<ID3D11Buffer> vb, ib;
    ComPtr<ID3D11ShaderResourceView> mask;
    UINT count = 0;
  };
  std::vector<Gpu> gpu;

  static constexpr int kRing = 3;
  ComPtr<ID3D11Texture2D> staging[kRing];
  int submitted = 0, delivered = 0;

  Impl(Stage& s, int w, int h, int n) : stage(s), W(w), H(h), samples(std::max(1, n)) {}

  std::string createDevice() {
    const D3D_FEATURE_LEVEL want[] = {D3D_FEATURE_LEVEL_11_0};
    ComPtr<IDXGIFactory1> f1;
    ComPtr<IDXGIFactory6> f6;
    wchar_t force[16] = L"";
    GetEnvironmentVariableW(L"YUNJING_ADAPTER", force, 16);  // 开发用：设成 warp 试没有显卡的电脑
    if (wcscmp(force, L"warp") != 0 && SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&f1)))) {
      f1.As(&f6);
      for (UINT i = 0;; i++) {
        ComPtr<IDXGIAdapter1> ad;
        const HRESULT hr = f6 ? f6->EnumAdapterByGpuPreference(i, DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE, IID_PPV_ARGS(&ad)) : f1->EnumAdapters1(i, &ad);
        if (FAILED(hr)) break;
        DXGI_ADAPTER_DESC1 desc{};
        ad->GetDesc1(&desc);
        if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) continue;
        if (SUCCEEDED(D3D11CreateDevice(ad.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, want, 1, D3D11_SDK_VERSION, &dev, nullptr, &ctx))) {
          return toUtf8(desc.Description);
        }
      }
    }
    check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr, 0, want, 1, D3D11_SDK_VERSION, &dev, nullptr, &ctx), "打不开 Direct3D 11");
    return "软件渲染";
  }

  ComPtr<ID3DBlob> compile(const char* entry, const char* model) {
    ComPtr<ID3DBlob> code, err;
    const HRESULT hr = D3DCompile(kShader, strlen(kShader), nullptr, nullptr, nullptr, entry, model, D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &code, &err);
    if (FAILED(hr)) throw Failure{std::string("显卡程序编不了：") + (err ? static_cast<const char*>(err->GetBufferPointer()) : entry)};
    return code;
  }
  void pixel(const char* entry, ComPtr<ID3D11PixelShader>& out) {
    const auto c = compile(entry, "ps_5_0");
    check(dev->CreatePixelShader(c->GetBufferPointer(), c->GetBufferSize(), nullptr, &out), entry);
  }

  ComPtr<ID3D11Texture2D> texture(int w, int h, DXGI_FORMAT f, UINT bind, UINT msaa = 1, UINT mips = 1, const void* data = nullptr, UINT pitch = 0) {
    D3D11_TEXTURE2D_DESC d{};
    d.Width = UINT(w);
    d.Height = UINT(h);
    d.MipLevels = mips;
    d.ArraySize = 1;
    d.Format = f;
    d.SampleDesc.Count = msaa;
    d.BindFlags = bind;
    if (mips != 1) d.MiscFlags = D3D11_RESOURCE_MISC_GENERATE_MIPS;
    D3D11_SUBRESOURCE_DATA s{data, pitch, 0};
    ComPtr<ID3D11Texture2D> t;
    check(dev->CreateTexture2D(&d, data ? &s : nullptr, &t), "建不了贴图");
    return t;
  }
  ComPtr<ID3D11ShaderResourceView> view(ID3D11Texture2D* t, DXGI_FORMAT f) {
    const CD3D11_SHADER_RESOURCE_VIEW_DESC d(D3D11_SRV_DIMENSION_TEXTURE2D, f);
    ComPtr<ID3D11ShaderResourceView> v;
    check(dev->CreateShaderResourceView(t, &d, &v), "建不了贴图视图");
    return v;
  }
  ComPtr<ID3D11RenderTargetView> target(ID3D11Texture2D* t, DXGI_FORMAT f, bool msaa = false) {
    const CD3D11_RENDER_TARGET_VIEW_DESC d(msaa ? D3D11_RTV_DIMENSION_TEXTURE2DMS : D3D11_RTV_DIMENSION_TEXTURE2D, f);
    ComPtr<ID3D11RenderTargetView> v;
    check(dev->CreateRenderTargetView(t, &d, &v), "建不了画布");
    return v;
  }
  ComPtr<ID3D11Buffer> buffer(const void* data, size_t bytes, UINT bind) {
    const CD3D11_BUFFER_DESC d(UINT(bytes), bind, data ? D3D11_USAGE_IMMUTABLE : D3D11_USAGE_DEFAULT);
    D3D11_SUBRESOURCE_DATA s{data, 0, 0};
    ComPtr<ID3D11Buffer> b;
    check(dev->CreateBuffer(&d, data ? &s : nullptr, &b), "建不了缓冲");
    return b;
  }

  void build() {
    const auto vm = compile("vsMesh", "vs_5_0"), vf = compile("vsFull", "vs_5_0");
    check(dev->CreateVertexShader(vm->GetBufferPointer(), vm->GetBufferSize(), nullptr, &vsMesh), "vsMesh");
    check(dev->CreateVertexShader(vf->GetBufferPointer(), vf->GetBufferSize(), nullptr, &vsFull), "vsFull");
    const D3D11_INPUT_ELEMENT_DESC el[] = {
        {"POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"NORMAL", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 12, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 24, D3D11_INPUT_PER_VERTEX_DATA, 0},
    };
    check(dev->CreateInputLayout(el, 3, vm->GetBufferPointer(), vm->GetBufferSize(), &layout), "顶点格式");
    pixel("psBody", psBody);
    pixel("psScreen", psScreen);
    pixel("psMask", psMask);
    pixel("psBackdrop", psBackdrop);
    pixel("psYuv", psYuv);
    pixel("psCopy", psCopy);
    pixel("psFinish", psFinish);
    frameCB = buffer(nullptr, sizeof(FrameCB), D3D11_BIND_CONSTANT_BUFFER);
    drawCB = buffer(nullptr, sizeof(DrawCB), D3D11_BIND_CONSTANT_BUFFER);

    CD3D11_SAMPLER_DESC sd(D3D11_DEFAULT);
    check(dev->CreateSamplerState(&sd, &linear), "采样");
    sd.Filter = D3D11_FILTER_ANISOTROPIC;
    sd.MaxAnisotropy = 16;
    check(dev->CreateSamplerState(&sd, &aniso), "采样");
    sd = CD3D11_SAMPLER_DESC(D3D11_DEFAULT);
    sd.AddressU = D3D11_TEXTURE_ADDRESS_WRAP;
    check(dev->CreateSamplerState(&sd, &wrapU), "采样");

    CD3D11_RASTERIZER_DESC rd(D3D11_DEFAULT);
    rd.CullMode = D3D11_CULL_NONE;
    rd.MultisampleEnable = TRUE;
    check(dev->CreateRasterizerState(&rd, &raster), "光栅");
    // 远近反着存（近 1 远 0），贴得很近的几层不会打架
    CD3D11_DEPTH_STENCIL_DESC dd(D3D11_DEFAULT);
    dd.DepthFunc = D3D11_COMPARISON_GREATER;
    check(dev->CreateDepthStencilState(&dd, &depthWrite), "深度");
    dd.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
    check(dev->CreateDepthStencilState(&dd, &depthRead), "深度");
    dd.DepthEnable = FALSE;
    check(dev->CreateDepthStencilState(&dd, &depthOff), "深度");
    CD3D11_BLEND_DESC bd(D3D11_DEFAULT);
    auto& b = bd.RenderTarget[0];
    b.BlendEnable = TRUE;
    b.SrcBlend = b.SrcBlendAlpha = D3D11_BLEND_ONE;
    b.DestBlend = b.DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    check(dev->CreateBlendState(&bd, &blendAlpha), "混合");
    b.DestBlend = b.DestBlendAlpha = D3D11_BLEND_ONE;
    check(dev->CreateBlendState(&bd, &blendAdd), "混合");

    const UINT rt = D3D11_BIND_RENDER_TARGET, sr = D3D11_BIND_SHADER_RESOURCE;
    ms.tex = texture(W, H, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, rt, 4);
    ms.rtv = target(ms.tex.Get(), DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, true);
    const auto depth = texture(W, H, DXGI_FORMAT_D32_FLOAT, D3D11_BIND_DEPTH_STENCIL, 4);
    check(dev->CreateDepthStencilView(depth.Get(), nullptr, &dsv), "深度");
    resolved.tex = texture(W, H, DXGI_FORMAT_R8G8B8A8_TYPELESS, rt | sr);
    resolved.srv = view(resolved.tex.Get(), DXGI_FORMAT_R8G8B8A8_UNORM);  // 按编码后的值平均，和 Mac 版一样
    accum.tex = texture(W, H, DXGI_FORMAT_R32G32B32A32_FLOAT, rt | sr);
    accum.rtv = target(accum.tex.Get(), DXGI_FORMAT_R32G32B32A32_FLOAT);
    accum.srv = view(accum.tex.Get(), DXGI_FORMAT_R32G32B32A32_FLOAT);
    done.tex = texture(W, H, DXGI_FORMAT_R8G8B8A8_UNORM, rt);
    done.rtv = target(done.tex.Get(), DXGI_FORMAT_R8G8B8A8_UNORM);
    for (auto& s : staging) {
      D3D11_TEXTURE2D_DESC d{};
      done.tex->GetDesc(&d);
      d.BindFlags = 0;
      d.Usage = D3D11_USAGE_STAGING;
      d.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      check(dev->CreateTexture2D(&d, nullptr, &s), "建不了回读缓冲");
    }

    const bool light = stage.look == "light";
    const EnvMap env = studio(light);
    const auto spec = prefilter(env, 128, 64, 0.45), diff = prefilter(env, 64, 32, -1);
    envSpec = view(texture(128, 64, DXGI_FORMAT_R16G16B16A16_FLOAT, sr, 1, 1, spec.data(), 128 * 8).Get(), DXGI_FORMAT_R16G16B16A16_FLOAT);
    envDiff = view(texture(64, 32, DXGI_FORMAT_R16G16B16A16_FLOAT, sr, 1, 1, diff.data(), 64 * 8).Get(), DXGI_FORMAT_R16G16B16A16_FLOAT);
    std::vector<DirectX::PackedVector::HALF> row;
    for (const float v : brdfRow(64, 0.45)) row.push_back(DirectX::PackedVector::XMConvertFloatToHalf(v));
    brdf = view(texture(64, 1, DXGI_FORMAT_R16G16_FLOAT, sr, 1, 1, row.data(), 64 * 4).Get(), DXGI_FORMAT_R16G16_FLOAT);

    for (const Item& it : stage.items) {
      Gpu g;
      g.vb = buffer(it.mesh.v.data(), it.mesh.v.size() * sizeof(Vertex), D3D11_BIND_VERTEX_BUFFER);
      g.ib = buffer(it.mesh.i.data(), it.mesh.i.size() * 4, D3D11_BIND_INDEX_BUFFER);
      g.count = UINT(it.mesh.i.size());
      if (it.kind == Item::Mask) {
        std::vector<uint16_t> px;
        for (const float a : it.mask.a) px.push_back(uint16_t(std::min(1.f, std::max(0.f, a)) * 65535 + 0.5f));
        g.mask = view(texture(it.mask.w, it.mask.h, DXGI_FORMAT_R16_UNORM, sr, 1, 1, px.data(), UINT(it.mask.w * 2)).Get(), DXGI_FORMAT_R16_UNORM);
      }
      gpu.push_back(std::move(g));
    }
  }

  void makeScreen(int w, int h) {
    if (screen.tex && screenW == w && screenH == h) return;
    screenW = w;
    screenH = h;
    screen.tex = texture(w, h, DXGI_FORMAT_R8G8B8A8_TYPELESS, D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 1, 0);
    screen.rtv = target(screen.tex.Get(), DXGI_FORMAT_R8G8B8A8_UNORM);
    screen.srv = view(screen.tex.Get(), DXGI_FORMAT_R8G8B8A8_UNORM_SRGB);
  }

  void viewport(int w, int h) {
    const CD3D11_VIEWPORT vp(0.f, 0.f, float(w), float(h));
    ctx->RSSetViewports(1, &vp);
  }
  void setDraw(const DrawCB& c) {
    ctx->UpdateSubresource(drawCB.Get(), 0, nullptr, &c, 0, 0);
    ID3D11Buffer* cb[] = {frameCB.Get(), drawCB.Get()};
    ctx->VSSetConstantBuffers(0, 2, cb);
    ctx->PSSetConstantBuffers(0, 2, cb);
  }
  void samplers() {
    ID3D11SamplerState* s[] = {aniso.Get(), linear.Get(), wrapU.Get()};
    ctx->PSSetSamplers(0, 3, s);
  }
  void unbind() {
    ID3D11ShaderResourceView* none[6] = {};
    ctx->PSSetShaderResources(0, 6, none);
    ctx->OMSetRenderTargets(0, nullptr, nullptr);
  }
  /// 铺满一张画布。
  void full(ID3D11RenderTargetView* rtv, int w, int h, ID3D11PixelShader* ps, ID3D11ShaderResourceView* const* srvs, UINT n, ID3D11BlendState* blend) {
    unbind();
    viewport(w, h);
    ctx->OMSetRenderTargets(1, &rtv, nullptr);
    ctx->OMSetBlendState(blend, nullptr, ~0u);
    ctx->OMSetDepthStencilState(depthOff.Get(), 0);
    ctx->RSSetState(raster.Get());
    ctx->IASetInputLayout(nullptr);
    ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ctx->VSSetShader(vsFull.Get(), nullptr, 0);
    ctx->PSSetShader(ps, nullptr, 0);
    ctx->PSSetShaderResources(0, n, srvs);
    samplers();
    ctx->Draw(3, 0);
  }

  void drawItem(size_t i) {
    const Item& it = stage.items[i];
    DrawCB c{};
    c.posScaleX[0] = float(it.pos.x);
    c.posScaleX[1] = float(it.pos.y + (it.onBoard ? stage.bob : 0));
    c.posScaleX[2] = float(it.pos.z);
    c.posScaleX[3] = float(it.sx);
    c.scaleYFlat[0] = float(it.sy);
    c.scaleYFlat[1] = it.flat ? 1.f : 0.f;
    c.uvRect[0] = it.uvScale[0];
    c.uvRect[1] = it.uvScale[1];
    c.uvRect[2] = it.uvOffset[0];
    c.uvRect[3] = it.uvOffset[1];
    std::copy(it.color, it.color + 3, c.tint);
    c.tint[3] = float(it.opacity);
    setDraw(c);
    if (it.kind == Item::Body) {
      ctx->PSSetShader(psBody.Get(), nullptr, 0);
    } else {
      ctx->PSSetShader(it.kind == Item::Screen ? psScreen.Get() : psMask.Get(), nullptr, 0);
      ctx->PSSetShaderResources(0, 1, it.kind == Item::Screen ? screen.srv.GetAddressOf() : gpu[i].mask.GetAddressOf());
    }
    const UINT stride = sizeof(Vertex), off = 0;
    ctx->IASetVertexBuffers(0, 1, gpu[i].vb.GetAddressOf(), &stride, &off);
    ctx->IASetIndexBuffer(gpu[i].ib.Get(), DXGI_FORMAT_R32_UINT, 0);
    ctx->DrawIndexed(gpu[i].count, 0, 0);
  }

  void drawScene(const Camera& cam) {
    const bool light = stage.look == "light", clear = stage.look == "clear";
    FrameCB f{};
    const double sx = 1 / Stage::kHalfFovTan, sy = sx * W / H, n = 0.01, z = 100;
    const double r[3] = {cam.right.x, cam.right.y, cam.right.z}, u[3] = {cam.up.x, cam.up.y, cam.up.z}, b[3] = {cam.back.x, cam.back.y, cam.back.z};
    const double e[3] = {cam.eye.x, cam.eye.y, cam.eye.z};
    double tr = 0, tu = 0, tb = 0;
    for (int i = 0; i < 3; i++) {
      tr -= e[i] * r[i];
      tu -= e[i] * u[i];
      tb -= e[i] * b[i];
    }
    auto row = [&](int i, double x, double y, double d, double one) {
      f.viewProj[i * 4 + 0] = float(x * sx);
      f.viewProj[i * 4 + 1] = float(y * sy);
      f.viewProj[i * 4 + 2] = float(d * n / (z - n) + one * n * z / (z - n));
      f.viewProj[i * 4 + 3] = float(-d);
    };
    for (int i = 0; i < 3; i++) row(i, r[i], u[i], b[i], 0);
    row(3, tr, tu, tb, 1);
    for (int i = 0; i < 3; i++) f.eye[i] = float(e[i]);
    const double kl = std::sqrt(2.2 * 2.2 + 4.5 * 4.5 * 2);
    f.keyDir[0] = float(-2.2 / kl);
    f.keyDir[1] = f.keyDir[2] = float(4.5 / kl);
    f.keyDir[3] = light ? 0.9f : 0.5f;
    f.envLevel[0] = light ? 1.2f : 1.0f;
    const double body[3] = {light ? 0.955 : 0.81, light ? 0.955 : 0.82, light ? 0.955 : 0.84};
    for (int i = 0; i < 3; i++) f.baseColor[i] = float(light ? std::pow(body[i], 2.2) : srgbToLinear(body[i]));
    ctx->UpdateSubresource(frameCB.Get(), 0, nullptr, &f, 0, 0);

    const float bgLight[4] = {float(srgbToLinear(0.91)), float(srgbToLinear(0.902)), float(srgbToLinear(0.886)), 1}, none[4] = {0, 0, 0, 0};
    if (light || clear) {
      ctx->ClearRenderTargetView(ms.rtv.Get(), light ? bgLight : none);
    } else {
      full(ms.rtv.Get(), W, H, psBackdrop.Get(), nullptr, 0, nullptr);
    }
    unbind();
    viewport(W, H);
    ctx->ClearDepthStencilView(dsv.Get(), D3D11_CLEAR_DEPTH, 0, 0);
    ctx->OMSetRenderTargets(1, ms.rtv.GetAddressOf(), dsv.Get());
    ctx->RSSetState(raster.Get());
    ctx->IASetInputLayout(layout.Get());
    ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ctx->VSSetShader(vsMesh.Get(), nullptr, 0);
    samplers();
    ID3D11ShaderResourceView* envs[] = {envSpec.Get(), envDiff.Get(), brdf.Get()};
    ctx->PSSetShaderResources(3, 3, envs);

    // 先画实的，再按先后画半透明的
    ctx->OMSetBlendState(nullptr, nullptr, ~0u);
    ctx->OMSetDepthStencilState(depthWrite.Get(), 0);
    std::vector<size_t> soft;
    for (size_t i = 0; i < stage.items.size(); i++) {
      if (stage.items[i].kind != Item::Mask) {
        drawItem(i);
      } else if (stage.items[i].opacity > 0) {
        soft.push_back(i);
      }
    }
    std::stable_sort(soft.begin(), soft.end(), [&](size_t x, size_t y) { return stage.items[x].order < stage.items[y].order; });
    ctx->OMSetBlendState(blendAlpha.Get(), nullptr, ~0u);
    ctx->OMSetDepthStencilState(depthRead.Get(), 0);
    for (const size_t i : soft) drawItem(i);
    unbind();
    ctx->ResolveSubresource(resolved.tex.Get(), 0, ms.tex.Get(), 0, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB);
  }

  void deliver(const std::function<void(const std::vector<uint8_t>&)>& sink) {
    ID3D11Texture2D* t = staging[delivered % kRing].Get();
    D3D11_MAPPED_SUBRESOURCE m{};
    const HRESULT hr = ctx->Map(t, 0, D3D11_MAP_READ, 0, &m);
    if (FAILED(hr)) check(hr == DXGI_ERROR_DEVICE_REMOVED ? dev->GetDeviceRemovedReason() : hr, "显卡中途停了");
    std::vector<uint8_t> px(size_t(W) * H * 4);
    for (int y = 0; y < H; y++) memcpy(&px[size_t(y) * W * 4], static_cast<const uint8_t*>(m.pData) + size_t(y) * m.RowPitch, size_t(W) * 4);
    ctx->Unmap(t, 0);
    delivered++;
    if (sink) sink(px);
  }
};

Renderer::Renderer(Stage& stage, int width, int height, int samples) : d_(std::make_unique<Impl>(stage, width, height, samples)) {
  adapterName = d_->createDevice();
  d_->build();
}
Renderer::~Renderer() = default;

void Renderer::setImage(const Image& img) {
  d_->makeScreen(img.w, img.h);
  d_->ctx->UpdateSubresource(d_->screen.tex.Get(), 0, nullptr, img.px.data(), UINT(img.w * 4), 0);
  d_->ctx->GenerateMips(d_->screen.srv.Get());
}

void Renderer::setVideoFrame(const YuvFrame& f) {
  auto& d = *d_;
  d.makeScreen(f.w, f.h);
  const uint8_t* src[] = {f.y(), f.u(), f.v()};
  for (int i = 0; i < 3; i++) {
    const int w = i ? f.cw : f.w, h = i ? f.ch : f.h;
    if (!d.planes[i]) {
      d.planes[i] = d.texture(w, h, DXGI_FORMAT_R8_UNORM, D3D11_BIND_SHADER_RESOURCE);
      d.planeSrv[i] = d.view(d.planes[i].Get(), DXGI_FORMAT_R8_UNORM);
    }
    d.ctx->UpdateSubresource(d.planes[i].Get(), 0, nullptr, src[i], UINT(w), 0);
  }
  DrawCB c{};
  if (f.cw != f.w) c.uvRect[2] = 0.25f / float(f.cw);  // 4:2:0 的颜色点靠左
  d.setDraw(c);
  ID3D11ShaderResourceView* s[] = {d.planeSrv[0].Get(), d.planeSrv[1].Get(), d.planeSrv[2].Get()};
  d.full(d.screen.rtv.Get(), f.w, f.h, d.psYuv.Get(), s, 3, nullptr);
  d.unbind();
  d.ctx->GenerateMips(d.screen.srv.Get());
}

void Renderer::frame(double t, int fps) {
  auto& d = *d_;
  if (d.submitted - d.delivered == Impl::kRing) d.deliver(sink);
  const float zero[4] = {};
  d.ctx->ClearRenderTargetView(d.accum.rtv.Get(), zero);
  const double shutter = 0.5 / fps;
  for (int s = 0; s < d.samples; s++) {
    const double k = (s + 0.5) / d.samples;
    const Lens lens = d.stage.update(t + (k - 0.5) * shutter);
    // 光圈上均匀撒点（向日葵排法）
    const double r = d.samples == 1 ? 0 : std::sqrt(k), a = s * 2.39996323;
    d.drawScene(Stage::place(lens, r * std::cos(a), r * std::sin(a)));
    d.full(d.accum.rtv.Get(), d.W, d.H, d.psCopy.Get(), d.resolved.srv.GetAddressOf(), 1, d.blendAdd.Get());
  }
  DrawCB c{};
  c.tint[3] = 1.f / float(d.samples);
  d.setDraw(c);
  d.full(d.done.rtv.Get(), d.W, d.H, d.psFinish.Get(), d.accum.srv.GetAddressOf(), 1, nullptr);
  d.unbind();
  d.ctx->CopyResource(d.staging[d.submitted % Impl::kRing].Get(), d.done.tex.Get());
  d.ctx->Flush();
  d.submitted++;
}

void Renderer::finish() {
  while (d_->delivered < d_->submitted) d_->deliver(sink);
}
