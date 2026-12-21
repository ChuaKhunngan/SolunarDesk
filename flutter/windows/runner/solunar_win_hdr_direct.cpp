#include "solunar_win_hdr_direct.h"

#include <d3d11.h>
#include <d3dcompiler.h>
#include <dcomp.h>
#include <dxgi1_6.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <cwchar>
#include <mutex>
#include <vector>

namespace {

using Microsoft::WRL::ComPtr;

// Fullscreen triangle vertex shader (SV_VertexID, no vertex buffer needed).
constexpr const char* kHdrVsSource = R"(
struct VSOut {
  float4 pos : SV_Position;
  float2 uv  : TEXCOORD0;
};
VSOut main(uint id : SV_VertexID) {
  VSOut o;
  o.uv = float2((id << 1) & 2, id & 2);
  o.pos = float4(o.uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
  return o;
}
)";

// Unified HDR10 / SDR DirectComposition pixel shader:
// - input_mode == 0: RGB/RGBA texture (R10G10B10A2 / BGRA / FP16)
// - input_mode == 1: 10-bit P010 bi-planar YCbCr (BT.2020 limited-range PQ)
// - input_mode == 2: 8-bit NV12 bi-planar YCbCr (BT.709 limited-range)
// - output_mode == 1: True HDR10 PQ passthrough (R10G10B10A2 + BT.2020 ST.2084)
// - output_mode == 0: ST.2084 PQ -> linear BT.2020 -> BT.709 filmic tonemap + sRGB
// - Optional 1-pass FidelityFX CAS sharpening when sharpness > 0.001
constexpr const char* kHdrPsSource = R"(
Texture2D<float4> tex0 : register(t0);
Texture2D<float2> tex1 : register(t1);
SamplerState lin_sampler : register(s0);

cbuffer HdrParams : register(b0) {
  float2 inv_size;
  float sharpness;
  float max_cll_nits;
  uint input_mode;
  uint output_is_hdr;
  uint source_is_pq;
  float sdr_white_nits;
};

float3 ycbcr_bt2020_to_rgb(float y, float2 cbcr) {
  float yf = (y - 64.0 / 1023.0) * (1023.0 / 876.0);
  float cb = (cbcr.x - 512.0 / 1023.0) * (1023.0 / 896.0);
  float cr = (cbcr.y - 512.0 / 1023.0) * (1023.0 / 896.0);
  float r = yf + 1.4746 * cr;
  float g = yf - 0.164553 * cb - 0.571353 * cr;
  float b = yf + 1.8814 * cb;
  return saturate(float3(r, g, b));
}

float3 ycbcr_bt709_to_rgb(float y, float2 cbcr) {
  float yf = (y - 16.0 / 255.0) * (255.0 / 219.0);
  float cb = (cbcr.x - 128.0 / 255.0) * (255.0 / 224.0);
  float cr = (cbcr.y - 128.0 / 255.0) * (255.0 / 224.0);
  float r = yf + 1.5748 * cr;
  float g = yf - 0.187324 * cb - 0.468124 * cr;
  float b = yf + 1.8556 * cb;
  return saturate(float3(r, g, b));
}

float3 sample_source(float2 uv) {
  if (input_mode == 1u) {
    float y = tex0.SampleLevel(lin_sampler, uv, 0).r;
    float2 cbcr = tex1.SampleLevel(lin_sampler, uv, 0).rg;
    return ycbcr_bt2020_to_rgb(y, cbcr);
  } else if (input_mode == 2u) {
    float y = tex0.SampleLevel(lin_sampler, uv, 0).r;
    float2 cbcr = tex1.SampleLevel(lin_sampler, uv, 0).rg;
    return ycbcr_bt709_to_rgb(y, cbcr);
  }
  return tex0.SampleLevel(lin_sampler, uv, 0).rgb;
}

float3 pq_to_linear_nits(float3 pq) {
  const float m1 = 0.1593017578125;
  const float m2 = 78.84375;
  const float c1 = 0.8359375;
  const float c2 = 18.8515625;
  const float c3 = 18.6875;
  float3 p = pow(max(pq, 0.0), 1.0 / m2);
  float3 num = max(p - c1, 0.0);
  float3 den = max(c2 - c3 * p, 1e-6);
  return pow(num / den, 1.0 / m1) * 10000.0;
}

float3 bt2020_to_bt709(float3 c) {
  float r =  1.6604910 * c.r - 0.5876411 * c.g - 0.0728499 * c.b;
  float g = -0.1245505 * c.r + 1.1328999 * c.g - 0.0083494 * c.b;
  float b = -0.0181508 * c.r - 0.1005789 * c.g + 1.1187297 * c.b;
  return max(float3(r, g, b), 0.0);
}

float3 linear_to_srgb(float3 lin) {
  lin = saturate(lin);
  float3 lo = lin * 12.92;
  float3 hi = 1.055 * pow(lin, 1.0 / 2.4) - 0.055;
  return lerp(hi, lo, step(lin, 0.0031308));
}

float3 tonemap_pq_to_sdr(float3 pq) {
  float3 nits = pq_to_linear_nits(pq);
  // Normalize against the monitor's calibrated Windows SDR white level (default 203 nits),
  // then apply smooth luminance-preserving shoulder compression for HDR highlights.
  float ref_white = max(sdr_white_nits, 80.0);
  float3 lin709 = bt2020_to_bt709(nits / ref_white);
  float peak_white = max(max_cll_nits / ref_white, 2.0);
  float lum = dot(lin709, float3(0.2126, 0.7152, 0.0722));
  float mapped_lum = (lum * (1.0 + lum / (peak_white * peak_white))) / (1.0 + lum);
  float scale = (lum > 1e-5) ? (mapped_lum / lum) : 1.0;
  return linear_to_srgb(lin709 * scale);
}

float3 apply_cas(float2 uv, float3 e) {
  float3 b = sample_source(uv + float2(0.0, -inv_size.y));
  float3 d = sample_source(uv + float2(-inv_size.x, 0.0));
  float3 f = sample_source(uv + float2(inv_size.x, 0.0));
  float3 h = sample_source(uv + float2(0.0, inv_size.y));
  float3 mn = min(min(min(d, e), min(f, b)), h);
  float3 mx = max(max(max(d, e), max(f, b)), h);
  float3 amp = saturate(min(mn, 1.0 - mx) / max(mx, 1e-5));
  amp = sqrt(amp);
  float peak = -1.0 / lerp(8.0, 5.0, saturate(sharpness));
  float3 w = amp * peak;
  float3 rcp = 1.0 / (1.0 + 4.0 * w);
  return saturate((e + (b + d + f + h) * w) * rcp);
}

float4 main(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target {
  float3 c = sample_source(uv);
  if (sharpness > 0.001) {
    c = apply_cas(uv, c);
  }
  if (output_is_hdr == 0u && source_is_pq != 0u) {
    c = tonemap_pq_to_sdr(c);
  }
  return float4(c, 1.0);
}
)";

struct HdrShaderParams {
  float inv_size[2];
  float sharpness;
  float max_cll_nits;
  uint32_t input_mode;
  uint32_t output_is_hdr;
  uint32_t source_is_pq;
  float sdr_white_nits;
};

class SolunarWinHdrDirectPresenter {
 public:
  static SolunarWinHdrDirectPresenter& Instance() {
    static SolunarWinHdrDirectPresenter instance;
    return instance;
  }

  void SetHdrMetadata(bool active, uint32_t max_cll, uint32_t max_fall) {
    std::lock_guard<std::mutex> lock(mutex_);
    const bool changed = (hdr_active_ != active) || (max_cll_ != max_cll) ||
                         (max_fall_ != max_fall);
    hdr_active_ = active;
    max_cll_ = max_cll > 0 ? max_cll : 1000;
    max_fall_ = max_fall > 0 ? max_fall : 400;
    if (!hdr_active_) {
      DetachVisualLocked();
    } else if (changed && swap_chain_ && output_is_hdr_) {
      ApplyHdrMetaDataLocked();
    }
  }

  void SetTargetWindow(HWND hwnd) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (hwnd_ != hwnd) {
      ResetSwapChainLocked();
      hwnd_ = hwnd;
    }
  }

  void SetFullscreen(bool fullscreen) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (fullscreen_ != fullscreen) {
      fullscreen_ = fullscreen;
      if (!fullscreen_) {
        DetachVisualLocked();
      }
    }
  }

  int TryPresent(ID3D11Texture2D* src_tex, float sharpness) {
    if (!src_tex) return 0;

    std::lock_guard<std::mutex> lock(mutex_);
    if (!fullscreen_ || !hdr_active_ || !hwnd_ || !IsWindow(hwnd_) ||
        !IsWindowVisible(hwnd_)) {
      DetachVisualLocked();
      return 0;
    }

    D3D11_TEXTURE2D_DESC src_desc{};
    src_tex->GetDesc(&src_desc);
    if (src_desc.Width == 0 || src_desc.Height == 0) {
      return 0;
    }

    RECT client{};
    if (!GetClientRect(hwnd_, &client)) {
      return 0;
    }
    const UINT target_w = static_cast<UINT>(
        (std::max)(1L, client.right - client.left));
    const UINT target_h = static_cast<UINT>(
        (std::max)(1L, client.bottom - client.top));

    ComPtr<ID3D11Device> dev;
    src_tex->GetDevice(&dev);
    if (!dev) return 0;

    if (!EnsurePipelineLocked(dev.Get(), target_w, target_h)) {
      DetachVisualLocked();
      return 0;
    }

    // Create input SRVs matching P010 / NV12 / RGB texture format.
    ComPtr<ID3D11ShaderResourceView> srv0;
    ComPtr<ID3D11ShaderResourceView> srv1;
    uint32_t input_mode = 0;
    if (src_desc.Format == DXGI_FORMAT_P010) {
      input_mode = 1;
      D3D11_SHADER_RESOURCE_VIEW_DESC y_desc{};
      y_desc.Format = DXGI_FORMAT_R16_UNORM;
      y_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      y_desc.Texture2D.MipLevels = 1;
      D3D11_SHADER_RESOURCE_VIEW_DESC uv_desc{};
      uv_desc.Format = DXGI_FORMAT_R16G16_UNORM;
      uv_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      uv_desc.Texture2D.MipLevels = 1;
      if (FAILED(dev->CreateShaderResourceView(src_tex, &y_desc, &srv0)) ||
          FAILED(dev->CreateShaderResourceView(src_tex, &uv_desc, &srv1))) {
        return 0;
      }
    } else if (src_desc.Format == DXGI_FORMAT_NV12) {
      input_mode = 2;
      D3D11_SHADER_RESOURCE_VIEW_DESC y_desc{};
      y_desc.Format = DXGI_FORMAT_R8_UNORM;
      y_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      y_desc.Texture2D.MipLevels = 1;
      D3D11_SHADER_RESOURCE_VIEW_DESC uv_desc{};
      uv_desc.Format = DXGI_FORMAT_R8G8_UNORM;
      uv_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      uv_desc.Texture2D.MipLevels = 1;
      if (FAILED(dev->CreateShaderResourceView(src_tex, &y_desc, &srv0)) ||
          FAILED(dev->CreateShaderResourceView(src_tex, &uv_desc, &srv1))) {
        return 0;
      }
    } else {
      input_mode = 0;
      D3D11_SHADER_RESOURCE_VIEW_DESC rgb_desc{};
      rgb_desc.Format = src_desc.Format;
      rgb_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      rgb_desc.Texture2D.MipLevels = 1;
      if (FAILED(dev->CreateShaderResourceView(src_tex, &rgb_desc, &srv0))) {
        return 0;
      }
    }

    ComPtr<ID3D11Texture2D> back_buffer;
    if (FAILED(swap_chain_->GetBuffer(0, IID_PPV_ARGS(&back_buffer))) ||
        !back_buffer) {
      ResetSwapChainLocked();
      return 0;
    }

    ComPtr<ID3D11RenderTargetView> rtv;
    if (FAILED(dev->CreateRenderTargetView(back_buffer.Get(), nullptr, &rtv)) ||
        !rtv) {
      return 0;
    }

    HdrShaderParams params{};
    params.inv_size[0] = 1.0f / static_cast<float>(src_desc.Width);
    params.inv_size[1] = 1.0f / static_cast<float>(src_desc.Height);
    params.sharpness = sharpness;
    params.max_cll_nits = static_cast<float>(max_cll_);
    params.input_mode = input_mode;
    params.output_is_hdr = output_is_hdr_ ? 1u : 0u;
    params.source_is_pq = hdr_active_ ? 1u : 0u;
    params.sdr_white_nits = sdr_white_nits_;
    context_->UpdateSubresource(cbuffer_.Get(), 0, nullptr, &params, 0, 0);

    D3D11_VIEWPORT vp{};
    vp.TopLeftX = 0.0f;
    vp.TopLeftY = 0.0f;
    vp.Width = static_cast<float>(target_w);
    vp.Height = static_cast<float>(target_h);
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;

    ID3D11RenderTargetView* rtvs[1] = {rtv.Get()};
    ID3D11ShaderResourceView* srvs[2] = {srv0.Get(), srv1.Get()};
    ID3D11Buffer* cbs[1] = {cbuffer_.Get()};
    ID3D11SamplerState* samplers[1] = {sampler_.Get()};

    context_->OMSetRenderTargets(1, rtvs, nullptr);
    context_->OMSetBlendState(nullptr, nullptr, 0xFFFFFFFF);
    context_->OMSetDepthStencilState(nullptr, 0);
    context_->RSSetState(nullptr);
    context_->RSSetViewports(1, &vp);
    context_->IASetInputLayout(nullptr);
    context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context_->VSSetShader(vs_.Get(), nullptr, 0);
    context_->PSSetShader(ps_.Get(), nullptr, 0);
    context_->PSSetConstantBuffers(0, 1, cbs);
    context_->PSSetSamplers(0, 1, samplers);
    context_->PSSetShaderResources(0, 2, srvs);
    context_->Draw(3, 0);

    ID3D11ShaderResourceView* null_srvs[2] = {nullptr, nullptr};
    context_->PSSetShaderResources(0, 2, null_srvs);
    context_->OMSetRenderTargets(0, nullptr, nullptr);

    AttachVisualLocked();

    const UINT sync_interval = allow_tearing_ ? 0u : 1u;
    const UINT present_flags = allow_tearing_ ? DXGI_PRESENT_ALLOW_TEARING : 0u;
    HRESULT hr = swap_chain_->Present(sync_interval, present_flags);
    if (FAILED(hr)) {
      ResetSwapChainLocked();
      return 0;
    }
    return 1;
  }

  void Shutdown() {
    std::lock_guard<std::mutex> lock(mutex_);
    ResetSwapChainLocked();
    hwnd_ = nullptr;
    fullscreen_ = false;
    hdr_active_ = false;
  }

 private:
  SolunarWinHdrDirectPresenter() = default;
  ~SolunarWinHdrDirectPresenter() { Shutdown(); }

  bool QueryMonitorHdrLocked(IDXGIDevice* dxgi_dev) {
    HMONITOR mon = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
    if (!mon || !dxgi_dev) return false;
    ComPtr<IDXGIAdapter> adapter;
    if (FAILED(dxgi_dev->GetAdapter(&adapter)) || !adapter) return false;
    for (UINT i = 0;; ++i) {
      ComPtr<IDXGIOutput> output;
      if (adapter->EnumOutputs(i, &output) == DXGI_ERROR_NOT_FOUND) break;
      if (!output) continue;
      DXGI_OUTPUT_DESC desc{};
      if (SUCCEEDED(output->GetDesc(&desc)) && desc.Monitor == mon) {
        ComPtr<IDXGIOutput6> output6;
        if (SUCCEEDED(output.As(&output6)) && output6) {
          DXGI_OUTPUT_DESC1 desc1{};
          if (SUCCEEDED(output6->GetDesc1(&desc1))) {
            return desc1.ColorSpace ==
                   DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
          }
        }
        break;
      }
    }
    return false;
  }

  float QueryMonitorSdrWhiteNitsLocked() {
    constexpr float kDefaultSdrWhiteNits = 203.0f;
    if (!hwnd_) return kDefaultSdrWhiteNits;
    HMONITOR mon = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
    if (!mon) return kDefaultSdrWhiteNits;

    MONITORINFOEXW mon_info{};
    mon_info.cbSize = sizeof(mon_info);
    if (!GetMonitorInfoW(mon, &mon_info)) return kDefaultSdrWhiteNits;

    UINT32 path_count = 0;
    UINT32 mode_count = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_count,
                                    &mode_count) != ERROR_SUCCESS ||
        path_count == 0) {
      return kDefaultSdrWhiteNits;
    }

    std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_count);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_count);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_count, paths.data(),
                           &mode_count, modes.data(),
                           nullptr) != ERROR_SUCCESS) {
      return kDefaultSdrWhiteNits;
    }

    for (UINT32 i = 0; i < path_count; ++i) {
      DISPLAYCONFIG_SOURCE_DEVICE_NAME src_name{};
      src_name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
      src_name.header.size = sizeof(src_name);
      src_name.header.adapterId = paths[i].sourceInfo.adapterId;
      src_name.header.id = paths[i].sourceInfo.id;
      if (DisplayConfigGetDeviceInfo(&src_name.header) != ERROR_SUCCESS) {
        continue;
      }
      if (std::wcscmp(src_name.viewGdiDeviceName, mon_info.szDevice) != 0) {
        continue;
      }

      DISPLAYCONFIG_SDR_WHITE_LEVEL white_level{};
      white_level.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
      white_level.header.size = sizeof(white_level);
      white_level.header.adapterId = paths[i].targetInfo.adapterId;
      white_level.header.id = paths[i].targetInfo.id;
      if (DisplayConfigGetDeviceInfo(&white_level.header) == ERROR_SUCCESS &&
          white_level.SDRWhiteLevel > 0) {
        // Windows reports SDRWhiteLevel in 1/1000ths of 80 nits (1000 == 80 nits).
        const float nits = static_cast<float>(white_level.SDRWhiteLevel) * 0.08f;
        return (std::clamp)(nits, 80.0f, 480.0f);
      }
      break;
    }
    return kDefaultSdrWhiteNits;
  }

  bool EnsureShadersLocked(ID3D11Device* dev) {
    if (vs_ && ps_ && cbuffer_ && sampler_) return true;

    ComPtr<ID3DBlob> vs_blob;
    ComPtr<ID3DBlob> ps_blob;
    ComPtr<ID3DBlob> err_blob;
    if (FAILED(D3DCompile(kHdrVsSource, std::strlen(kHdrVsSource), nullptr,
                          nullptr, nullptr, "main", "vs_5_0", 0, 0, &vs_blob,
                          &err_blob))) {
      return false;
    }
    if (FAILED(D3DCompile(kHdrPsSource, std::strlen(kHdrPsSource), nullptr,
                          nullptr, nullptr, "main", "ps_5_0", 0, 0, &ps_blob,
                          &err_blob))) {
      return false;
    }
    if (FAILED(dev->CreateVertexShader(vs_blob->GetBufferPointer(),
                                       vs_blob->GetBufferSize(), nullptr,
                                       &vs_))) {
      return false;
    }
    if (FAILED(dev->CreatePixelShader(ps_blob->GetBufferPointer(),
                                      ps_blob->GetBufferSize(), nullptr,
                                      &ps_))) {
      return false;
    }

    D3D11_BUFFER_DESC cb_desc{};
    cb_desc.ByteWidth = sizeof(HdrShaderParams);
    cb_desc.Usage = D3D11_USAGE_DEFAULT;
    cb_desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    if (FAILED(dev->CreateBuffer(&cb_desc, nullptr, &cbuffer_))) {
      return false;
    }

    D3D11_SAMPLER_DESC samp_desc{};
    samp_desc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    samp_desc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(dev->CreateSamplerState(&samp_desc, &sampler_))) {
      return false;
    }
    return true;
  }

  void ApplyHdrMetaDataLocked() {
    if (!swap_chain_ || !output_is_hdr_) return;
    DXGI_HDR_METADATA_HDR10 meta{};
    // ITU-R BT.2020 chromaticity primaries in 0.00002 increments.
    meta.RedPrimary[0] = 35400;
    meta.RedPrimary[1] = 14600;
    meta.GreenPrimary[0] = 8500;
    meta.GreenPrimary[1] = 39850;
    meta.BluePrimary[0] = 6550;
    meta.BluePrimary[1] = 2300;
    meta.WhitePoint[0] = 15635;
    meta.WhitePoint[1] = 16450;
    meta.MaxMasteringLuminance = max_cll_ * 10000u;
    meta.MinMasteringLuminance = 50u;  // 0.005 cd/m^2
    meta.MaxContentLightLevel = static_cast<UINT16>(
        (std::min)(max_cll_, 10000u));
    meta.MaxFrameAverageLightLevel = static_cast<UINT16>(
        (std::min)(max_fall_, 10000u));
    swap_chain_->SetHDRMetaData(DXGI_HDR_METADATA_TYPE_HDR10, sizeof(meta),
                                &meta);
  }

  bool EnsurePipelineLocked(ID3D11Device* dev, UINT width, UINT height) {
    ComPtr<IDXGIDevice> dxgi_dev;
    if (FAILED(dev->QueryInterface(IID_PPV_ARGS(&dxgi_dev))) || !dxgi_dev) {
      return false;
    }

    const bool hdr_out = QueryMonitorHdrLocked(dxgi_dev.Get());
    sdr_white_nits_ = QueryMonitorSdrWhiteNitsLocked();
    if (device_.Get() == dev && swap_chain_ && sc_width_ == width &&
        sc_height_ == height && output_is_hdr_ == hdr_out) {
      return true;
    }

    ResetSwapChainLocked();
    device_ = dev;
    dev->GetImmediateContext(&context_);
    if (!context_) return false;
    if (!EnsureShadersLocked(dev)) return false;

    ComPtr<IDXGIAdapter> adapter;
    if (FAILED(dxgi_dev->GetAdapter(&adapter)) || !adapter) return false;
    ComPtr<IDXGIFactory2> factory2;
    if (FAILED(adapter->GetParent(IID_PPV_ARGS(&factory2))) || !factory2) {
      return false;
    }

    allow_tearing_ = false;
    ComPtr<IDXGIFactory5> factory5;
    if (SUCCEEDED(factory2.As(&factory5)) && factory5) {
      BOOL tearing = FALSE;
      if (SUCCEEDED(factory5->CheckFeatureSupport(
              DXGI_FEATURE_PRESENT_ALLOW_TEARING, &tearing, sizeof(tearing)))) {
        allow_tearing_ = (tearing == TRUE);
      }
    }

    DXGI_SWAP_CHAIN_DESC1 sc_desc{};
    sc_desc.Width = width;
    sc_desc.Height = height;
    sc_desc.Format = hdr_out ? DXGI_FORMAT_R10G10B10A2_UNORM
                             : DXGI_FORMAT_B8G8R8A8_UNORM;
    sc_desc.Stereo = FALSE;
    sc_desc.SampleDesc.Count = 1;
    sc_desc.SampleDesc.Quality = 0;
    sc_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sc_desc.BufferCount = 3;
    sc_desc.Scaling = DXGI_SCALING_STRETCH;
    sc_desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    sc_desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    sc_desc.Flags = allow_tearing_ ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0u;

    ComPtr<IDXGISwapChain1> sc1;
    HRESULT hr = factory2->CreateSwapChainForComposition(dev, &sc_desc, nullptr,
                                                         &sc1);
    if (FAILED(hr) && allow_tearing_) {
      // Retry without ALLOW_TEARING if composition swap chain rejects it on
      // older WDDM drivers.
      allow_tearing_ = false;
      sc_desc.Flags = 0;
      hr = factory2->CreateSwapChainForComposition(dev, &sc_desc, nullptr, &sc1);
    }
    if (FAILED(hr) || !sc1) {
      ResetSwapChainLocked();
      return false;
    }

    if (FAILED(sc1.As(&swap_chain_)) || !swap_chain_) {
      ResetSwapChainLocked();
      return false;
    }

    output_is_hdr_ = hdr_out;
    if (output_is_hdr_) {
      swap_chain_->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
      ApplyHdrMetaDataLocked();
    }

    if (FAILED(DCompositionCreateDevice(dxgi_dev.Get(),
                                        IID_PPV_ARGS(&dcomp_device_))) ||
        !dcomp_device_) {
      ResetSwapChainLocked();
      return false;
    }
    if (FAILED(dcomp_device_->CreateTargetForHwnd(hwnd_, FALSE,
                                                  &dcomp_target_)) ||
        !dcomp_target_) {
      ResetSwapChainLocked();
      return false;
    }
    if (FAILED(dcomp_device_->CreateVisual(&dcomp_visual_)) || !dcomp_visual_) {
      ResetSwapChainLocked();
      return false;
    }
    if (FAILED(dcomp_visual_->SetContent(swap_chain_.Get()))) {
      ResetSwapChainLocked();
      return false;
    }

    sc_width_ = width;
    sc_height_ = height;
    visual_attached_ = false;
    return true;
  }

  void AttachVisualLocked() {
    if (!visual_attached_ && dcomp_target_ && dcomp_visual_ && dcomp_device_) {
      dcomp_target_->SetRoot(dcomp_visual_.Get());
      dcomp_device_->Commit();
      visual_attached_ = true;
    }
  }

  void DetachVisualLocked() {
    if (visual_attached_ && dcomp_target_ && dcomp_device_) {
      dcomp_target_->SetRoot(nullptr);
      dcomp_device_->Commit();
      visual_attached_ = false;
    }
  }

  void ResetSwapChainLocked() {
    DetachVisualLocked();
    dcomp_visual_.Reset();
    dcomp_target_.Reset();
    dcomp_device_.Reset();
    swap_chain_.Reset();
    sampler_.Reset();
    cbuffer_.Reset();
    ps_.Reset();
    vs_.Reset();
    context_.Reset();
    device_.Reset();
    sc_width_ = 0;
    sc_height_ = 0;
    output_is_hdr_ = false;
    allow_tearing_ = false;
  }

  std::mutex mutex_;
  HWND hwnd_ = nullptr;
  bool fullscreen_ = false;
  bool hdr_active_ = false;
  uint32_t max_cll_ = 1000;
  uint32_t max_fall_ = 400;
  float sdr_white_nits_ = 203.0f;

  ComPtr<ID3D11Device> device_;
  ComPtr<ID3D11DeviceContext> context_;
  ComPtr<ID3D11VertexShader> vs_;
  ComPtr<ID3D11PixelShader> ps_;
  ComPtr<ID3D11Buffer> cbuffer_;
  ComPtr<ID3D11SamplerState> sampler_;
  ComPtr<IDXGISwapChain4> swap_chain_;
  ComPtr<IDCompositionDevice> dcomp_device_;
  ComPtr<IDCompositionTarget> dcomp_target_;
  ComPtr<IDCompositionVisual> dcomp_visual_;
  UINT sc_width_ = 0;
  UINT sc_height_ = 0;
  bool output_is_hdr_ = false;
  bool allow_tearing_ = false;
  bool visual_attached_ = false;
};

}  // namespace

extern "C" __declspec(dllexport) void SolunarWinSetHdrMetadata(
    int active,
    uint32_t max_cll,
    uint32_t max_fall) {
  SolunarWinHdrDirectPresenter::Instance().SetHdrMetadata(active != 0, max_cll,
                                                          max_fall);
}

extern "C" __declspec(dllexport) void SolunarWinHdrSetTargetWindow(void* hwnd) {
  SolunarWinHdrDirectPresenter::Instance().SetTargetWindow(
      static_cast<HWND>(hwnd));
}

extern "C" __declspec(dllexport) void SolunarWinHdrSetFullscreen(
    int fullscreen) {
  SolunarWinHdrDirectPresenter::Instance().SetFullscreen(fullscreen != 0);
}

extern "C" __declspec(dllexport) int SolunarWinHdrTryPresent(void* d3d11_tex,
                                                             float sharpness) {
  return SolunarWinHdrDirectPresenter::Instance().TryPresent(
      static_cast<ID3D11Texture2D*>(d3d11_tex), sharpness);
}

extern "C" __declspec(dllexport) void SolunarWinHdrShutdown() {
  SolunarWinHdrDirectPresenter::Instance().Shutdown();
}
