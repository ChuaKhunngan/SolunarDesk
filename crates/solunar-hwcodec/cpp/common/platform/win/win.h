// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#ifndef WIN_H
#define WIN_H

#include <DirectXMath.h>
#include <d3d11.h>
#include <d3d11_1.h>
#include <directxcolors.h>
#include <iostream>
#include <vector>
#include <wrl/client.h>

#include "../../common.h"

using Microsoft::WRL::ComPtr;
using namespace std;
using namespace DirectX;

#define SAFE_RELEASE(p)                                                        \
  {                                                                            \
    if ((p)) {                                                                 \
      (p)->Release();                                                          \
      (p) = nullptr;                                                           \
    }                                                                          \
  }
#define LUID(desc)                                                             \
  (((int64_t)desc.AdapterLuid.HighPart << 32) | desc.AdapterLuid.LowPart)

class NativeDevice {
public:
  bool Init(int64_t luid, ID3D11Device *device, int pool_size = 1);
  bool EnsureTexture(int width, int height);
  bool SetTexture(ID3D11Texture2D *texture);
  HANDLE GetSharedHandle();
  ID3D11Texture2D *GetCurrentTexture();
  int next();
  void EndQuery();
  bool Query();
  bool Process(ID3D11Texture2D *in, ID3D11Texture2D *out, int width, int height,
               D3D11_VIDEO_PROCESSOR_CONTENT_DESC content_desc,
               DXGI_COLOR_SPACE_TYPE colorSpace_in,
               DXGI_COLOR_SPACE_TYPE colorSpace_out, int arraySlice);
  bool BgraToNv12(ID3D11Texture2D *bgraTexture, ID3D11Texture2D *nv12Texture,
                  int width, int height, DXGI_COLOR_SPACE_TYPE colorSpace_in,
                  DXGI_COLOR_SPACE_TYPE colorSpace_outt);
  bool Nv12ToBgra(int width, int height, ID3D11Texture2D *nv12Texture,
                  ID3D11Texture2D *bgraTexture, int nv12ArrayIndex);
  AdapterVendor GetVendor();
  bool support_decode(DataFormat format);

private:
  bool InitFromLuid(int64_t luid);
  bool InitFromDevice(ID3D11Device *device);
  bool SetMultithreadProtected();
  bool InitQuery();
  bool InitVideoDevice();
  bool isFormatHybridDecodedByHardware(DataFormat format, unsigned int vendorId,
                                       unsigned int deviceId);

  // nv12 to bgra
  bool nv12_to_bgra_set_srv(ID3D11Texture2D *nv12Texture, int width,
                            int height);
  bool nv12_to_bgra_set_rtv(ID3D11Texture2D *bgraTexture, int width,
                            int height);
  bool nv12_to_bgra_set_view_port(int width, int height);
  bool nv12_to_bgra_set_sample();
  bool nv12_to_bgra_set_shader();
  bool nv12_to_bgra_set_vertex_buffer();
  void nv12_to_bgra_bind_pipeline(int width, int height);
  bool nv12_to_bgra_draw();

  // scRGB FP16 -> P010 direct 2-pass HLSL converter (bypasses buggy D3D11 VideoProcessorBlt P010 path)
  bool ConvertScRgbFp16ToP010(ID3D11Texture2D *fp16In, ID3D11Texture2D *p010Out,
                              int width, int height);
  // BGRA8/RGBA8 -> P010 direct 2-pass HLSL BT.709 Studio Range converter
  // (bypasses AMD/driver VideoProcessorBlt 10-bit SDR overexposure/color-cast bug)
  bool ConvertBgra8ToP010(ID3D11Texture2D *bgraIn, ID3D11Texture2D *p010Out,
                          int width, int height, DXGI_FORMAT inFormat,
                          int outArraySlice);
  // scRGB FP16 -> R10G10B10A2_UNORM (ST.2084 PQ BT.2020) direct or fallback pass for HDR10 encode
  bool ConvertScRgbFp16ToPq10(ID3D11Texture2D *fp16In, ID3D11Texture2D *pq10Out,
                              int width, int height, int outArraySlice = 0);

public:
  // Direct3D 11
  ComPtr<IDXGIFactory1> factory1_ = nullptr;
  ComPtr<IDXGIAdapter> adapter_ = nullptr;
  ComPtr<IDXGIAdapter1> adapter1_ = nullptr;
  ComPtr<ID3D11Device> device_ = nullptr;
  ComPtr<ID3D11DeviceContext> context_ = nullptr;
  ComPtr<ID3D11Query> query_ = nullptr;
  ComPtr<ID3D11VideoDevice> video_device_ = nullptr;
  ComPtr<ID3D11VideoContext> video_context_ = nullptr;
  ComPtr<ID3D11VideoContext1> video_context1_ = nullptr;
  ComPtr<ID3D11VideoProcessorEnumerator> video_processor_enumerator_ = nullptr;
  ComPtr<ID3D11VideoProcessor> video_processor_ = nullptr;
  D3D11_VIDEO_PROCESSOR_CONTENT_DESC last_content_desc_ = {};

  ComPtr<ID3D11RenderTargetView> RTV_ = NULL;
  ComPtr<ID3D11ShaderResourceView> SRV_[2] = {NULL, NULL};
  ComPtr<ID3D11VertexShader> vertexShader_ = NULL;
  ComPtr<ID3D11PixelShader> pixelShader_ = NULL;
  ComPtr<ID3D11InputLayout> inputLayout_ = NULL;
  ComPtr<ID3D11Buffer> vertexBuffer_ = NULL;
  ComPtr<ID3D11SamplerState> samplerLinear_ = NULL;
  ComPtr<ID3D11Texture2D> nv12SrvTexture_ = nullptr;

  int count_;
  int index_ = 0;

  int last_nv12_to_bgra_width_ = 0;
  int last_nv12_to_bgra_height_ = 0;

  ComPtr<ID3D11Texture2D> hdrFp16SrvTexture_ = nullptr;
  ComPtr<ID3D11ShaderResourceView> hdrFp16Srv_ = nullptr;
  ComPtr<ID3D11RenderTargetView> hdrP010YRtv_ = nullptr;
  ComPtr<ID3D11RenderTargetView> hdrP010UvRtv_ = nullptr;
  ID3D11Texture2D *hdrP010RtvTarget_ = nullptr;
  ComPtr<ID3D11Texture2D> hdrPq10Texture_ = nullptr;
  ComPtr<ID3D11RenderTargetView> hdrPq10Rtv_ = nullptr;
  ComPtr<ID3D11RenderTargetView> hdrPq10DirectRtv_ = nullptr;
  ID3D11Texture2D *hdrPq10DirectRtvTarget_ = nullptr;
  UINT hdrPq10DirectRtvSlice_ = 0;
  ComPtr<ID3D11VertexShader> hdrPq10Vs_ = nullptr;
  ComPtr<ID3D11PixelShader> hdrPq10Ps_ = nullptr;
  ComPtr<ID3D11PixelShader> hdrP010YPs_ = nullptr;
  ComPtr<ID3D11PixelShader> hdrP010UvPs_ = nullptr;
  int hdrPq10Width_ = 0;
  int hdrPq10Height_ = 0;

  ComPtr<ID3D11VideoProcessorOutputView> cached_vp_out_view_ = nullptr;
  ID3D11Texture2D *cached_vp_out_target_ = nullptr;
  DXGI_COLOR_SPACE_TYPE last_vp_cs_in_ = DXGI_COLOR_SPACE_RESERVED;
  DXGI_COLOR_SPACE_TYPE last_vp_cs_out_ = DXGI_COLOR_SPACE_RESERVED;
  int last_vp_width_ = 0;
  int last_vp_height_ = 0;

  ComPtr<ID3D11Texture2D> sdrBgraSrvTexture_ = nullptr;
  ComPtr<ID3D11ShaderResourceView> sdrBgraSrv_ = nullptr;
  DXGI_FORMAT sdrBgraSrvFormat_ = DXGI_FORMAT_UNKNOWN;
  ComPtr<ID3D11Texture2D> sdrP010RtTexture_ = nullptr;
  ComPtr<ID3D11RenderTargetView> sdrP010YRtv_ = nullptr;
  ComPtr<ID3D11RenderTargetView> sdrP010UvRtv_ = nullptr;
  ID3D11Texture2D *sdrP010RtvTarget_ = nullptr;
  UINT sdrP010RtvSlice_ = 0;
  ComPtr<ID3D11PixelShader> sdrP010YPs_ = nullptr;
  ComPtr<ID3D11PixelShader> sdrP010UvPs_ = nullptr;
  int sdrP010Width_ = 0;
  int sdrP010Height_ = 0;
  AdapterVendor cachedVendor_ = ADAPTER_VENDOR_UNKNOWN;
  bool hasCachedVendor_ = false;

private:
  std::vector<ComPtr<ID3D11Texture2D>> texture_;
};

class Adapter {
public:
  bool Init(IDXGIAdapter1 *adapter1);

private:
  bool SetMultithreadProtected();

public:
  ComPtr<IDXGIAdapter> adapter_ = nullptr;
  ComPtr<IDXGIAdapter1> adapter1_ = nullptr;
  ComPtr<ID3D11Device> device_ = nullptr;
  ComPtr<ID3D11DeviceContext> context_ = nullptr;
  DXGI_ADAPTER_DESC1 desc1_;
};

class Adapters {
public:
  bool Init(AdapterVendor vendor);
  static int GetFirstAdapterIndex(AdapterVendor vendor);

public:
  ComPtr<IDXGIFactory1> factory1_ = nullptr;
  std::vector<std::unique_ptr<Adapter>> adapters_;
};

extern "C" uint64_t GetHwcodecGpuSignature();

extern "C" void hwcodec_get_d3d11_texture_width_height(ID3D11Texture2D *texture, int *w,
                                             int *h);

extern "C" int32_t hwcodec_query_adapter_is_uma(int64_t luid);

extern "C" int32_t hwcodec_is_physical_render_adapter(int64_t luid);

extern "C" int32_t hwcodec_enum_dxgi_adapters(int64_t *luids, int32_t *vendors,
                                              int32_t max_count);

typedef struct WinD3D11DecodeCapsFFI {
  int32_t dec_h264;
  int32_t dec_h265;
  int32_t dec_av1;
  int32_t dec_sdr10;
  int32_t dec_hdr10;
  int32_t dec_i444_8bit;
  int32_t dec_i444_10bit;
} WinD3D11DecodeCapsFFI;

extern "C" void
hwcodec_windows_query_d3d11_decode_caps(WinD3D11DecodeCapsFFI *out);

extern "C" int32_t add_process_to_new_job(DWORD process_id);

#endif