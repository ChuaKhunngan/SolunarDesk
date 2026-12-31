// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#include <array>
#include <atomic>
#include <cstdio>
#include <list>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <d3d11.h>
#include <d3d12.h>
#include <dxgi.h>

#include "win.h"
#include <cstring>
#include "util.h"

#define LOG_MODULE "WIN"
#include "log.h"

#define NUMVERTICES 6

typedef struct _VERTEX {
  DirectX::XMFLOAT3 Pos;
  DirectX::XMFLOAT2 TexCoord;
} VERTEX;

bool NativeDevice::Init(int64_t luid, ID3D11Device *device, int pool_size) {
  if (device) {
    if (!InitFromDevice(device))
      return false;
  } else {
    if (!InitFromLuid(luid))
      return false;
  }
  if (!SetMultithreadProtected())
    return false;
  if (!InitQuery())
    return false;
  if (!InitVideoDevice())
    return false;
  count_ = pool_size;
  texture_.resize(count_);
  std::fill(texture_.begin(), texture_.end(), nullptr);
  return true;
}

bool NativeDevice::InitFromLuid(int64_t luid) {
  HRESULT hr = S_OK;

  HRB(CreateDXGIFactory1(IID_IDXGIFactory1,
                         (void **)factory1_.ReleaseAndGetAddressOf()));

  ComPtr<IDXGIAdapter1> tmpAdapter = nullptr;
  UINT i = 0;
  while (!FAILED(
      factory1_->EnumAdapters1(i, tmpAdapter.ReleaseAndGetAddressOf()))) {
    i++;
    DXGI_ADAPTER_DESC1 desc = DXGI_ADAPTER_DESC1();
    tmpAdapter->GetDesc1(&desc);
    if (LUID(desc) == luid) {
      adapter1_.Swap(tmpAdapter);
      break;
    }
  }
  if (!adapter1_) {
    LOG_ERROR(std::string("Failed to find adapter1_"));
    return false;
  }
  HRB(adapter1_.As(&adapter_));

  UINT createDeviceFlags =
      D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  D3D_FEATURE_LEVEL featureLevels[] = {
      D3D_FEATURE_LEVEL_11_0,
  };
  UINT numFeatureLevels = ARRAYSIZE(featureLevels);

  D3D_FEATURE_LEVEL featureLevel;
  D3D_DRIVER_TYPE d3dDriverType =
      adapter1_ ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE;
  HRB(D3D11CreateDevice(adapter1_.Get(), d3dDriverType, nullptr,
                        createDeviceFlags, featureLevels, numFeatureLevels,
                        D3D11_SDK_VERSION, device_.ReleaseAndGetAddressOf(),
                        &featureLevel, context_.ReleaseAndGetAddressOf()));

  if (featureLevel != D3D_FEATURE_LEVEL_11_0) {
    LOG_ERROR(std::string("Direct3D Feature Level 11 unsupported."));
    return false;
  }
  return true;
}

bool NativeDevice::InitFromDevice(ID3D11Device *device) {
  device_ = device;
  device_->GetImmediateContext(context_.ReleaseAndGetAddressOf());
  ComPtr<IDXGIDevice> dxgiDevice = nullptr;
  HRB(device_.As(&dxgiDevice));
  HRB(dxgiDevice->GetAdapter(adapter_.ReleaseAndGetAddressOf()));
  HRB(adapter_.As(&adapter1_));
  HRB(adapter1_->GetParent(IID_PPV_ARGS(&factory1_)));

  return true;
}

bool NativeDevice::SetMultithreadProtected() {
  ComPtr<ID3D10Multithread> hmt = nullptr;
  HRB(context_.As(&hmt));
  if (!hmt->SetMultithreadProtected(TRUE)) {
    if (!hmt->GetMultithreadProtected()) {
      LOG_ERROR(std::string("Failed to SetMultithreadProtected"));
      return false;
    }
  }
  return true;
}

bool NativeDevice::InitQuery() {
  D3D11_QUERY_DESC queryDesc;
  ZeroMemory(&queryDesc, sizeof(queryDesc));
  queryDesc.Query = D3D11_QUERY_EVENT;
  queryDesc.MiscFlags = 0;
  HRB(device_->CreateQuery(&queryDesc, query_.ReleaseAndGetAddressOf()));
  return true;
}

bool NativeDevice::InitVideoDevice() {
  HRB(device_.As(&video_device_));
  HRB(context_.As(&video_context_));
  HRB(video_context_.As(&video_context1_));
  return true;
}

bool NativeDevice::Nv12ToBgra(int width, int height,
                              ID3D11Texture2D *nv12Texture,
                              ID3D11Texture2D *bgraTexture,
                              int nv12ArrayIndex) {
  if (width != last_nv12_to_bgra_width_ ||
      height != last_nv12_to_bgra_height_ || !SRV_[0] || !SRV_[1] ||
      !vertexShader_ || !pixelShader_ || !inputLayout_ || !vertexBuffer_ ||
      !samplerLinear_) {
    if (!nv12_to_bgra_set_srv(nv12Texture, width, height))
      return false;
    if (!nv12_to_bgra_set_view_port(width, height))
      return false;
    if (!nv12_to_bgra_set_sample())
      return false;
    if (!nv12_to_bgra_set_shader())
      return false;
    if (!nv12_to_bgra_set_vertex_buffer())
      return false;
  }
  last_nv12_to_bgra_width_ = width;
  last_nv12_to_bgra_height_ = height;
  if (!nv12_to_bgra_set_rtv(bgraTexture, width, height))
    return false;

  // Always re-bind our 3D pipeline state on every frame so other passes
  // sharing this ID3D11DeviceContext (e.g., CAS sharpening) cannot leave
  // incompatible shaders, SRVs, or input layouts active.
  nv12_to_bgra_bind_pipeline(width, height);

  D3D11_BOX srcBox;
  srcBox.left = 0;
  srcBox.top = 0;
  srcBox.right = width;
  srcBox.bottom = height;
  srcBox.front = 0;
  srcBox.back = 1;
  context_->CopySubresourceRegion(nv12SrvTexture_.Get(), 0, 0, 0, 0,
                                  nv12Texture, nv12ArrayIndex, &srcBox);
  if (!nv12_to_bgra_draw())
    return false;
  return true;
}

bool NativeDevice::nv12_to_bgra_set_srv(ID3D11Texture2D *nv12Texture, int width,
                                        int height) {
  SRV_[0].Reset();
  SRV_[1].Reset();

  D3D11_TEXTURE2D_DESC texDesc = {};
  nv12Texture->GetDesc(&texDesc);
  texDesc.MipLevels = 1;
  texDesc.ArraySize = 1;
  texDesc.Format = DXGI_FORMAT_NV12;
  texDesc.SampleDesc.Quality = 0;
  texDesc.SampleDesc.Count = 1;
  texDesc.Usage = D3D11_USAGE_DEFAULT;
  texDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
  texDesc.CPUAccessFlags = 0;
  texDesc.MiscFlags = 0;

  texDesc.Width = width;
  texDesc.Height = height;

  HRB(device_->CreateTexture2D(&texDesc, nullptr,
                               nv12SrvTexture_.ReleaseAndGetAddressOf()));

  D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc;
  srvDesc = CD3D11_SHADER_RESOURCE_VIEW_DESC(nv12SrvTexture_.Get(),
                                             D3D11_SRV_DIMENSION_TEXTURE2D,
                                             DXGI_FORMAT_R8_UNORM);
  HRB(device_->CreateShaderResourceView(nv12SrvTexture_.Get(), &srvDesc,
                                        SRV_[0].ReleaseAndGetAddressOf()));

  srvDesc = CD3D11_SHADER_RESOURCE_VIEW_DESC(nv12SrvTexture_.Get(),
                                             D3D11_SRV_DIMENSION_TEXTURE2D,
                                             DXGI_FORMAT_R8G8_UNORM);
  HRB(device_->CreateShaderResourceView(nv12SrvTexture_.Get(), &srvDesc,
                                        SRV_[1].ReleaseAndGetAddressOf()));

  // set SRV
  std::array<ID3D11ShaderResourceView *, 2> const textureViews = {
      SRV_[0].Get(), SRV_[1].Get()};
  context_->PSSetShaderResources(0, static_cast<UINT>(textureViews.size()),
                                 textureViews.data());
  return true;
}

bool NativeDevice::nv12_to_bgra_set_rtv(ID3D11Texture2D *bgraTexture, int width,
                                        int height) {
  RTV_.Reset();

  D3D11_RENDER_TARGET_VIEW_DESC rtDesc;
  rtDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  rtDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
  rtDesc.Texture2D.MipSlice = 0;
  HRB(device_->CreateRenderTargetView(bgraTexture, &rtDesc,
                                      RTV_.ReleaseAndGetAddressOf()));

  const float clearColor[4] = {0.0f, 0.0f, 0.0f, 0.0f}; // clear as black
  context_->ClearRenderTargetView(RTV_.Get(), clearColor);
  context_->OMSetRenderTargets(1, RTV_.GetAddressOf(), NULL);

  return true;
}

bool NativeDevice::nv12_to_bgra_set_view_port(int width, int height) {

  D3D11_VIEWPORT vp;
  vp.Width = (FLOAT)(width);
  vp.Height = (FLOAT)(height);
  vp.MinDepth = 0.0f;
  vp.MaxDepth = 1.0f;
  vp.TopLeftX = 0;
  vp.TopLeftY = 0;
  context_->RSSetViewports(1, &vp);

  return true;
}

bool NativeDevice::nv12_to_bgra_set_sample() {
  samplerLinear_.Reset();

  D3D11_SAMPLER_DESC sampleDesc = CD3D11_SAMPLER_DESC(CD3D11_DEFAULT());
  HRB(device_->CreateSamplerState(&sampleDesc,
                                  samplerLinear_.ReleaseAndGetAddressOf()));
  context_->PSSetSamplers(0, 1, samplerLinear_.GetAddressOf());
  return true;
}

bool NativeDevice::nv12_to_bgra_set_shader() {
  vertexShader_.Reset();
  pixelShader_.Reset();
  inputLayout_.Reset();

// https://gist.github.com/RomiTT/9c05d36fe339b899793a3252297a5624
#include "pixel_shader_601.h"
#include "vertex_shader.h"
  HRB(device_->CreateVertexShader(g_VS, ARRAYSIZE(g_VS), nullptr,
                                  vertexShader_.ReleaseAndGetAddressOf()));
  HRB(device_->CreatePixelShader(g_PS, ARRAYSIZE(g_PS), nullptr,
                                 pixelShader_.ReleaseAndGetAddressOf()));

  // set InputLayout
  constexpr std::array<D3D11_INPUT_ELEMENT_DESC, 2> Layout = {{
      {"POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0,
       D3D11_INPUT_PER_VERTEX_DATA, 0},
      {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 12,
       D3D11_INPUT_PER_VERTEX_DATA, 0},
  }};
  HRB(device_->CreateInputLayout(Layout.data(),
                                 static_cast<UINT>(Layout.size()), g_VS,
                                 ARRAYSIZE(g_VS),
                                 inputLayout_.ReleaseAndGetAddressOf()));
  context_->IASetInputLayout(inputLayout_.Get());

  context_->VSSetShader(vertexShader_.Get(), NULL, 0);
  context_->PSSetShader(pixelShader_.Get(), NULL, 0);

  return true;
}

bool NativeDevice::nv12_to_bgra_set_vertex_buffer() {
  vertexBuffer_.Reset();
  UINT Stride = sizeof(VERTEX);
  UINT Offset = 0;
  FLOAT blendFactor[4] = {0.f, 0.f, 0.f, 0.f};
  context_->OMSetBlendState(nullptr, blendFactor, 0xffffffff);
  context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  // set VertexBuffers
  VERTEX Vertices[NUMVERTICES] = {
      {XMFLOAT3(-1.0f, -1.0f, 0), XMFLOAT2(0.0f, 1.0f)},
      {XMFLOAT3(-1.0f, 1.0f, 0), XMFLOAT2(0.0f, 0.0f)},
      {XMFLOAT3(1.0f, -1.0f, 0), XMFLOAT2(1.0f, 1.0f)},
      {XMFLOAT3(1.0f, -1.0f, 0), XMFLOAT2(1.0f, 1.0f)},
      {XMFLOAT3(-1.0f, 1.0f, 0), XMFLOAT2(0.0f, 0.0f)},
      {XMFLOAT3(1.0f, 1.0f, 0), XMFLOAT2(1.0f, 0.0f)},
  };
  D3D11_BUFFER_DESC BufferDesc;
  RtlZeroMemory(&BufferDesc, sizeof(BufferDesc));
  BufferDesc.Usage = D3D11_USAGE_DEFAULT;
  BufferDesc.ByteWidth = sizeof(VERTEX) * NUMVERTICES;
  BufferDesc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
  BufferDesc.CPUAccessFlags = 0;
  D3D11_SUBRESOURCE_DATA InitData;
  RtlZeroMemory(&InitData, sizeof(InitData));
  InitData.pSysMem = Vertices;
  // Create vertex buffer
  HRB(device_->CreateBuffer(&BufferDesc, &InitData,
                            vertexBuffer_.ReleaseAndGetAddressOf()));
  context_->IASetVertexBuffers(0, 1, vertexBuffer_.GetAddressOf(), &Stride,
                               &Offset);

  return true;
}

void NativeDevice::nv12_to_bgra_bind_pipeline(int width, int height) {
  std::array<ID3D11ShaderResourceView *, 2> const textureViews = {
      SRV_[0].Get(), SRV_[1].Get()};
  context_->PSSetShaderResources(0, static_cast<UINT>(textureViews.size()),
                                 textureViews.data());
  context_->PSSetSamplers(0, 1, samplerLinear_.GetAddressOf());

  D3D11_VIEWPORT vp;
  vp.Width = static_cast<FLOAT>(width);
  vp.Height = static_cast<FLOAT>(height);
  vp.MinDepth = 0.0f;
  vp.MaxDepth = 1.0f;
  vp.TopLeftX = 0.0f;
  vp.TopLeftY = 0.0f;
  context_->RSSetState(nullptr);
  context_->RSSetViewports(1, &vp);

  context_->IASetInputLayout(inputLayout_.Get());
  context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  UINT stride = sizeof(VERTEX);
  UINT offset = 0;
  context_->IASetVertexBuffers(0, 1, vertexBuffer_.GetAddressOf(), &stride,
                               &offset);

  context_->VSSetShader(vertexShader_.Get(), nullptr, 0);
  context_->PSSetShader(pixelShader_.Get(), nullptr, 0);

  FLOAT blendFactor[4] = {0.f, 0.f, 0.f, 0.f};
  context_->OMSetBlendState(nullptr, blendFactor, 0xffffffff);
  context_->OMSetDepthStencilState(nullptr, 0);
}

bool NativeDevice::nv12_to_bgra_draw() {
  context_->Draw(NUMVERTICES, 0);
  ID3D11RenderTargetView *nullRtv = nullptr;
  context_->OMSetRenderTargets(1, &nullRtv, nullptr);
  context_->Flush();
  return true;
}

bool NativeDevice::EnsureTexture(int width, int height) {
  D3D11_TEXTURE2D_DESC desc;
  ZeroMemory(&desc, sizeof(desc));
  if (texture_[0]) {
    texture_[0]->GetDesc(&desc);
    if ((int)desc.Width == width && (int)desc.Height == height &&
        desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM &&
        desc.MiscFlags == D3D11_RESOURCE_MISC_SHARED &&
        desc.Usage == D3D11_USAGE_DEFAULT) {
      return true;
    }
  }
  desc.Width = width;
  desc.Height = height;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.SampleDesc.Quality = 0;
  desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
  desc.CPUAccessFlags = 0;

  for (int i = 0; i < texture_.size(); i++) {
    HRB(device_->CreateTexture2D(&desc, nullptr,
                                 texture_[i].ReleaseAndGetAddressOf()));
  }

  return true;
}

bool NativeDevice::SetTexture(ID3D11Texture2D *texture) {
  texture_[index_].Reset();
  texture_[index_] = texture;
  return true;
}

HANDLE NativeDevice::GetSharedHandle() {
  ComPtr<IDXGIResource> resource = nullptr;
  HRP(texture_[index_].As(&resource));
  HANDLE sharedHandle = nullptr;
  HRP(resource->GetSharedHandle(&sharedHandle));
  return sharedHandle;
}

ID3D11Texture2D *NativeDevice::GetCurrentTexture() {
  return texture_[index_].Get();
}

int NativeDevice::next() {
  index_++;
  index_ = index_ % count_;
  return index_;
}

void NativeDevice::EndQuery() { context_->End(query_.Get()); }

bool NativeDevice::Query() {
  constexpr int SPIN_ATTEMPTS = 100;
  constexpr int SLEEP_INTERVAL_MS = 1;
  constexpr int MAX_QUERY_ATTEMPTS =
      SPIN_ATTEMPTS + DECODE_TIMEOUT_MS / SLEEP_INTERVAL_MS;
  const auto start = util::now();
  int attempts = 0;
  // The timeout bounds polling, not a GetData call blocked inside the driver.
  while (true) {
    BOOL bResult = FALSE;
    HRESULT hr = context_->GetData(query_.Get(), &bResult, sizeof(BOOL), 0);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("GetData failed, hr = ") + std::to_string(hr));
      return false;
    }
    if (hr == S_OK && bResult == TRUE)
      return true;
    if (util::elapsed_ms(start) >= DECODE_TIMEOUT_MS ||
        attempts >= MAX_QUERY_ATTEMPTS)
      break;
    attempts++;
    // Keep the existing short spin for queries that complete promptly.
    if (attempts > SPIN_ATTEMPTS)
      Sleep(SLEEP_INTERVAL_MS);
  }
  LOG_ERROR("GPU query timed out");
  return false;
}

bool NativeDevice::ConvertScRgbFp16ToP010(ID3D11Texture2D *fp16In,
                                          ID3D11Texture2D *p010Out, int width,
                                          int height) {
  D3D11_TEXTURE2D_DESC outDesc = {};
  p010Out->GetDesc(&outDesc);
  if (outDesc.Format != DXGI_FORMAT_P010 ||
      (outDesc.BindFlags & D3D11_BIND_RENDER_TARGET) == 0) {
    return false;
  }

  if (!hdrPq10Vs_ || !hdrP010YPs_ || !hdrP010UvPs_) {
    using PfnD3DCompile = HRESULT(WINAPI *)(
        LPCVOID, SIZE_T, LPCSTR, const D3D_SHADER_MACRO *, ID3DInclude *,
        LPCSTR, LPCSTR, UINT, UINT, ID3DBlob **, ID3DBlob **);
    static PfnD3DCompile pD3DCompile = []() -> PfnD3DCompile {
      HMODULE mod = LoadLibraryA("d3dcompiler_47.dll");
      if (!mod)
        mod = LoadLibraryA("d3dcompiler_43.dll");
      if (!mod)
        return nullptr;
      return reinterpret_cast<PfnD3DCompile>(GetProcAddress(mod, "D3DCompile"));
    }();
    if (!pD3DCompile) {
      LOG_ERROR("Failed to load d3dcompiler_47.dll for HDR10 FP16->P010 pass");
      return false;
    }

    static const char *kVsSrc = R"(
      struct VSOut { float4 pos : SV_Position; };
      VSOut main(uint id : SV_VertexID) {
        VSOut o;
        float2 uv = float2((id << 1) & 2, id & 2);
        o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
        return o;
      }
    )";

    static const char *kYPsSrc = R"(
      Texture2D<float4> srcTex : register(t0);
      static const float3x3 REC709_TO_REC2020 = {
        0.6274039, 0.3292830, 0.0433131,
        0.0690973, 0.9195404, 0.0113623,
        0.0163914, 0.0880133, 0.8955953
      };
      float3 LinearToPQ(float3 L) {
        const float m1 = 0.1593017578125;
        const float m2 = 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float3 Lm1 = pow(max(L, 0.0), m1);
        return pow((c1 + c2 * Lm1) / (1.0 + c3 * Lm1), m2);
      }
      float4 main(float4 pos : SV_Position) : SV_Target {
        float3 rgb709 = srcTex.Load(int3(int2(pos.xy), 0)).rgb;
        float3 rgb2020 = max(mul(REC709_TO_REC2020, rgb709), 0.0);
        float3 pq = LinearToPQ(clamp(rgb2020 * (80.0 / 10000.0), 0.0, 1.0));
        float y = dot(pq, float3(0.2627, 0.6780, 0.0593));
        float y16 = round(clamp(64.0 + 876.0 * y, 64.0, 940.0)) * (64.0 / 65535.0);
        return float4(y16, 0.0, 0.0, 1.0);
      }
    )";

    static const char *kUvPsSrc = R"(
      Texture2D<float4> srcTex : register(t0);
      static const float3x3 REC709_TO_REC2020 = {
        0.6274039, 0.3292830, 0.0433131,
        0.0690973, 0.9195404, 0.0113623,
        0.0163914, 0.0880133, 0.8955953
      };
      float3 LinearToPQ(float3 L) {
        const float m1 = 0.1593017578125;
        const float m2 = 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float3 Lm1 = pow(max(L, 0.0), m1);
        return pow((c1 + c2 * Lm1) / (1.0 + c3 * Lm1), m2);
      }
      float3 SampleLinear709(int2 coord, int2 maxCoord) {
        int2 c = clamp(coord, int2(0, 0), maxCoord);
        return srcTex.Load(int3(c, 0)).rgb;
      }
      float4 main(float4 pos : SV_Position) : SV_Target {
        uint texW = 0, texH = 0;
        srcTex.GetDimensions(texW, texH);
        int2 maxCoord = int2(max((int)texW - 1, 0), max((int)texH - 1, 0));
        int2 base = int2(pos.xy) * 2;
        float3 row0 = 0.25 * SampleLinear709(base + int2(-1, 0), maxCoord) +
                      0.50 * SampleLinear709(base, maxCoord) +
                      0.25 * SampleLinear709(base + int2(1, 0), maxCoord);
        float3 row1 = 0.25 * SampleLinear709(base + int2(-1, 1), maxCoord) +
                      0.50 * SampleLinear709(base + int2(0, 1), maxCoord) +
                      0.25 * SampleLinear709(base + int2(1, 1), maxCoord);
        float3 rgb709 = 0.5 * (row0 + row1);
        float3 rgb2020 = max(mul(REC709_TO_REC2020, rgb709), 0.0);
        float3 pq = LinearToPQ(clamp(rgb2020 * (80.0 / 10000.0), 0.0, 1.0));
        float y = dot(pq, float3(0.2627, 0.6780, 0.0593));
        float cb = (pq.b - y) / 1.8814;
        float cr = (pq.r - y) / 1.4746;
        float cb16 = round(clamp(512.0 + 896.0 * cb, 64.0, 960.0)) * (64.0 / 65535.0);
        float cr16 = round(clamp(512.0 + 896.0 * cr, 64.0, 960.0)) * (64.0 / 65535.0);
        return float4(cb16, cr16, 0.0, 1.0);
      }
    )";

    ComPtr<ID3DBlob> vsBlob, yBlob, uvBlob, errBlob;
    if (!hdrPq10Vs_) {
      HRESULT hr = pD3DCompile(kVsSrc, strlen(kVsSrc), nullptr, nullptr, nullptr,
                               "main", "vs_5_0", 0, 0,
                               vsBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !vsBlob) {
        LOG_ERROR(std::string("HDR10 FP16->P010 VS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreateVertexShader(vsBlob->GetBufferPointer(),
                                      vsBlob->GetBufferSize(), nullptr,
                                      hdrPq10Vs_.ReleaseAndGetAddressOf()));
    }
    if (!hdrP010YPs_) {
      HRESULT hr = pD3DCompile(kYPsSrc, strlen(kYPsSrc), nullptr, nullptr,
                               nullptr, "main", "ps_5_0", 0, 0,
                               yBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !yBlob) {
        LOG_ERROR(std::string("HDR10 FP16->P010 Y PS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreatePixelShader(yBlob->GetBufferPointer(),
                                     yBlob->GetBufferSize(), nullptr,
                                     hdrP010YPs_.ReleaseAndGetAddressOf()));
    }
    if (!hdrP010UvPs_) {
      HRESULT hr = pD3DCompile(kUvPsSrc, strlen(kUvPsSrc), nullptr, nullptr,
                               nullptr, "main", "ps_5_0", 0, 0,
                               uvBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !uvBlob) {
        LOG_ERROR(std::string("HDR10 FP16->P010 UV PS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreatePixelShader(uvBlob->GetBufferPointer(),
                                     uvBlob->GetBufferSize(), nullptr,
                                     hdrP010UvPs_.ReleaseAndGetAddressOf()));
    }
  }

  // Zero-copy direct SRV when fp16In already supports SHADER_RESOURCE (standard
  // for DXGI Desktop Duplication textures), avoiding a 64 MB/frame 4K FP16 copy.
  // Release directSrv before returning so DXGI frame refs are never held.
  D3D11_TEXTURE2D_DESC inDesc = {};
  fp16In->GetDesc(&inDesc);
  ComPtr<ID3D11ShaderResourceView> directSrv;
  ID3D11ShaderResourceView *srv = nullptr;
  if ((inDesc.BindFlags & D3D11_BIND_SHADER_RESOURCE) != 0) {
    D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {};
    srvDesc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
    srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    srvDesc.Texture2D.MipLevels = 1;
    if (SUCCEEDED(device_->CreateShaderResourceView(
            fp16In, &srvDesc, directSrv.ReleaseAndGetAddressOf()))) {
      srv = directSrv.Get();
    }
  }
  if (!srv) {
    if (hdrPq10Width_ != width || hdrPq10Height_ != height ||
        !hdrFp16SrvTexture_ || !hdrFp16Srv_) {
      hdrFp16Srv_.Reset();
      hdrFp16SrvTexture_.Reset();
      hdrPq10Rtv_.Reset();
      hdrPq10Texture_.Reset();

      D3D11_TEXTURE2D_DESC srvTexDesc = {};
      srvTexDesc.Width = width;
      srvTexDesc.Height = height;
      srvTexDesc.MipLevels = 1;
      srvTexDesc.ArraySize = 1;
      srvTexDesc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
      srvTexDesc.SampleDesc.Count = 1;
      srvTexDesc.Usage = D3D11_USAGE_DEFAULT;
      srvTexDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      HRB(device_->CreateTexture2D(&srvTexDesc, nullptr,
                                   hdrFp16SrvTexture_.ReleaseAndGetAddressOf()));

      D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {};
      srvDesc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
      srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      srvDesc.Texture2D.MipLevels = 1;
      HRB(device_->CreateShaderResourceView(hdrFp16SrvTexture_.Get(), &srvDesc,
                                            hdrFp16Srv_.ReleaseAndGetAddressOf()));

      hdrPq10Width_ = width;
      hdrPq10Height_ = height;
    }
    D3D11_BOX srcBox = {0, 0, 0, static_cast<UINT>(width),
                        static_cast<UINT>(height), 1};
    context_->CopySubresourceRegion(hdrFp16SrvTexture_.Get(), 0, 0, 0, 0,
                                    fp16In, 0, &srcBox);
    srv = hdrFp16Srv_.Get();
  }

  // Cache Y/UV RTVs on persistent P010 output texture to avoid per-frame COM churn.
  if (!hdrP010YRtv_ || !hdrP010UvRtv_ || hdrP010RtvTarget_ != p010Out) {
    hdrP010YRtv_.Reset();
    hdrP010UvRtv_.Reset();
    hdrP010RtvTarget_ = nullptr;

    D3D11_RENDER_TARGET_VIEW_DESC yRtvDesc = {};
    yRtvDesc.Format = DXGI_FORMAT_R16_UNORM;
    D3D11_RENDER_TARGET_VIEW_DESC uvRtvDesc = {};
    uvRtvDesc.Format = DXGI_FORMAT_R16G16_UNORM;
    if (outDesc.ArraySize > 1) {
      yRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2DARRAY;
      yRtvDesc.Texture2DArray.MipSlice = 0;
      yRtvDesc.Texture2DArray.FirstArraySlice = 0;
      yRtvDesc.Texture2DArray.ArraySize = 1;
      uvRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2DARRAY;
      uvRtvDesc.Texture2DArray.MipSlice = 0;
      uvRtvDesc.Texture2DArray.FirstArraySlice = 0;
      uvRtvDesc.Texture2DArray.ArraySize = 1;
    } else {
      yRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
      yRtvDesc.Texture2D.MipSlice = 0;
      uvRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
      uvRtvDesc.Texture2D.MipSlice = 0;
    }

    if (FAILED(device_->CreateRenderTargetView(
            p010Out, &yRtvDesc, hdrP010YRtv_.ReleaseAndGetAddressOf())) ||
        FAILED(device_->CreateRenderTargetView(
            p010Out, &uvRtvDesc, hdrP010UvRtv_.ReleaseAndGetAddressOf()))) {
      hdrP010YRtv_.Reset();
      hdrP010UvRtv_.Reset();
      return false;
    }
    hdrP010RtvTarget_ = p010Out;
  }

  FLOAT blendFactor[4] = {0.f, 0.f, 0.f, 0.f};

  context_->OMSetBlendState(nullptr, blendFactor, 0xffffffff);
  context_->OMSetDepthStencilState(nullptr, 0);
  context_->RSSetState(nullptr);
  context_->IASetInputLayout(nullptr);
  context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  context_->VSSetShader(hdrPq10Vs_.Get(), nullptr, 0);
  context_->PSSetShaderResources(0, 1, &srv);

  // Pass 1: Y plane (R16_UNORM, width x height)
  D3D11_VIEWPORT vpY = {};
  vpY.Width = static_cast<FLOAT>(width);
  vpY.Height = static_cast<FLOAT>(height);
  vpY.MinDepth = 0.0f;
  vpY.MaxDepth = 1.0f;
  ID3D11RenderTargetView *yRtvRaw = hdrP010YRtv_.Get();
  context_->RSSetViewports(1, &vpY);
  context_->OMSetRenderTargets(1, &yRtvRaw, nullptr);
  context_->PSSetShader(hdrP010YPs_.Get(), nullptr, 0);
  context_->Draw(3, 0);

  // Pass 2: UV plane (R16G16_UNORM, width/2 x height/2)
  D3D11_VIEWPORT vpUv = {};
  vpUv.Width = static_cast<FLOAT>((width + 1) / 2);
  vpUv.Height = static_cast<FLOAT>((height + 1) / 2);
  vpUv.MinDepth = 0.0f;
  vpUv.MaxDepth = 1.0f;
  ID3D11RenderTargetView *uvRtvRaw = hdrP010UvRtv_.Get();
  context_->RSSetViewports(1, &vpUv);
  context_->OMSetRenderTargets(1, &uvRtvRaw, nullptr);
  context_->PSSetShader(hdrP010UvPs_.Get(), nullptr, 0);
  context_->Draw(3, 0);

  ID3D11ShaderResourceView *nullSrv = nullptr;
  ID3D11RenderTargetView *nullRtv = nullptr;
  context_->PSSetShaderResources(0, 1, &nullSrv);
  context_->OMSetRenderTargets(1, &nullRtv, nullptr);
  return true;
}

bool NativeDevice::ConvertScRgbFp16ToPq10(ID3D11Texture2D *fp16In,
                                          ID3D11Texture2D *pq10Out, int width,
                                          int height, int outArraySlice) {
  if (!hdrPq10Vs_ || !hdrPq10Ps_) {
    using PfnD3DCompile = HRESULT(WINAPI *)(
        LPCVOID, SIZE_T, LPCSTR, const D3D_SHADER_MACRO *, ID3DInclude *,
        LPCSTR, LPCSTR, UINT, UINT, ID3DBlob **, ID3DBlob **);
    static PfnD3DCompile pD3DCompile = []() -> PfnD3DCompile {
      HMODULE mod = LoadLibraryA("d3dcompiler_47.dll");
      if (!mod)
        mod = LoadLibraryA("d3dcompiler_43.dll");
      if (!mod)
        return nullptr;
      return reinterpret_cast<PfnD3DCompile>(GetProcAddress(mod, "D3DCompile"));
    }();
    if (!pD3DCompile) {
      LOG_ERROR("Failed to load d3dcompiler_47.dll for HDR10 FP16->PQ10 pass");
      return false;
    }

    static const char *kVsSrc = R"(
      struct VSOut { float4 pos : SV_Position; };
      VSOut main(uint id : SV_VertexID) {
        VSOut o;
        float2 uv = float2((id << 1) & 2, id & 2);
        o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
        return o;
      }
    )";

    static const char *kPsSrc = R"(
      Texture2D<float4> srcTex : register(t0);
      static const float3x3 REC709_TO_REC2020 = {
        0.6274039, 0.3292830, 0.0433131,
        0.0690973, 0.9195404, 0.0113623,
        0.0163914, 0.0880133, 0.8955953
      };
      float3 LinearToPQ(float3 L) {
        const float m1 = 0.1593017578125;
        const float m2 = 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float3 Lm1 = pow(max(L, 0.0), m1);
        return pow((c1 + c2 * Lm1) / (1.0 + c3 * Lm1), m2);
      }
      float4 main(float4 pos : SV_Position) : SV_Target {
        float3 rgb709 = srcTex.Load(int3(int2(pos.xy), 0)).rgb;
        float3 rgb2020 = max(mul(REC709_TO_REC2020, rgb709), 0.0);
        float3 norm = clamp(rgb2020 * (80.0 / 10000.0), 0.0, 1.0);
        return float4(LinearToPQ(norm), 1.0);
      }
    )";

    ComPtr<ID3DBlob> vsBlob, psBlob, errBlob;
    if (!hdrPq10Vs_) {
      HRESULT hr = pD3DCompile(kVsSrc, strlen(kVsSrc), nullptr, nullptr,
                               nullptr, "main", "vs_5_0", 0, 0,
                               vsBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !vsBlob) {
        LOG_ERROR(std::string("HDR10 FP16->PQ10 VS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreateVertexShader(vsBlob->GetBufferPointer(),
                                      vsBlob->GetBufferSize(), nullptr,
                                      hdrPq10Vs_.ReleaseAndGetAddressOf()));
    }
    if (!hdrPq10Ps_) {
      HRESULT hr = pD3DCompile(kPsSrc, strlen(kPsSrc), nullptr, nullptr,
                               nullptr, "main", "ps_5_0", 0, 0,
                               psBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !psBlob) {
        LOG_ERROR(std::string("HDR10 FP16->PQ10 PS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreatePixelShader(psBlob->GetBufferPointer(),
                                     psBlob->GetBufferSize(), nullptr,
                                     hdrPq10Ps_.ReleaseAndGetAddressOf()));
    }
  }

  if (hdrPq10Width_ != width || hdrPq10Height_ != height) {
    hdrFp16Srv_.Reset();
    hdrFp16SrvTexture_.Reset();
    hdrPq10Rtv_.Reset();
    hdrPq10Texture_.Reset();
    hdrPq10DirectRtv_.Reset();
    hdrPq10DirectRtvTarget_ = nullptr;
    hdrPq10DirectRtvSlice_ = 0;
    hdrPq10Width_ = width;
    hdrPq10Height_ = height;
  }

  // Zero-copy direct SRV when fp16In supports SHADER_RESOURCE (standard for
  // DXGI Desktop Duplication textures), avoiding a 64+ MB/frame 4K FP16 copy.
  D3D11_TEXTURE2D_DESC inDesc = {};
  fp16In->GetDesc(&inDesc);
  ComPtr<ID3D11ShaderResourceView> directSrv;
  ID3D11ShaderResourceView *srv = nullptr;
  if ((inDesc.BindFlags & D3D11_BIND_SHADER_RESOURCE) != 0) {
    D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {};
    srvDesc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
    srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    srvDesc.Texture2D.MipLevels = 1;
    if (SUCCEEDED(device_->CreateShaderResourceView(
            fp16In, &srvDesc, directSrv.ReleaseAndGetAddressOf()))) {
      srv = directSrv.Get();
    }
  }
  if (!srv) {
    if (!hdrFp16SrvTexture_ || !hdrFp16Srv_) {
      hdrFp16Srv_.Reset();
      hdrFp16SrvTexture_.Reset();
      D3D11_TEXTURE2D_DESC srvTexDesc = {};
      srvTexDesc.Width = width;
      srvTexDesc.Height = height;
      srvTexDesc.MipLevels = 1;
      srvTexDesc.ArraySize = 1;
      srvTexDesc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
      srvTexDesc.SampleDesc.Count = 1;
      srvTexDesc.Usage = D3D11_USAGE_DEFAULT;
      srvTexDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      HRB(device_->CreateTexture2D(&srvTexDesc, nullptr,
                                   hdrFp16SrvTexture_.ReleaseAndGetAddressOf()));

      D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {};
      srvDesc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
      srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      srvDesc.Texture2D.MipLevels = 1;
      HRB(device_->CreateShaderResourceView(hdrFp16SrvTexture_.Get(), &srvDesc,
                                            hdrFp16Srv_.ReleaseAndGetAddressOf()));
    }
    D3D11_BOX srcBox = {0, 0, 0, static_cast<UINT>(width),
                        static_cast<UINT>(height), 1};
    context_->CopySubresourceRegion(hdrFp16SrvTexture_.Get(), 0, 0, 0, 0,
                                    fp16In, 0, &srcBox);
    srv = hdrFp16Srv_.Get();
  }

  // Zero-copy direct RTV when pq10Out is a renderable R10G10B10A2_UNORM target
  // (e.g. NVENC ABGR10 input texture), eliminating the 36+ MB/frame 4K output copy.
  ID3D11RenderTargetView *rtv = nullptr;
  bool renderedToFallback = false;
  UINT rtArraySlice = static_cast<UINT>(outArraySlice >= 0 ? outArraySlice : 0);
  if (pq10Out != nullptr) {
    D3D11_TEXTURE2D_DESC outDesc = {};
    pq10Out->GetDesc(&outDesc);
    if (outDesc.Format == DXGI_FORMAT_R10G10B10A2_UNORM &&
        (outDesc.BindFlags & D3D11_BIND_RENDER_TARGET) != 0) {
      if (!hdrPq10DirectRtv_ || hdrPq10DirectRtvTarget_ != pq10Out ||
          hdrPq10DirectRtvSlice_ != rtArraySlice) {
        hdrPq10DirectRtv_.Reset();
        hdrPq10DirectRtvTarget_ = nullptr;
        hdrPq10DirectRtvSlice_ = 0;

        D3D11_RENDER_TARGET_VIEW_DESC rtvDesc = {};
        rtvDesc.Format = DXGI_FORMAT_R10G10B10A2_UNORM;
        if (outDesc.ArraySize > 1) {
          rtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2DARRAY;
          rtvDesc.Texture2DArray.MipSlice = 0;
          rtvDesc.Texture2DArray.FirstArraySlice = rtArraySlice;
          rtvDesc.Texture2DArray.ArraySize = 1;
        } else {
          rtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
          rtvDesc.Texture2D.MipSlice = 0;
        }
        if (SUCCEEDED(device_->CreateRenderTargetView(
                pq10Out, &rtvDesc, hdrPq10DirectRtv_.ReleaseAndGetAddressOf()))) {
          hdrPq10DirectRtvTarget_ = pq10Out;
          hdrPq10DirectRtvSlice_ = rtArraySlice;
        }
      }
      rtv = hdrPq10DirectRtv_.Get();
    }
  }
  if (!rtv) {
    renderedToFallback = true;
    if (!hdrPq10Texture_ || !hdrPq10Rtv_) {
      hdrPq10Rtv_.Reset();
      hdrPq10Texture_.Reset();
      D3D11_TEXTURE2D_DESC pqDesc = {};
      pqDesc.Width = width;
      pqDesc.Height = height;
      pqDesc.MipLevels = 1;
      pqDesc.ArraySize = 1;
      pqDesc.Format = DXGI_FORMAT_R10G10B10A2_UNORM;
      pqDesc.SampleDesc.Count = 1;
      pqDesc.Usage = D3D11_USAGE_DEFAULT;
      pqDesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
      HRB(device_->CreateTexture2D(&pqDesc, nullptr,
                                   hdrPq10Texture_.ReleaseAndGetAddressOf()));

      D3D11_RENDER_TARGET_VIEW_DESC rtvDesc = {};
      rtvDesc.Format = DXGI_FORMAT_R10G10B10A2_UNORM;
      rtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
      rtvDesc.Texture2D.MipSlice = 0;
      HRB(device_->CreateRenderTargetView(hdrPq10Texture_.Get(), &rtvDesc,
                                          hdrPq10Rtv_.ReleaseAndGetAddressOf()));
    }
    rtv = hdrPq10Rtv_.Get();
  }

  D3D11_VIEWPORT vp = {};
  vp.Width = static_cast<FLOAT>(width);
  vp.Height = static_cast<FLOAT>(height);
  vp.MinDepth = 0.0f;
  vp.MaxDepth = 1.0f;
  FLOAT blendFactor[4] = {0.f, 0.f, 0.f, 0.f};

  context_->OMSetRenderTargets(1, &rtv, nullptr);
  context_->OMSetBlendState(nullptr, blendFactor, 0xffffffff);
  context_->OMSetDepthStencilState(nullptr, 0);
  context_->RSSetState(nullptr);
  context_->RSSetViewports(1, &vp);
  context_->IASetInputLayout(nullptr);
  context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  context_->VSSetShader(hdrPq10Vs_.Get(), nullptr, 0);
  context_->PSSetShader(hdrPq10Ps_.Get(), nullptr, 0);
  context_->PSSetShaderResources(0, 1, &srv);
  context_->Draw(3, 0);

  ID3D11ShaderResourceView *nullSrv = nullptr;
  ID3D11RenderTargetView *nullRtv = nullptr;
  context_->PSSetShaderResources(0, 1, &nullSrv);
  context_->OMSetRenderTargets(1, &nullRtv, nullptr);

  if (pq10Out != nullptr && renderedToFallback) {
    D3D11_BOX box = {0, 0, 0, static_cast<UINT>(width),
                     static_cast<UINT>(height), 1};
    context_->CopySubresourceRegion(pq10Out, rtArraySlice, 0, 0, 0,
                                    hdrPq10Texture_.Get(), 0, &box);
  }
  return true;
}

bool NativeDevice::ConvertBgra8ToP010(ID3D11Texture2D *bgraIn,
                                      ID3D11Texture2D *p010Out, int width,
                                      int height, DXGI_FORMAT inFormat,
                                      int outArraySlice) {
  D3D11_TEXTURE2D_DESC outDesc = {};
  p010Out->GetDesc(&outDesc);
  if (outDesc.Format != DXGI_FORMAT_P010) {
    return false;
  }

  if (!hdrPq10Vs_ || !sdrP010YPs_ || !sdrP010UvPs_) {
    using PfnD3DCompile = HRESULT(WINAPI *)(
        LPCVOID, SIZE_T, LPCSTR, const D3D_SHADER_MACRO *, ID3DInclude *,
        LPCSTR, LPCSTR, UINT, UINT, ID3DBlob **, ID3DBlob **);
    static PfnD3DCompile pD3DCompile = []() -> PfnD3DCompile {
      HMODULE mod = LoadLibraryA("d3dcompiler_47.dll");
      if (!mod)
        mod = LoadLibraryA("d3dcompiler_43.dll");
      if (!mod)
        return nullptr;
      return reinterpret_cast<PfnD3DCompile>(GetProcAddress(mod, "D3DCompile"));
    }();
    if (!pD3DCompile) {
      LOG_ERROR("Failed to load d3dcompiler_47.dll for SDR BGRA8->P010 pass");
      return false;
    }

    static const char *kVsSrc = R"(
      struct VSOut { float4 pos : SV_Position; };
      VSOut main(uint id : SV_VertexID) {
        VSOut o;
        float2 uv = float2((id << 1) & 2, id & 2);
        o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
        return o;
      }
    )";

    // Exact BT.709 Studio Range 10-bit P010 (Y in [64, 940], rounded and shifted << 6 into UNORM16).
    static const char *kSdrYPsSrc = R"(
      Texture2D<float4> srcTex : register(t0);
      float4 main(float4 pos : SV_Position) : SV_Target {
        float3 rgb = saturate(srcTex.Load(int3(int2(pos.xy), 0)).rgb);
        float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float y16 = round(clamp(64.0 + 876.0 * y, 64.0, 940.0)) * (64.0 / 65535.0);
        return float4(y16, 0.0, 0.0, 1.0);
      }
    )";

    // Exact BT.709 Studio Range 10-bit P010 (Cb/Cr in [64, 960], LEFT-sited 6-tap filter, rounded and shifted << 6 into UNORM16).
    static const char *kSdrUvPsSrc = R"(
      Texture2D<float4> srcTex : register(t0);
      float3 SampleRgb(int2 coord, int2 maxCoord) {
        int2 c = clamp(coord, int2(0, 0), maxCoord);
        return saturate(srcTex.Load(int3(c, 0)).rgb);
      }
      float4 main(float4 pos : SV_Position) : SV_Target {
        uint texW = 0, texH = 0;
        srcTex.GetDimensions(texW, texH);
        int2 maxCoord = int2(max((int)texW - 1, 0), max((int)texH - 1, 0));
        int2 base = int2(pos.xy) * 2;
        float3 row0 = 0.25 * SampleRgb(base + int2(-1, 0), maxCoord) +
                      0.50 * SampleRgb(base, maxCoord) +
                      0.25 * SampleRgb(base + int2(1, 0), maxCoord);
        float3 row1 = 0.25 * SampleRgb(base + int2(-1, 1), maxCoord) +
                      0.50 * SampleRgb(base + int2(0, 1), maxCoord) +
                      0.25 * SampleRgb(base + int2(1, 1), maxCoord);
        float3 rgb = 0.5 * (row0 + row1);
        float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float cb = (rgb.b - y) / 1.8556;
        float cr = (rgb.r - y) / 1.5748;
        float cb16 = round(clamp(512.0 + 896.0 * cb, 64.0, 960.0)) * (64.0 / 65535.0);
        float cr16 = round(clamp(512.0 + 896.0 * cr, 64.0, 960.0)) * (64.0 / 65535.0);
        return float4(cb16, cr16, 0.0, 1.0);
      }
    )";

    ComPtr<ID3DBlob> vsBlob, yBlob, uvBlob, errBlob;
    if (!hdrPq10Vs_) {
      HRESULT hr = pD3DCompile(kVsSrc, strlen(kVsSrc), nullptr, nullptr, nullptr,
                               "main", "vs_5_0", 0, 0,
                               vsBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !vsBlob) {
        LOG_ERROR(std::string("SDR BGRA8->P010 VS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreateVertexShader(vsBlob->GetBufferPointer(),
                                      vsBlob->GetBufferSize(), nullptr,
                                      hdrPq10Vs_.ReleaseAndGetAddressOf()));
    }
    if (!sdrP010YPs_) {
      HRESULT hr = pD3DCompile(kSdrYPsSrc, strlen(kSdrYPsSrc), nullptr, nullptr,
                               nullptr, "main", "ps_5_0", 0, 0,
                               yBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !yBlob) {
        LOG_ERROR(std::string("SDR BGRA8->P010 Y PS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreatePixelShader(yBlob->GetBufferPointer(),
                                     yBlob->GetBufferSize(), nullptr,
                                     sdrP010YPs_.ReleaseAndGetAddressOf()));
    }
    if (!sdrP010UvPs_) {
      HRESULT hr = pD3DCompile(kSdrUvPsSrc, strlen(kSdrUvPsSrc), nullptr, nullptr,
                               nullptr, "main", "ps_5_0", 0, 0,
                               uvBlob.ReleaseAndGetAddressOf(),
                               errBlob.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !uvBlob) {
        LOG_ERROR(std::string("SDR BGRA8->P010 UV PS compile failed, hr = ") +
                  std::to_string(hr));
        return false;
      }
      HRB(device_->CreatePixelShader(uvBlob->GetBufferPointer(),
                                     uvBlob->GetBufferSize(), nullptr,
                                     sdrP010UvPs_.ReleaseAndGetAddressOf()));
    }
  }

  if (sdrP010Width_ != width || sdrP010Height_ != height ||
      sdrBgraSrvFormat_ != inFormat || !sdrBgraSrvTexture_ || !sdrBgraSrv_) {
    sdrBgraSrv_.Reset();
    sdrBgraSrvTexture_.Reset();
    sdrP010RtTexture_.Reset();
    sdrP010YRtv_.Reset();
    sdrP010UvRtv_.Reset();
    sdrP010RtvTarget_ = nullptr;
    sdrP010RtvSlice_ = 0;

    D3D11_TEXTURE2D_DESC srvTexDesc = {};
    srvTexDesc.Width = width;
    srvTexDesc.Height = height;
    srvTexDesc.MipLevels = 1;
    srvTexDesc.ArraySize = 1;
    srvTexDesc.Format = inFormat;
    srvTexDesc.SampleDesc.Count = 1;
    srvTexDesc.Usage = D3D11_USAGE_DEFAULT;
    srvTexDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    HRB(device_->CreateTexture2D(&srvTexDesc, nullptr,
                                 sdrBgraSrvTexture_.ReleaseAndGetAddressOf()));

    D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {};
    srvDesc.Format = inFormat;
    srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    srvDesc.Texture2D.MipLevels = 1;
    HRB(device_->CreateShaderResourceView(sdrBgraSrvTexture_.Get(), &srvDesc,
                                          sdrBgraSrv_.ReleaseAndGetAddressOf()));

    sdrP010Width_ = width;
    sdrP010Height_ = height;
    sdrBgraSrvFormat_ = inFormat;
  }

  // If the encoder's P010 surface lacks D3D11_BIND_RENDER_TARGET (e.g. some
  // AMF/QSV surfaces), render into a persistent P010 RT texture and CopySubresourceRegion.
  // Cache the Y/UV RTVs across frames to avoid per-frame CreateRenderTargetView churn.
  ID3D11Texture2D *renderTargetTex = p010Out;
  bool useStagingRt = (outDesc.BindFlags & D3D11_BIND_RENDER_TARGET) == 0;
  UINT rtArraySize = outDesc.ArraySize;
  UINT rtArraySlice = static_cast<UINT>(outArraySlice >= 0 ? outArraySlice : 0);

  auto ensureP010Rtvs = [&](ID3D11Texture2D *tex, UINT arrSize, UINT slice) -> bool {
    if (sdrP010YRtv_ && sdrP010UvRtv_ && sdrP010RtvTarget_ == tex &&
        sdrP010RtvSlice_ == slice) {
      return true;
    }
    sdrP010YRtv_.Reset();
    sdrP010UvRtv_.Reset();
    sdrP010RtvTarget_ = nullptr;
    sdrP010RtvSlice_ = 0;

    D3D11_RENDER_TARGET_VIEW_DESC yRtvDesc = {};
    yRtvDesc.Format = DXGI_FORMAT_R16_UNORM;
    D3D11_RENDER_TARGET_VIEW_DESC uvRtvDesc = {};
    uvRtvDesc.Format = DXGI_FORMAT_R16G16_UNORM;
    if (arrSize > 1) {
      yRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2DARRAY;
      yRtvDesc.Texture2DArray.MipSlice = 0;
      yRtvDesc.Texture2DArray.FirstArraySlice = slice;
      yRtvDesc.Texture2DArray.ArraySize = 1;
      uvRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2DARRAY;
      uvRtvDesc.Texture2DArray.MipSlice = 0;
      uvRtvDesc.Texture2DArray.FirstArraySlice = slice;
      uvRtvDesc.Texture2DArray.ArraySize = 1;
    } else {
      yRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
      yRtvDesc.Texture2D.MipSlice = 0;
      uvRtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
      uvRtvDesc.Texture2D.MipSlice = 0;
    }
    if (FAILED(device_->CreateRenderTargetView(
            tex, &yRtvDesc, sdrP010YRtv_.ReleaseAndGetAddressOf())) ||
        FAILED(device_->CreateRenderTargetView(
            tex, &uvRtvDesc, sdrP010UvRtv_.ReleaseAndGetAddressOf()))) {
      sdrP010YRtv_.Reset();
      sdrP010UvRtv_.Reset();
      return false;
    }
    sdrP010RtvTarget_ = tex;
    sdrP010RtvSlice_ = slice;
    return true;
  };

  if (useStagingRt || !ensureP010Rtvs(renderTargetTex, rtArraySize, rtArraySlice)) {
    useStagingRt = true;
    if (!sdrP010RtTexture_) {
      D3D11_TEXTURE2D_DESC rtTexDesc = {};
      rtTexDesc.Width = (width + 1) & ~1;
      rtTexDesc.Height = (height + 1) & ~1;
      rtTexDesc.MipLevels = 1;
      rtTexDesc.ArraySize = 1;
      rtTexDesc.Format = DXGI_FORMAT_P010;
      rtTexDesc.SampleDesc.Count = 1;
      rtTexDesc.Usage = D3D11_USAGE_DEFAULT;
      rtTexDesc.BindFlags = D3D11_BIND_RENDER_TARGET;
      if (FAILED(device_->CreateTexture2D(
              &rtTexDesc, nullptr,
              sdrP010RtTexture_.ReleaseAndGetAddressOf()))) {
        return false;
      }
    }
    renderTargetTex = sdrP010RtTexture_.Get();
    if (!ensureP010Rtvs(renderTargetTex, 1, 0)) {
      return false;
    }
  }

  D3D11_TEXTURE2D_DESC bgraInDesc = {};
  bgraIn->GetDesc(&bgraInDesc);
  ComPtr<ID3D11ShaderResourceView> directSdrSrv;
  ID3D11ShaderResourceView *srv = nullptr;
  if ((bgraInDesc.BindFlags & D3D11_BIND_SHADER_RESOURCE) != 0) {
    D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {};
    srvDesc.Format = inFormat;
    srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    srvDesc.Texture2D.MipLevels = 1;
    if (SUCCEEDED(device_->CreateShaderResourceView(
            bgraIn, &srvDesc, directSdrSrv.ReleaseAndGetAddressOf()))) {
      srv = directSdrSrv.Get();
    }
  }
  if (!srv) {
    D3D11_BOX srcBox = {0, 0, 0, static_cast<UINT>(width),
                        static_cast<UINT>(height), 1};
    context_->CopySubresourceRegion(sdrBgraSrvTexture_.Get(), 0, 0, 0, 0,
                                    bgraIn, 0, &srcBox);
    srv = sdrBgraSrv_.Get();
  }
  FLOAT blendFactor[4] = {0.f, 0.f, 0.f, 0.f};

  context_->OMSetBlendState(nullptr, blendFactor, 0xffffffff);
  context_->OMSetDepthStencilState(nullptr, 0);
  context_->RSSetState(nullptr);
  context_->IASetInputLayout(nullptr);
  context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  context_->VSSetShader(hdrPq10Vs_.Get(), nullptr, 0);
  context_->PSSetShaderResources(0, 1, &srv);

  // Pass 1: Y plane (R16_UNORM, width x height)
  D3D11_VIEWPORT vpY = {};
  vpY.Width = static_cast<FLOAT>(width);
  vpY.Height = static_cast<FLOAT>(height);
  vpY.MinDepth = 0.0f;
  vpY.MaxDepth = 1.0f;
  ID3D11RenderTargetView *yRtvRaw = sdrP010YRtv_.Get();
  context_->RSSetViewports(1, &vpY);
  context_->OMSetRenderTargets(1, &yRtvRaw, nullptr);
  context_->PSSetShader(sdrP010YPs_.Get(), nullptr, 0);
  context_->Draw(3, 0);

  // Pass 2: UV plane (R16G16_UNORM, width/2 x height/2)
  D3D11_VIEWPORT vpUv = {};
  vpUv.Width = static_cast<FLOAT>((width + 1) / 2);
  vpUv.Height = static_cast<FLOAT>((height + 1) / 2);
  vpUv.MinDepth = 0.0f;
  vpUv.MaxDepth = 1.0f;
  ID3D11RenderTargetView *uvRtvRaw = sdrP010UvRtv_.Get();
  context_->RSSetViewports(1, &vpUv);
  context_->OMSetRenderTargets(1, &uvRtvRaw, nullptr);
  context_->PSSetShader(sdrP010UvPs_.Get(), nullptr, 0);
  context_->Draw(3, 0);

  ID3D11ShaderResourceView *nullSrv = nullptr;
  ID3D11RenderTargetView *nullRtv = nullptr;
  context_->PSSetShaderResources(0, 1, &nullSrv);
  context_->OMSetRenderTargets(1, &nullRtv, nullptr);

  if (useStagingRt) {
    D3D11_BOX copyBox = {0, 0, 0, static_cast<UINT>((width + 1) & ~1),
                         static_cast<UINT>((height + 1) & ~1), 1};
    context_->CopySubresourceRegion(p010Out, rtArraySlice, 0, 0, 0,
                                    renderTargetTex, 0, &copyBox);
  }
  return true;
}

bool NativeDevice::Process(ID3D11Texture2D *in, ID3D11Texture2D *out, int width,
                           int height,
                           D3D11_VIDEO_PROCESSOR_CONTENT_DESC content_desc,
                           DXGI_COLOR_SPACE_TYPE colorSpace_in,
                           DXGI_COLOR_SPACE_TYPE colorSpace_out,
                           int arraySlice) {
  D3D11_TEXTURE2D_DESC inDesc = {0};
  D3D11_TEXTURE2D_DESC outDesc = {0};
  in->GetDesc(&inDesc);
  out->GetDesc(&outDesc);

  ID3D11Texture2D *effectiveIn = in;
  DXGI_COLOR_SPACE_TYPE effectiveColorSpaceIn = colorSpace_in;
  int effectiveArraySlice = arraySlice;
  // Keep NVIDIA on the dedicated D3D11 VideoProcessorBlt hardware block (exact
  // v0.6.11 path) so 10-bit SDR never contends with the 3D shader queue. Only
  // use the HLSL BGRA8->P010 workaround on non-NVIDIA GPUs (AMD/Intel) where
  // VideoProcessorBlt has 10-bit SDR overexposure/color-cast issues.
  if (GetVendor() != ADAPTER_VENDOR_NVIDIA &&
      (inDesc.Format == DXGI_FORMAT_B8G8R8A8_UNORM ||
       inDesc.Format == DXGI_FORMAT_R8G8B8A8_UNORM) &&
      outDesc.Format == DXGI_FORMAT_P010 &&
      ConvertBgra8ToP010(in, out, width, height, inDesc.Format, arraySlice)) {
    return true;
  }
  if (inDesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT &&
      (outDesc.Format == DXGI_FORMAT_P010 ||
       colorSpace_out == DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_TOPLEFT_P2020 ||
       colorSpace_out == DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020 ||
       colorSpace_out == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)) {
    if (outDesc.Format == DXGI_FORMAT_P010 &&
        ConvertScRgbFp16ToP010(in, out, width, height)) {
      return true;
    }
    if (outDesc.Format == DXGI_FORMAT_R10G10B10A2_UNORM &&
        colorSpace_out == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020) {
      return ConvertScRgbFp16ToPq10(in, out, width, height, arraySlice);
    }
    if (!ConvertScRgbFp16ToPq10(in, nullptr, width, height, 0)) {
      return false;
    }
    effectiveIn = hdrPq10Texture_.Get();
    effectiveColorSpaceIn = DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
    effectiveArraySlice = 0;
  }

  if (memcmp(&last_content_desc_, &content_desc, sizeof(content_desc)) != 0) {
    if (video_processor_enumerator_) {
      video_processor_enumerator_.Reset();
    }
    if (video_processor_) {
      video_processor_.Reset();
    }
    cached_vp_out_view_.Reset();
    cached_vp_out_target_ = nullptr;
    last_vp_cs_in_ = DXGI_COLOR_SPACE_RESERVED;
    last_vp_cs_out_ = DXGI_COLOR_SPACE_RESERVED;
    last_vp_width_ = 0;
    last_vp_height_ = 0;
  }
  memcpy(&last_content_desc_, &content_desc, sizeof(content_desc));

  if (!video_processor_enumerator_ || !video_processor_) {
    HRB(video_device_->CreateVideoProcessorEnumerator(
        &content_desc, video_processor_enumerator_.ReleaseAndGetAddressOf()));
    HRB(video_device_->CreateVideoProcessor(
        video_processor_enumerator_.Get(), 0,
        video_processor_.ReleaseAndGetAddressOf()));
    // This fix too dark or too light, and also make in/out colorspace work
    video_context_->VideoProcessorSetStreamAutoProcessingMode(
        video_processor_.Get(), 0, FALSE);
    video_context_->VideoProcessorSetStreamFrameFormat(
        video_processor_.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    cached_vp_out_view_.Reset();
    cached_vp_out_target_ = nullptr;
    last_vp_cs_in_ = DXGI_COLOR_SPACE_RESERVED;
    last_vp_cs_out_ = DXGI_COLOR_SPACE_RESERVED;
    last_vp_width_ = 0;
    last_vp_height_ = 0;
  }

  // https://chromium.googlesource.com/chromium/src/media/+/refs/heads/main/gpu/windows/d3d11_video_processor_proxy.cc#138
  // https://chromium.googlesource.com/chromium/src/+/a30440e4cfc7016d4f75a4e108025667e130b78b/media/gpu/windows/dxva_video_decode_accelerator_win.cc

  if (last_vp_cs_in_ != effectiveColorSpaceIn) {
    video_context1_->VideoProcessorSetStreamColorSpace1(video_processor_.Get(),
                                                        0, effectiveColorSpaceIn);
    last_vp_cs_in_ = effectiveColorSpaceIn;
  }
  if (last_vp_cs_out_ != colorSpace_out) {
    video_context1_->VideoProcessorSetOutputColorSpace1(video_processor_.Get(),
                                                        colorSpace_out);
    last_vp_cs_out_ = colorSpace_out;
  }
  if (last_vp_width_ != width || last_vp_height_ != height) {
    RECT rect = {0};
    rect.right = width;
    rect.bottom = height;
    video_context_->VideoProcessorSetStreamSourceRect(video_processor_.Get(), 0,
                                                      true, &rect);
    video_context1_->VideoProcessorSetStreamDestRect(video_processor_.Get(), 0,
                                                     true, &rect);
    last_vp_width_ = width;
    last_vp_height_ = height;
  }

  D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC InputViewDesc;
  ZeroMemory(&InputViewDesc, sizeof(InputViewDesc));
  InputViewDesc.FourCC = 0;
  InputViewDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
  InputViewDesc.Texture2D.MipSlice = 0;
  InputViewDesc.Texture2D.ArraySlice = effectiveArraySlice;
  ComPtr<ID3D11VideoProcessorInputView> inputView = nullptr;
  HRB(video_device_->CreateVideoProcessorInputView(
      effectiveIn, video_processor_enumerator_.Get(), &InputViewDesc,
      inputView.ReleaseAndGetAddressOf()));

  if (!cached_vp_out_view_ || cached_vp_out_target_ != out) {
    cached_vp_out_view_.Reset();
    cached_vp_out_target_ = nullptr;
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC OutputViewDesc;
    ZeroMemory(&OutputViewDesc, sizeof(OutputViewDesc));
    OutputViewDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    OutputViewDesc.Texture2D.MipSlice = 0;
    HRB(video_device_->CreateVideoProcessorOutputView(
        out, video_processor_enumerator_.Get(), &OutputViewDesc,
        cached_vp_out_view_.ReleaseAndGetAddressOf()));
    cached_vp_out_target_ = out;
  }

  D3D11_VIDEO_PROCESSOR_STREAM StreamData;
  ZeroMemory(&StreamData, sizeof(StreamData));
  StreamData.Enable = TRUE;
  StreamData.pInputSurface = inputView.Get();
  HRB(video_context_->VideoProcessorBlt(video_processor_.Get(),
                                        cached_vp_out_view_.Get(), 0, 1,
                                        &StreamData));

  return true;
}

bool NativeDevice::BgraToNv12(ID3D11Texture2D *bgraTexture,
                              ID3D11Texture2D *nv12Texture, int width,
                              int height, DXGI_COLOR_SPACE_TYPE colorSpace_in,
                              DXGI_COLOR_SPACE_TYPE colorSpace_out) {
  D3D11_TEXTURE2D_DESC bgraDesc = {0};
  D3D11_TEXTURE2D_DESC nv12Desc = {0};
  bgraTexture->GetDesc(&bgraDesc);
  nv12Texture->GetDesc(&nv12Desc);
  if (bgraDesc.Width < width || bgraDesc.Height < height) {
    LOG_ERROR(std::string("bgraTexture size is smaller than width and height, ") +
              std::to_string(bgraDesc.Width) + "x" +
              std::to_string(bgraDesc.Height) + " < " + std::to_string(width) +
              "x" + std::to_string(height));
    return false;
  }
  if (nv12Desc.Width < width || nv12Desc.Height < height) {
    LOG_ERROR(std::string("nv12Texture size is smaller than width and height,") +
              std::to_string(nv12Desc.Width) + "x" +
              std::to_string(nv12Desc.Height) + " < " + std::to_string(width) +
              "x" + std::to_string(height));
    return false;
  }

  D3D11_VIDEO_PROCESSOR_CONTENT_DESC contentDesc;
  ZeroMemory(&contentDesc, sizeof(contentDesc));
  contentDesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
  contentDesc.InputFrameRate.Numerator = 30;
  contentDesc.InputFrameRate.Denominator = 1;
  // TODO: width height always same with desc.Width and desc.Height in test,
  // need test for decide to use which one
  // https://chromium.googlesource.com/chromium/src/media/+/refs/heads/main/gpu/windows/d3d11_video_processor_proxy.cc#72
  // https://chromium.googlesource.com/chromium/src/media/+/refs/heads/main/gpu/windows/media_foundation_video_encode_accelerator_win.cc#2170
  contentDesc.InputWidth = width;
  contentDesc.InputHeight = height;
  contentDesc.OutputWidth = width;
  contentDesc.OutputHeight = height;
  contentDesc.OutputFrameRate.Numerator = 30;
  contentDesc.OutputFrameRate.Denominator = 1;

  return Process(bgraTexture, nv12Texture, width, height, contentDesc,
                 colorSpace_in, colorSpace_out, 0);
}

AdapterVendor NativeDevice::GetVendor() {
  if (hasCachedVendor_) {
    return cachedVendor_;
  }
  DXGI_ADAPTER_DESC1 desc1 = DXGI_ADAPTER_DESC1();
  if (adapter1_ && SUCCEEDED(adapter1_->GetDesc1(&desc1))) {
    if (desc1.VendorId == ADAPTER_VENDOR_NVIDIA) {
      cachedVendor_ = ADAPTER_VENDOR_NVIDIA;
    } else if (desc1.VendorId == ADAPTER_VENDOR_AMD) {
      cachedVendor_ = ADAPTER_VENDOR_AMD;
    } else if (desc1.VendorId == ADAPTER_VENDOR_INTEL) {
      cachedVendor_ = ADAPTER_VENDOR_INTEL;
    } else {
      cachedVendor_ = ADAPTER_VENDOR_UNKNOWN;
    }
    hasCachedVendor_ = true;
  }
  return cachedVendor_;
}

bool NativeDevice::support_decode(DataFormat format) {
  // D3D11_DECODER_PROFILE_AV1_VLD_PROFILE0 ({b8be4ccb-cf53-46ba-8d59-d6b8a6da5d2a})
  static const GUID kAv1Profile0 = {
      0xb8be4ccb, 0xcf53, 0x46ba, {0x8d, 0x59, 0xd6, 0xb8, 0xa6, 0xda, 0x5d, 0x2a}};
  const GUID *guid = nullptr;
  switch (format) {
  case H264:
    guid = &D3D11_DECODER_PROFILE_H264_VLD_NOFGT;
    break;
  case H265:
    guid = &D3D11_DECODER_PROFILE_HEVC_VLD_MAIN;
    break;
  case AV1:
    guid = &kAv1Profile0;
    break;
  default:
    return false;
  }
  BOOL supported = FALSE;
  if (S_OK != video_device_->CheckVideoDecoderFormat(guid, DXGI_FORMAT_NV12,
                                                     &supported)) {
    return false;
  }
  if (supported) {
    DXGI_ADAPTER_DESC1 desc1 = DXGI_ADAPTER_DESC1();
    if (FAILED(adapter1_->GetDesc1(&desc1))) {
      return false;
    }
    bool partial =
        isFormatHybridDecodedByHardware(format, desc1.VendorId, desc1.DeviceId);
    return partial == false;
  }
  return false;
}

// https://github.com/moonlight-stream/moonlight-qt/blob/9117f6565e4b2a6ba5417282de6bf9360b681f1a/app/streaming/video/ffmpeg-renderers/dxutil.h#L8
bool NativeDevice::isFormatHybridDecodedByHardware(DataFormat format,
                                                   unsigned int vendorId,
                                                   unsigned int deviceId) {
  if (vendorId == ADAPTER_VENDOR_INTEL) {
    // Intel seems to encode the series in the high byte of
    // the device ID. We want to avoid the "Partial" acceleration
    // support explicitly. Those will claim to have HW acceleration
    // but perform badly.
    // https://en.wikipedia.org/wiki/Intel_Graphics_Technology#Capabilities_(GPU_video_acceleration)
    // https://raw.githubusercontent.com/GameTechDev/gpudetect/master/IntelGfx.cfg
    switch (deviceId & 0xFF00) {
    case 0x0400: // Haswell
    case 0x0A00: // Haswell
    case 0x0D00: // Haswell
    case 0x1600: // Broadwell
    case 0x2200: // Cherry Trail and Braswell
      // Block these for HEVC to avoid hybrid decode
      return format == H265;
    default:
      break;
    }
  } else if (vendorId == ADAPTER_VENDOR_NVIDIA) {
    // For NVIDIA, we wait to avoid those GPUs with Feature Set E
    // for HEVC decoding, since that's hybrid. It appears that Kepler GPUs
    // also had some hybrid decode support (per DXVA2 Checker) so we'll
    // blacklist those too.
    // https://en.wikipedia.org/wiki/Nvidia_PureVideo
    // https://bluesky23.yukishigure.com/en/dxvac/deviceInfo/decoder.html
    // http://envytools.readthedocs.io/en/latest/hw/pciid.html (missing GM200)
    if ((deviceId >= 0x1180 && deviceId <= 0x11BF) || // GK104
        (deviceId >= 0x11C0 && deviceId <= 0x11FF) || // GK106
        (deviceId >= 0x0FC0 && deviceId <= 0x0FFF) || // GK107
        (deviceId >= 0x1000 && deviceId <= 0x103F) || // GK110/GK110B
        (deviceId >= 0x1280 && deviceId <= 0x12BF) || // GK208
        (deviceId >= 0x1340 && deviceId <= 0x137F) || // GM108
        (deviceId >= 0x1380 && deviceId <= 0x13BF) || // GM107
        (deviceId >= 0x13C0 && deviceId <= 0x13FF) || // GM204
        (deviceId >= 0x1617 && deviceId <= 0x161A) || // GM204
        (deviceId == 0x1667) ||                       // GM204
        (deviceId >= 0x17C0 && deviceId <= 0x17FF)) { // GM200
      // Avoid HEVC on Feature Set E GPUs
      return format == H265;
    }
  }

  return false;
}

bool Adapter::Init(IDXGIAdapter1 *adapter1) {
  HRESULT hr = S_OK;

  adapter1_ = adapter1;
  HRB(adapter1_.As(&adapter_));

  UINT createDeviceFlags = 0;
  D3D_FEATURE_LEVEL featureLevels[] = {
      D3D_FEATURE_LEVEL_11_0,
  };
  UINT numFeatureLevels = ARRAYSIZE(featureLevels);

  D3D_FEATURE_LEVEL featureLevel;
  D3D_DRIVER_TYPE d3dDriverType =
      adapter1_ ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE;
  hr = D3D11CreateDevice(adapter1_.Get(), d3dDriverType, nullptr,
                         createDeviceFlags, featureLevels, numFeatureLevels,
                         D3D11_SDK_VERSION, device_.ReleaseAndGetAddressOf(),
                         &featureLevel, context_.ReleaseAndGetAddressOf());

  if (FAILED(hr)) {
    return false;
  }

  if (featureLevel != D3D_FEATURE_LEVEL_11_0) {
    std::cerr << "Direct3D Feature Level 11 unsupported." << std::endl;
    return false;
  }

  HRB(adapter1->GetDesc1(&desc1_));
  if (desc1_.VendorId == ADAPTER_VENDOR_INTEL) {
    if (!SetMultithreadProtected())
      return false;
  }

  return true;
}

bool Adapter::SetMultithreadProtected() {
  ComPtr<ID3D10Multithread> hmt = nullptr;
  HRB(context_.As(&hmt));
  if (!hmt->SetMultithreadProtected(TRUE)) {
    if (!hmt->GetMultithreadProtected()) {
      std::cerr << "Failed to SetMultithreadProtected" << std::endl;
      return false;
    }
  }
  return true;
}

bool Adapters::Init(AdapterVendor vendor) {
  HRB(CreateDXGIFactory1(IID_IDXGIFactory1,
                         (void **)factory1_.ReleaseAndGetAddressOf()));

  ComPtr<IDXGIAdapter1> tmpAdapter = nullptr;
  UINT i = 0;
  while (!FAILED(
      factory1_->EnumAdapters1(i, tmpAdapter.ReleaseAndGetAddressOf()))) {
    i++;
    DXGI_ADAPTER_DESC1 desc = DXGI_ADAPTER_DESC1();
    tmpAdapter->GetDesc1(&desc);
    if (desc.VendorId == static_cast<UINT>(vendor)) {
      auto adapter = std::make_unique<Adapter>();
      if (adapter->Init(tmpAdapter.Get())) {
        adapters_.push_back(std::move(adapter));
      }
    }
  }

  return true;
}

int Adapters::GetFirstAdapterIndex(AdapterVendor vendor) {
  ComPtr<IDXGIFactory1> factory1 = nullptr;
  HRI(CreateDXGIFactory1(IID_IDXGIFactory1,
                         (void **)factory1.ReleaseAndGetAddressOf()));

  ComPtr<IDXGIAdapter1> tmpAdapter = nullptr;
  UINT i = 0;
  while (!FAILED(
      factory1->EnumAdapters1(i, tmpAdapter.ReleaseAndGetAddressOf()))) {
    i++;
    DXGI_ADAPTER_DESC1 desc = DXGI_ADAPTER_DESC1();
    tmpAdapter->GetDesc1(&desc);
    if (desc.VendorId == static_cast<UINT>(vendor)) {
      return i - 1;
    }
  }
  return -1;
}

// https://asawicki.info/news_1773_how_to_programmatically_check_graphics_driver_version
// https://github.com/citizenfx/fivem/issues/1121
uint64_t GetHwcodecGpuSignature() {
  uint64_t signature = 0;
  ComPtr<IDXGIFactory1> factory1 = nullptr;
  HRI(CreateDXGIFactory1(IID_IDXGIFactory1,
                         (void **)factory1.ReleaseAndGetAddressOf()));

  ComPtr<IDXGIAdapter1> tmpAdapter = nullptr;
  UINT i = 0;
  while (!FAILED(
      factory1->EnumAdapters1(i, tmpAdapter.ReleaseAndGetAddressOf()))) {
    i++;
    DXGI_ADAPTER_DESC1 desc = {0};
    if (SUCCEEDED(tmpAdapter->GetDesc1(&desc))) {
      if ((desc.VendorId == ADAPTER_VENDOR_NVIDIA ||
           desc.VendorId == ADAPTER_VENDOR_AMD ||
           desc.VendorId == ADAPTER_VENDOR_INTEL) &&
          hwcodec_is_physical_render_adapter(LUID(desc)) != 0) {
        // hardware
        signature += desc.VendorId;
        signature += desc.DeviceId;
        signature += desc.SubSysId;
        signature += desc.Revision;
        // software
        LARGE_INTEGER umd_version;
        if SUCCEEDED (tmpAdapter->CheckInterfaceSupport(__uuidof(IDXGIDevice),
                                                        &umd_version)) {
          signature += umd_version.QuadPart;
        }
      }
    }
  }
  return signature;
}

void hwcodec_get_d3d11_texture_width_height(ID3D11Texture2D *texture, int *w,
                                             int *h) {
  D3D11_TEXTURE2D_DESC desc;
  texture->GetDesc(&desc);
  *w = desc.Width;
  *h = desc.Height;
}

int32_t hwcodec_query_adapter_is_uma(int64_t luid) {
  using PfnD3D12CreateDevice =
      HRESULT(WINAPI *)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **);
  static PfnD3D12CreateDevice pD3D12CreateDevice = []() -> PfnD3D12CreateDevice {
    HMODULE mod = LoadLibraryA("d3d12.dll");
    if (!mod)
      return nullptr;
    return reinterpret_cast<PfnD3D12CreateDevice>(
        GetProcAddress(mod, "D3D12CreateDevice"));
  }();
  if (!pD3D12CreateDevice) {
    return -1;
  }

  ComPtr<IDXGIFactory1> factory1 = nullptr;
  if (FAILED(CreateDXGIFactory1(
          IID_IDXGIFactory1,
          (void **)factory1.ReleaseAndGetAddressOf())) ||
      !factory1) {
    return -1;
  }

  ComPtr<IDXGIAdapter1> targetAdapter = nullptr;
  ComPtr<IDXGIAdapter1> tmpAdapter = nullptr;
  UINT i = 0;
  while (SUCCEEDED(
      factory1->EnumAdapters1(i, tmpAdapter.ReleaseAndGetAddressOf()))) {
    i++;
    DXGI_ADAPTER_DESC1 desc = {};
    if (SUCCEEDED(tmpAdapter->GetDesc1(&desc)) && LUID(desc) == luid) {
      targetAdapter.Swap(tmpAdapter);
      break;
    }
  }
  if (!targetAdapter) {
    return -1;
  }

  ComPtr<ID3D12Device> d3d12Device = nullptr;
  HRESULT hr = pD3D12CreateDevice(
      targetAdapter.Get(), D3D_FEATURE_LEVEL_11_0, __uuidof(ID3D12Device),
      reinterpret_cast<void **>(d3d12Device.ReleaseAndGetAddressOf()));
  if (FAILED(hr) || !d3d12Device) {
    return -1;
  }

  D3D12_FEATURE_DATA_ARCHITECTURE arch = {};
  arch.NodeIndex = 0;
  hr = d3d12Device->CheckFeatureSupport(D3D12_FEATURE_ARCHITECTURE, &arch,
                                        sizeof(arch));
  if (FAILED(hr)) {
    return -1;
  }
  return arch.UMA ? 1 : 0;
}

int32_t hwcodec_is_physical_render_adapter(int64_t luid) {
  if (luid == 0) {
    return 1;
  }
  struct SolunarLuid {
    DWORD LowPart;
    LONG HighPart;
  };
  struct SolunarD3dkmtOpenAdapterFromLuid {
    SolunarLuid AdapterLuid;
    UINT hAdapter;
  };
  struct SolunarD3dkmtCloseAdapter {
    UINT hAdapter;
  };
  struct SolunarD3dkmtQueryAdapterInfo {
    UINT hAdapter;
    UINT Type;
    VOID *pPrivateDriverData;
    UINT PrivateDriverDataSize;
  };
  using PfnOpenFromLuid = LONG(WINAPI *)(SolunarD3dkmtOpenAdapterFromLuid *);
  using PfnCloseAdapter = LONG(WINAPI *)(const SolunarD3dkmtCloseAdapter *);
  using PfnQueryInfo = LONG(WINAPI *)(const SolunarD3dkmtQueryAdapterInfo *);

  struct D3dkmtProcs {
    PfnOpenFromLuid open_from_luid = nullptr;
    PfnCloseAdapter close_adapter = nullptr;
    PfnQueryInfo query_info = nullptr;
  };
  static const D3dkmtProcs procs = []() -> D3dkmtProcs {
    D3dkmtProcs p;
    HMODULE mod = GetModuleHandleA("gdi32.dll");
    if (!mod) {
      mod = LoadLibraryA("gdi32.dll");
    }
    if (mod) {
      p.open_from_luid = reinterpret_cast<PfnOpenFromLuid>(
          GetProcAddress(mod, "D3DKMTOpenAdapterFromLuid"));
      p.close_adapter = reinterpret_cast<PfnCloseAdapter>(
          GetProcAddress(mod, "D3DKMTCloseAdapter"));
      p.query_info = reinterpret_cast<PfnQueryInfo>(
          GetProcAddress(mod, "D3DKMTQueryAdapterInfo"));
    }
    return p;
  }();

  if (!procs.open_from_luid || !procs.close_adapter || !procs.query_info) {
    return 1;
  }

  SolunarD3dkmtOpenAdapterFromLuid open_req = {};
  open_req.AdapterLuid.LowPart = static_cast<DWORD>(static_cast<uint64_t>(luid) & 0xFFFFFFFFULL);
  open_req.AdapterLuid.HighPart = static_cast<LONG>(static_cast<uint64_t>(luid) >> 32);
  if (procs.open_from_luid(&open_req) != 0 || open_req.hAdapter == 0) {
    return 1;
  }

  // KMTQAITYPE_ADAPTERTYPE = 15 (returns 32-bit D3DKMT_ADAPTERTYPE bitfield)
  // bit 0: RenderSupported, bit 2: SoftwareDevice,
  // bit 6: IndirectDisplayDevice (IDD / virtual display), bit 11: ComputeOnly
  uint32_t adapter_type = 0;
  SolunarD3dkmtQueryAdapterInfo query_req = {};
  query_req.hAdapter = open_req.hAdapter;
  query_req.Type = 15;
  query_req.pPrivateDriverData = &adapter_type;
  query_req.PrivateDriverDataSize = sizeof(adapter_type);
  LONG qst = procs.query_info(&query_req);

  SolunarD3dkmtCloseAdapter close_req = {open_req.hAdapter};
  procs.close_adapter(&close_req);

  if (qst != 0) {
    return 1;
  }
  const bool render_supported = (adapter_type & (1u << 0)) != 0;
  const bool software_device = (adapter_type & (1u << 2)) != 0;
  const bool indirect_display = (adapter_type & (1u << 6)) != 0;
  const bool compute_only = (adapter_type & (1u << 11)) != 0;
  return ((render_supported || compute_only) && !software_device && !indirect_display) ? 1 : 0;
}

int32_t hwcodec_enum_dxgi_adapters(int64_t *luids, int32_t *vendors,
                                   int32_t max_count) {
  if (!luids || !vendors || max_count <= 0) {
    return 0;
  }
  ComPtr<IDXGIFactory1> factory1 = nullptr;
  if (FAILED(CreateDXGIFactory1(
          IID_IDXGIFactory1,
          (void **)factory1.ReleaseAndGetAddressOf())) ||
      !factory1) {
    return 0;
  }

  int32_t count = 0;
  ComPtr<IDXGIAdapter1> tmpAdapter = nullptr;
  UINT i = 0;
  while (count < max_count &&
         SUCCEEDED(factory1->EnumAdapters1(
             i, tmpAdapter.ReleaseAndGetAddressOf()))) {
    i++;
    DXGI_ADAPTER_DESC1 desc = {};
    if (FAILED(tmpAdapter->GetDesc1(&desc))) {
      continue;
    }
    if (desc.VendorId == 0x1414 ||
        (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0 ||
        hwcodec_is_physical_render_adapter(LUID(desc)) == 0) {
      continue;
    }
    int32_t vendor = -1;
    if (desc.VendorId == ADAPTER_VENDOR_NVIDIA) {
      vendor = 0;
    } else if (desc.VendorId == ADAPTER_VENDOR_AMD) {
      vendor = 1;
    } else if (desc.VendorId == ADAPTER_VENDOR_INTEL) {
      vendor = 2;
    } else {
      continue;
    }
    int64_t luid = LUID(desc);
    bool dup = false;
    for (int32_t j = 0; j < count; ++j) {
      if (luids[j] == luid) {
        dup = true;
        break;
      }
    }
    if (dup) {
      continue;
    }
    luids[count] = luid;
    vendors[count] = vendor;
    count++;
  }
  return count;
}

int32_t add_process_to_new_job(DWORD process_id) {
  HANDLE job_handle = CreateJobObjectW(nullptr, nullptr);
  if (job_handle == nullptr) {
    LOG_ERROR(std::string("Failed to create job object"));
    return -1;
  }

  JOBOBJECT_EXTENDED_LIMIT_INFORMATION job_info = {0};
  job_info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;

  BOOL result = SetInformationJobObject(
      job_handle,
      JobObjectExtendedLimitInformation,
      &job_info,
      sizeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)
  );

  if (result == FALSE) {
    CloseHandle(job_handle);
    LOG_ERROR(std::string("Failed to set job information"));
    return -1;
  }

  // Open the existing process by ID
  HANDLE process_handle = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE, process_id);
  if (process_handle == nullptr) {
    CloseHandle(job_handle);
    LOG_ERROR(std::string("Failed to open process with ID: ") + std::to_string(process_id));
    return -1;
  }

  // Assign the child process to the Job object
  BOOL assign_result = AssignProcessToJobObject(job_handle, process_handle);
  if (assign_result == FALSE) {
    CloseHandle(process_handle);
    CloseHandle(job_handle);
    LOG_ERROR(std::string("Failed to assign process to job"));
    return -1;
  }

  // Close process handle (but keep job handle)
  CloseHandle(process_handle);

  return 0;
}

extern "C" void
hwcodec_windows_query_d3d11_decode_caps(WinD3D11DecodeCapsFFI *out) {
  if (!out)
    return;
  std::memset(out, 0, sizeof(WinD3D11DecodeCapsFFI));

  // Standard DXVA / D3D11VA hardware decoder profile GUIDs:
  // AV1 Main Profile 0 (8-bit & 10-bit 4:2:0)
  static const GUID kAv1Profile0 = {
      0xb8be4ccb, 0xcf53, 0x46ba, {0x8d, 0x59, 0xd6, 0xb8, 0xa6, 0xda, 0x5d, 0x2a}};
  // DXVA_ModeHEVC_VLD_Main_444 (8-bit 4:4:4)
  static const GUID kHevcMain444 = {
      0x4008018f, 0xf537, 0x4b36, {0x98, 0xcf, 0x61, 0xaf, 0x8a, 0x2c, 0x1a, 0x33}};
  // DXVA_ModeHEVC_VLD_Main10_444 (10-bit 4:4:4 standard DXVA)
  static const GUID kHevcMain10_444 = {
      0x0dabeffa, 0x4458, 0x4602, {0xbc, 0x03, 0x07, 0x95, 0x65, 0x9d, 0x61, 0x7c}};
  // DXVA2_HEVC_VLD_Main444_10_Intel (10-bit 4:4:4 Intel Gen12+/Xe/Arc RExt)
  static const GUID kHevcMain444_10_Intel = {
      0x6a6a81ba, 0x912a, 0x485d, {0xb5, 0x7f, 0xcc, 0xd2, 0xd3, 0x7b, 0x8d, 0x94}};

  auto isHybridHevc = [](UINT vendorId, UINT deviceId) -> bool {
    if (vendorId == ADAPTER_VENDOR_INTEL) {
      switch (deviceId & 0xFF00) {
      case 0x0400:
      case 0x0A00:
      case 0x0D00:
      case 0x1600:
      case 0x2200:
        return true;
      default:
        return false;
      }
    } else if (vendorId == ADAPTER_VENDOR_NVIDIA) {
      if ((deviceId >= 0x1180 && deviceId <= 0x11BF) ||
          (deviceId >= 0x11C0 && deviceId <= 0x11FF) ||
          (deviceId >= 0x0FC0 && deviceId <= 0x0FFF) ||
          (deviceId >= 0x1000 && deviceId <= 0x103F) ||
          (deviceId >= 0x1280 && deviceId <= 0x12BF) ||
          (deviceId >= 0x1340 && deviceId <= 0x137F) ||
          (deviceId >= 0x1380 && deviceId <= 0x13BF) ||
          (deviceId >= 0x13C0 && deviceId <= 0x13FF) ||
          (deviceId >= 0x1617 && deviceId <= 0x161A) ||
          (deviceId == 0x1667) ||
          (deviceId >= 0x17C0 && deviceId <= 0x17FF)) {
        return true;
      }
    }
    return false;
  };

  ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory) {
    return;
  }

  for (UINT idx = 0;; ++idx) {
    ComPtr<IDXGIAdapter1> adapter;
    if (factory->EnumAdapters1(idx, &adapter) == DXGI_ERROR_NOT_FOUND)
      break;
    if (!adapter)
      continue;

    DXGI_ADAPTER_DESC1 desc = {};
    if (FAILED(adapter->GetDesc1(&desc)))
      continue;
    if (desc.VendorId == 0x1414 ||
        (desc.Flags & (DXGI_ADAPTER_FLAG_SOFTWARE | DXGI_ADAPTER_FLAG_REMOTE))) {
      continue;
    }
    int64_t luid = (((int64_t)desc.AdapterLuid.HighPart << 32) |
                    (uint32_t)desc.AdapterLuid.LowPart);
    if (luid != 0 && !hwcodec_is_physical_render_adapter(luid)) {
      continue;
    }

    ComPtr<ID3D11Device> dev;
    D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
    if (FAILED(D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN,
                                 nullptr, D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                                 nullptr, 0, D3D11_SDK_VERSION, &dev, &fl,
                                 nullptr)) ||
        !dev) {
      continue;
    }

    ComPtr<ID3D11VideoDevice> vdev;
    if (FAILED(dev.As(&vdev)) || !vdev) {
      continue;
    }

    const bool hybridHevc = isHybridHevc(desc.VendorId, desc.DeviceId);
    const UINT count = vdev->GetVideoDecoderProfileCount();
    for (UINT p = 0; p < count; ++p) {
      GUID prof = {};
      if (FAILED(vdev->GetVideoDecoderProfile(p, &prof)))
        continue;

      if (std::memcmp(&prof, &D3D11_DECODER_PROFILE_H264_VLD_NOFGT,
                      sizeof(GUID)) == 0) {
        out->dec_h264 = 1;
      } else if (!hybridHevc &&
                 std::memcmp(&prof, &D3D11_DECODER_PROFILE_HEVC_VLD_MAIN,
                             sizeof(GUID)) == 0) {
        out->dec_h265 = 1;
      } else if (!hybridHevc &&
                 std::memcmp(&prof, &D3D11_DECODER_PROFILE_HEVC_VLD_MAIN10,
                             sizeof(GUID)) == 0) {
        out->dec_sdr10 = 1;
        out->dec_hdr10 = 1;
      } else if (std::memcmp(&prof, &kAv1Profile0, sizeof(GUID)) == 0) {
        out->dec_av1 = 1;
        BOOL p010Sup = FALSE;
        if (vdev->CheckVideoDecoderFormat(&kAv1Profile0, DXGI_FORMAT_P010,
                                          &p010Sup) == S_OK &&
            p010Sup) {
          out->dec_sdr10 = 1;
          out->dec_hdr10 = 1;
        }
      } else if (!hybridHevc &&
                 std::memcmp(&prof, &kHevcMain444, sizeof(GUID)) == 0) {
        out->dec_i444_8bit = 1;
      } else if (!hybridHevc &&
                 (std::memcmp(&prof, &kHevcMain10_444, sizeof(GUID)) == 0 ||
                  std::memcmp(&prof, &kHevcMain444_10_Intel, sizeof(GUID)) ==
                      0)) {
        out->dec_i444_10bit = 1;
      }
    }
    // Probe only the primary physical render adapter (first valid D3D11 video
    // adapter in DXGI order) to prevent multi-GPU laptops (iGPU + dGPU) from
    // cross-contaminating decode profiles across separate adapters.
    break;
  }
}
