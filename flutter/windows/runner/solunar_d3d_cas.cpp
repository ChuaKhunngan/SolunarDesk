#include "solunar_d3d_cas.h"

#include <d3d11.h>
#include <d3dcompiler.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>

namespace {

using Microsoft::WRL::ComPtr;

struct CasConstants {
  float sharpness;
  uint32_t width;
  uint32_t height;
  float pad;
};

static_assert(sizeof(CasConstants) == 16,
              "D3D11 constant buffer must be 16-byte aligned");

constexpr char kCasHlslSource[] = R"HLSL(
cbuffer CasParams : register(b0) {
    float g_sharpness;
    uint g_width;
    uint g_height;
    float g_pad;
};

Texture2D<float4> g_srcTex : register(t0);

float4 VSMain(uint vid : SV_VertexID) : SV_Position {
    float2 pos = float2((vid == 2) ? 3.0 : -1.0, (vid == 1) ? 3.0 : -1.0);
    return float4(pos, 0.0, 1.0);
}

float4 PSMain(float4 svPos : SV_Position) : SV_Target {
    int2 p = int2(svPos.xy);
    int2 maxP = int2(int(g_width) - 1, int(g_height) - 1);

    float4 center = g_srcTex.Load(int3(clamp(p, int2(0, 0), maxP), 0));
    float3 c = center.rgb;
    float3 n = g_srcTex.Load(int3(clamp(p + int2(0, -1), int2(0, 0), maxP), 0)).rgb;
    float3 s = g_srcTex.Load(int3(clamp(p + int2(0,  1), int2(0, 0), maxP), 0)).rgb;
    float3 w = g_srcTex.Load(int3(clamp(p + int2(-1, 0), int2(0, 0), maxP), 0)).rgb;
    float3 e = g_srcTex.Load(int3(clamp(p + int2( 1, 0), int2(0, 0), maxP), 0)).rgb;

    float3 minRgb = min(c, min(min(n, s), min(w, e)));
    float3 maxRgb = max(c, max(max(n, s), max(w, e)));

    float3 invMax = rcp(max(maxRgb, float3(1e-5, 1e-5, 1e-5)));
    float3 amp = sqrt(saturate(min(minRgb, max(2.0 - maxRgb, 0.0)) * invMax));

    float peak = -1.0 / lerp(8.0, 5.0, saturate(g_sharpness));
    float3 weight = amp * peak;

    float3 outRgb = (c + (n + s + w + e) * weight) * rcp(1.0 + 4.0 * weight);
    return float4(saturate(outRgb), 1.0);
}
)HLSL";

constexpr size_t kOutputRingSize = 8;
constexpr size_t kMaxRingsPerDevice = 8;
constexpr size_t kMaxCachedDevices = 8;

struct CasOutputKey {
  UINT width = 0;
  UINT height = 0;
  DXGI_FORMAT format = DXGI_FORMAT_UNKNOWN;

  bool operator==(const CasOutputKey& other) const {
    return width == other.width && height == other.height &&
           format == other.format;
  }
};

struct CasOutputKeyHash {
  size_t operator()(const CasOutputKey& k) const {
    size_t h = static_cast<size_t>(k.width);
    h = h * 31u + static_cast<size_t>(k.height);
    h = h * 31u + static_cast<size_t>(k.format);
    return h;
  }
};

struct CasOutputRing {
  ComPtr<ID3D11Texture2D> out_tex[kOutputRingSize];
  ComPtr<ID3D11RenderTargetView> out_rtv[kOutputRingSize];
  size_t ring_index = 0;
  uint64_t last_used_seq = 0;
};

struct CompiledCasShaders {
  ComPtr<ID3DBlob> vs_blob;
  ComPtr<ID3DBlob> ps_blob;
  bool attempted = false;
  bool ok = false;
};

struct DeviceCasContext {
  std::mutex mutex;
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11VertexShader> vs;
  ComPtr<ID3D11PixelShader> ps;
  ComPtr<ID3D11Buffer> cbuffer;
  ComPtr<ID3D11RasterizerState> rasterizer;
  ComPtr<ID3D11BlendState> blend;
  ComPtr<ID3D11DepthStencilState> depth_stencil;
  bool initialized = false;
  bool init_failed = false;

  std::unordered_map<CasOutputKey, CasOutputRing, CasOutputKeyHash> rings;
  std::atomic<uint64_t> last_used_seq{0};

  explicit DeviceCasContext(ID3D11Device* dev) : device(dev) {}

  bool EnsurePipelineLocked(ID3DBlob* vs_blob, ID3DBlob* ps_blob) {
    if (initialized) {
      return !init_failed && vs && ps;
    }
    initialized = true;
    if (!device || !vs_blob || !ps_blob) {
      init_failed = true;
      return false;
    }

    HRESULT hr = device->CreateVertexShader(vs_blob->GetBufferPointer(),
                                            vs_blob->GetBufferSize(), nullptr,
                                            &vs);
    if (FAILED(hr)) {
      init_failed = true;
      return false;
    }

    hr = device->CreatePixelShader(ps_blob->GetBufferPointer(),
                                   ps_blob->GetBufferSize(), nullptr, &ps);
    if (FAILED(hr)) {
      init_failed = true;
      return false;
    }

    D3D11_BUFFER_DESC cb_desc{};
    cb_desc.ByteWidth = sizeof(CasConstants);
    cb_desc.Usage = D3D11_USAGE_DEFAULT;
    cb_desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    hr = device->CreateBuffer(&cb_desc, nullptr, &cbuffer);
    if (FAILED(hr)) {
      init_failed = true;
      return false;
    }

    D3D11_RASTERIZER_DESC rs_desc{};
    rs_desc.FillMode = D3D11_FILL_SOLID;
    rs_desc.CullMode = D3D11_CULL_NONE;
    rs_desc.DepthClipEnable = FALSE;
    hr = device->CreateRasterizerState(&rs_desc, &rasterizer);
    if (FAILED(hr)) {
      init_failed = true;
      return false;
    }

    D3D11_BLEND_DESC bs_desc{};
    bs_desc.RenderTarget[0].BlendEnable = FALSE;
    bs_desc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    hr = device->CreateBlendState(&bs_desc, &blend);
    if (FAILED(hr)) {
      init_failed = true;
      return false;
    }

    D3D11_DEPTH_STENCIL_DESC ds_desc{};
    ds_desc.DepthEnable = FALSE;
    ds_desc.StencilEnable = FALSE;
    hr = device->CreateDepthStencilState(&ds_desc, &depth_stencil);
    if (FAILED(hr)) {
      init_failed = true;
      return false;
    }

    return true;
  }

  CasOutputRing* EnsureOutputRingLocked(UINT width, UINT height,
                                        DXGI_FORMAT format, uint64_t seq) {
    CasOutputKey key{width, height, format};
    auto it = rings.find(key);
    if (it != rings.end()) {
      it->second.last_used_seq = seq;
      return &it->second;
    }

    if (rings.size() >= kMaxRingsPerDevice) {
      auto oldest = rings.begin();
      for (auto iter = rings.begin(); iter != rings.end(); ++iter) {
        if (iter->second.last_used_seq < oldest->second.last_used_seq) {
          oldest = iter;
        }
      }
      rings.erase(oldest);
    }

    CasOutputRing ring{};
    ring.last_used_seq = seq;

    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = width;
    desc.Height = height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = format;
    desc.SampleDesc.Count = 1;
    desc.SampleDesc.Quality = 0;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    desc.CPUAccessFlags = 0;
    desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;

    for (size_t i = 0; i < kOutputRingSize; ++i) {
      HRESULT hr = device->CreateTexture2D(&desc, nullptr, &ring.out_tex[i]);
      if (FAILED(hr)) {
        return nullptr;
      }

      D3D11_RENDER_TARGET_VIEW_DESC rtv_desc{};
      rtv_desc.Format = format;
      rtv_desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
      rtv_desc.Texture2D.MipSlice = 0;
      hr = device->CreateRenderTargetView(ring.out_tex[i].Get(), &rtv_desc,
                                          &ring.out_rtv[i]);
      if (FAILED(hr)) {
        return nullptr;
      }
    }

    auto inserted = rings.emplace(key, std::move(ring));
    return &inserted.first->second;
  }
};

std::mutex g_cas_map_mutex;
CompiledCasShaders g_cas_shaders;
std::unordered_map<ID3D11Device*, std::shared_ptr<DeviceCasContext>>
    g_cas_devices;
std::atomic<uint64_t> g_cas_seq{0};

bool IsSupportedFormat(DXGI_FORMAT fmt) {
  return fmt == DXGI_FORMAT_B8G8R8A8_UNORM ||
         fmt == DXGI_FORMAT_R8G8B8A8_UNORM ||
         fmt == DXGI_FORMAT_R16G16B16A16_FLOAT;
}

bool EnsureCompiledShadersLocked() {
  if (g_cas_shaders.attempted) {
    return g_cas_shaders.ok;
  }
  g_cas_shaders.attempted = true;

  const size_t src_len = std::strlen(kCasHlslSource);
  ComPtr<ID3DBlob> err_blob;

  HRESULT hr = D3DCompile(kCasHlslSource, src_len, "solunar_cas.hlsl", nullptr,
                          nullptr, "VSMain", "vs_5_0",
                          D3DCOMPILE_OPTIMIZATION_LEVEL3, 0,
                          &g_cas_shaders.vs_blob, &err_blob);
  if (FAILED(hr) || !g_cas_shaders.vs_blob) {
    return false;
  }

  err_blob.Reset();
  hr = D3DCompile(kCasHlslSource, src_len, "solunar_cas.hlsl", nullptr, nullptr,
                  "PSMain", "ps_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0,
                  &g_cas_shaders.ps_blob, &err_blob);
  if (FAILED(hr) || !g_cas_shaders.ps_blob) {
    g_cas_shaders.vs_blob.Reset();
    return false;
  }

  g_cas_shaders.ok = true;
  return true;
}

struct D3D11StateGuard {
  ID3D11DeviceContext* ctx = nullptr;
  ComPtr<ID3D11InputLayout> input_layout;
  D3D11_PRIMITIVE_TOPOLOGY topology = D3D11_PRIMITIVE_TOPOLOGY_UNDEFINED;
  ComPtr<ID3D11VertexShader> vs;
  ID3D11ClassInstance* vs_instances[256] = {};
  UINT vs_instance_count = 256;
  ComPtr<ID3D11PixelShader> ps;
  ID3D11ClassInstance* ps_instances[256] = {};
  UINT ps_instance_count = 256;
  ComPtr<ID3D11Buffer> ps_cb;
  ComPtr<ID3D11ShaderResourceView> ps_srv;
  ComPtr<ID3D11RasterizerState> rs_state;
  UINT num_viewports =
      D3D11_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE;
  D3D11_VIEWPORT
      viewports[D3D11_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE] = {};
  ComPtr<ID3D11BlendState> blend_state;
  FLOAT blend_factor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
  UINT sample_mask = 0xFFFFFFFFu;
  ComPtr<ID3D11DepthStencilState> ds_state;
  UINT stencil_ref = 0;
  ComPtr<ID3D11RenderTargetView> rtv;
  ComPtr<ID3D11DepthStencilView> dsv;

  explicit D3D11StateGuard(ID3D11DeviceContext* context) : ctx(context) {
    if (!ctx) return;
    ctx->IAGetInputLayout(&input_layout);
    ctx->IAGetPrimitiveTopology(&topology);
    ctx->VSGetShader(&vs, vs_instances, &vs_instance_count);
    ctx->PSGetShader(&ps, ps_instances, &ps_instance_count);
    ctx->PSGetConstantBuffers(0, 1, &ps_cb);
    ctx->PSGetShaderResources(0, 1, &ps_srv);
    ctx->RSGetState(&rs_state);
    ctx->RSGetViewports(&num_viewports, viewports);
    ctx->OMGetBlendState(&blend_state, blend_factor, &sample_mask);
    ctx->OMGetDepthStencilState(&ds_state, &stencil_ref);
    ctx->OMGetRenderTargets(1, &rtv, &dsv);
  }

  ~D3D11StateGuard() {
    if (ctx) {
      ID3D11RenderTargetView* rtvs[1] = {rtv.Get()};
      ID3D11ShaderResourceView* srvs[1] = {ps_srv.Get()};
      ID3D11Buffer* cbs[1] = {ps_cb.Get()};
      ctx->IASetInputLayout(input_layout.Get());
      ctx->IASetPrimitiveTopology(topology);
      ctx->VSSetShader(vs.Get(), vs_instances, vs_instance_count);
      ctx->PSSetShader(ps.Get(), ps_instances, ps_instance_count);
      ctx->PSSetConstantBuffers(0, 1, cbs);
      ctx->PSSetShaderResources(0, 1, srvs);
      ctx->RSSetState(rs_state.Get());
      ctx->RSSetViewports(num_viewports, viewports);
      ctx->OMSetBlendState(blend_state.Get(), blend_factor, sample_mask);
      ctx->OMSetDepthStencilState(ds_state.Get(), stencil_ref);
      ctx->OMSetRenderTargets(1, rtvs, dsv.Get());
    }
    for (UINT i = 0; i < vs_instance_count; ++i) {
      if (vs_instances[i]) vs_instances[i]->Release();
    }
    for (UINT i = 0; i < ps_instance_count; ++i) {
      if (ps_instances[i]) ps_instances[i]->Release();
    }
  }

  D3D11StateGuard(const D3D11StateGuard&) = delete;
  D3D11StateGuard& operator=(const D3D11StateGuard&) = delete;
};

}  // namespace

extern "C" __declspec(dllexport) void SolunarWinCasClearCache() {
  std::lock_guard<std::mutex> lock(g_cas_map_mutex);
  g_cas_devices.clear();
}

extern "C" __declspec(dllexport) void* SolunarWinProcessCasTexture(
    void* d3d11_tex, float sharpness) {
  if (!d3d11_tex || sharpness <= 0.001f) {
    return d3d11_tex;
  }

  const float clamped_sharpness = std::clamp(sharpness, 0.0f, 1.0f);
  auto* src_tex = static_cast<ID3D11Texture2D*>(d3d11_tex);

  D3D11_TEXTURE2D_DESC src_desc{};
  src_tex->GetDesc(&src_desc);
  if (src_desc.Width == 0 || src_desc.Height == 0 ||
      !IsSupportedFormat(src_desc.Format) ||
      (src_desc.BindFlags & D3D11_BIND_SHADER_RESOURCE) == 0) {
    return d3d11_tex;
  }

  ComPtr<ID3D11Device> device;
  src_tex->GetDevice(&device);
  if (!device) {
    return d3d11_tex;
  }

  ComPtr<ID3D11DeviceContext> ctx;
  device->GetImmediateContext(&ctx);
  if (!ctx) {
    return d3d11_tex;
  }

  const uint64_t seq = g_cas_seq.fetch_add(1, std::memory_order_relaxed) + 1;
  std::shared_ptr<DeviceCasContext> dev_ctx;
  ComPtr<ID3DBlob> vs_blob;
  ComPtr<ID3DBlob> ps_blob;
  {
    std::lock_guard<std::mutex> map_lock(g_cas_map_mutex);
    if (!EnsureCompiledShadersLocked()) {
      return d3d11_tex;
    }
    vs_blob = g_cas_shaders.vs_blob;
    ps_blob = g_cas_shaders.ps_blob;

    auto it = g_cas_devices.find(device.Get());
    if (it != g_cas_devices.end()) {
      dev_ctx = it->second;
      dev_ctx->last_used_seq.store(seq, std::memory_order_relaxed);
    } else {
      // Prune removed devices first, then evict LRU if at capacity.
      for (auto iter = g_cas_devices.begin(); iter != g_cas_devices.end();) {
        if (!iter->second || !iter->second->device ||
            iter->second->device->GetDeviceRemovedReason() != S_OK) {
          iter = g_cas_devices.erase(iter);
        } else {
          ++iter;
        }
      }
      if (g_cas_devices.size() >= kMaxCachedDevices) {
        auto oldest = g_cas_devices.begin();
        for (auto iter = g_cas_devices.begin(); iter != g_cas_devices.end();
             ++iter) {
          if (iter->second->last_used_seq.load(std::memory_order_relaxed) <
              oldest->second->last_used_seq.load(std::memory_order_relaxed)) {
            oldest = iter;
          }
        }
        g_cas_devices.erase(oldest);
      }

      dev_ctx = std::make_shared<DeviceCasContext>(device.Get());
      dev_ctx->last_used_seq.store(seq, std::memory_order_relaxed);
      g_cas_devices.emplace(device.Get(), dev_ctx);
    }
  }

  std::lock_guard<std::mutex> dev_lock(dev_ctx->mutex);

  if (!dev_ctx->EnsurePipelineLocked(vs_blob.Get(), ps_blob.Get())) {
    return d3d11_tex;
  }
  CasOutputRing* ring = dev_ctx->EnsureOutputRingLocked(
      src_desc.Width, src_desc.Height, src_desc.Format, seq);
  if (!ring) {
    return d3d11_tex;
  }

  D3D11_SHADER_RESOURCE_VIEW_DESC srv_desc{};
  srv_desc.Format = src_desc.Format;
  srv_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
  srv_desc.Texture2D.MostDetailedMip = 0;
  srv_desc.Texture2D.MipLevels = 1;

  ComPtr<ID3D11ShaderResourceView> src_srv;
  if (FAILED(device->CreateShaderResourceView(src_tex, &srv_desc, &src_srv))) {
    return d3d11_tex;
  }

  const size_t out_idx = ring->ring_index;
  ring->ring_index = (out_idx + 1) % kOutputRingSize;
  ID3D11RenderTargetView* rtv = ring->out_rtv[out_idx].Get();
  ID3D11Texture2D* out_tex = ring->out_tex[out_idx].Get();

  CasConstants constants{};
  constants.sharpness = clamped_sharpness;
  constants.width = static_cast<uint32_t>(src_desc.Width);
  constants.height = static_cast<uint32_t>(src_desc.Height);
  constants.pad = 0.0f;
  ctx->UpdateSubresource(dev_ctx->cbuffer.Get(), 0, nullptr, &constants, 0, 0);

  D3D11_VIEWPORT vp{};
  vp.TopLeftX = 0.0f;
  vp.TopLeftY = 0.0f;
  vp.Width = static_cast<float>(src_desc.Width);
  vp.Height = static_cast<float>(src_desc.Height);
  vp.MinDepth = 0.0f;
  vp.MaxDepth = 1.0f;

  ID3D11Buffer* cbs[1] = {dev_ctx->cbuffer.Get()};
  ID3D11ShaderResourceView* srvs[1] = {src_srv.Get()};
  ID3D11RenderTargetView* rtvs[1] = {rtv};
  const float blend_factor[4] = {0.0f, 0.0f, 0.0f, 0.0f};

  // Preserve the immediate context's 3D pipeline state so callers sharing this
  // ID3D11Device (such as NativeDevice::Nv12ToBgra) do not have their shaders,
  // SRVs, or input layout clobbered between frames.
  D3D11StateGuard state_guard(ctx.Get());

  ctx->OMSetRenderTargets(1, rtvs, nullptr);
  ctx->IASetInputLayout(nullptr);
  ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  ctx->VSSetShader(dev_ctx->vs.Get(), nullptr, 0);
  ctx->PSSetShader(dev_ctx->ps.Get(), nullptr, 0);
  ctx->PSSetConstantBuffers(0, 1, cbs);
  ctx->PSSetShaderResources(0, 1, srvs);
  ctx->RSSetState(dev_ctx->rasterizer.Get());
  ctx->RSSetViewports(1, &vp);
  ctx->OMSetBlendState(dev_ctx->blend.Get(), blend_factor, 0xFFFFFFFFu);
  ctx->OMSetDepthStencilState(dev_ctx->depth_stencil.Get(), 0);

  ctx->Draw(3, 0);

  ID3D11ShaderResourceView* null_srvs[1] = {nullptr};
  ID3D11RenderTargetView* null_rtvs[1] = {nullptr};
  ctx->PSSetShaderResources(0, 1, null_srvs);
  ctx->OMSetRenderTargets(1, null_rtvs, nullptr);
  ctx->Flush();

  return static_cast<void*>(out_tex);
}
