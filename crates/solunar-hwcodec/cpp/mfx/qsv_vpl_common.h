// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#ifndef QSV_VPL_COMMON_H
#define QSV_VPL_COMMON_H

// First-principles dynamic loader for Intel VPL GPU runtime (libmfx64-gen.dll /
// libmfxhw64.dll) + zero-copy D3D11 mfxFrameAllocator.
// Avoids static symbol collisions with legacy vcpkg libmfx.lib while targeting
// Intel VPL API v2.18 (Gen12 Xe / Arc Alchemist / Battlemage / Core Ultra).

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cfgmgr32.h>
#include <d3d11.h>
#include <dxgi.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include <mfx.h>

namespace qsv_vpl {

using Microsoft::WRL::ComPtr;

static inline uint64_t qpc_now() {
  LARGE_INTEGER t;
  QueryPerformanceCounter(&t);
  return static_cast<uint64_t>(t.QuadPart);
}

static inline uint32_t qpc_diff_us(uint64_t start, uint64_t end) {
  static uint64_t freq = 0;
  if (freq == 0) {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    freq = static_cast<uint64_t>(f.QuadPart > 0 ? f.QuadPart : 1);
  }
  if (end <= start) {
    return 0;
  }
  return static_cast<uint32_t>(((end - start) * 1000000ULL) / freq);
}

template <typename T> static inline T clamp_val(T v, T lo, T hi) {
  return v < lo ? lo : (v > hi ? hi : v);
}

// Function pointer table resolved directly from Intel VPL GPU runtime DLL.
struct VplRuntime {
  HMODULE dll = nullptr;
  bool is_vpl_gen = false;

  typedef mfxStatus(MFX_CDECL *FnInitEx)(mfxInitParam par,
                                         mfxSession *session);
  typedef mfxStatus(MFX_CDECL *FnClose)(mfxSession session);
  typedef mfxStatus(MFX_CDECL *FnQueryVersion)(mfxSession session,
                                               mfxVersion *version);
  typedef mfxStatus(MFX_CDECL *FnSetHandle)(mfxSession session,
                                            mfxHandleType type, mfxHDL hdl);
  typedef mfxStatus(MFX_CDECL *FnSetFrameAllocator)(
      mfxSession session, mfxFrameAllocator *allocator);
  typedef mfxStatus(MFX_CDECL *FnSyncOperation)(mfxSession session,
                                                mfxSyncPoint syncp,
                                                mfxU32 wait);

  typedef mfxStatus(MFX_CDECL *FnEncQuery)(mfxSession session,
                                           mfxVideoParam *in,
                                           mfxVideoParam *out);
  typedef mfxStatus(MFX_CDECL *FnEncQueryIOSurf)(mfxSession session,
                                                 mfxVideoParam *par,
                                                 mfxFrameAllocRequest *request);
  typedef mfxStatus(MFX_CDECL *FnEncInit)(mfxSession session,
                                          mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnEncReset)(mfxSession session,
                                           mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnEncClose)(mfxSession session);
  typedef mfxStatus(MFX_CDECL *FnEncGetVideoParam)(mfxSession session,
                                                   mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnEncEncodeFrameAsync)(mfxSession session,
                                                      mfxEncodeCtrl *ctrl,
                                                      mfxFrameSurface1 *surface,
                                                      mfxBitstream *bs,
                                                      mfxSyncPoint *syncp);

  typedef mfxStatus(MFX_CDECL *FnDecDecodeHeader)(mfxSession session,
                                                  mfxBitstream *bs,
                                                  mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnDecQuery)(mfxSession session,
                                           mfxVideoParam *in,
                                           mfxVideoParam *out);
  typedef mfxStatus(MFX_CDECL *FnDecQueryIOSurf)(mfxSession session,
                                                 mfxVideoParam *par,
                                                 mfxFrameAllocRequest *request);
  typedef mfxStatus(MFX_CDECL *FnDecInit)(mfxSession session,
                                          mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnDecReset)(mfxSession session,
                                           mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnDecClose)(mfxSession session);
  typedef mfxStatus(MFX_CDECL *FnDecGetVideoParam)(mfxSession session,
                                                   mfxVideoParam *par);
  typedef mfxStatus(MFX_CDECL *FnDecDecodeFrameAsync)(
      mfxSession session, mfxBitstream *bs, mfxFrameSurface1 *surface_work,
      mfxFrameSurface1 **surface_out, mfxSyncPoint *syncp);

  FnInitEx InitEx = nullptr;
  FnClose Close = nullptr;
  FnQueryVersion QueryVersion = nullptr;
  FnSetHandle SetHandle = nullptr;
  FnSetFrameAllocator SetFrameAllocator = nullptr;
  FnSyncOperation SyncOperation = nullptr;

  FnEncQuery EncQuery = nullptr;
  FnEncQueryIOSurf EncQueryIOSurf = nullptr;
  FnEncInit EncInit = nullptr;
  FnEncReset EncReset = nullptr;
  FnEncClose EncClose = nullptr;
  FnEncGetVideoParam EncGetVideoParam = nullptr;
  FnEncEncodeFrameAsync EncEncodeFrameAsync = nullptr;

  FnDecDecodeHeader DecDecodeHeader = nullptr;
  FnDecQuery DecQuery = nullptr;
  FnDecQueryIOSurf DecQueryIOSurf = nullptr;
  FnDecInit DecInit = nullptr;
  FnDecReset DecReset = nullptr;
  FnDecClose DecClose = nullptr;
  FnDecGetVideoParam DecGetVideoParam = nullptr;
  FnDecDecodeFrameAsync DecDecodeFrameAsync = nullptr;

  ~VplRuntime() { Unload(); }

  void Unload() {
    if (dll) {
      FreeLibrary(dll);
      dll = nullptr;
    }
    InitEx = nullptr;
    Close = nullptr;
    QueryVersion = nullptr;
    SetHandle = nullptr;
    SetFrameAllocator = nullptr;
    SyncOperation = nullptr;
    EncQuery = nullptr;
    EncQueryIOSurf = nullptr;
    EncInit = nullptr;
    EncReset = nullptr;
    EncClose = nullptr;
    EncGetVideoParam = nullptr;
    EncEncodeFrameAsync = nullptr;
    DecDecodeHeader = nullptr;
    DecQuery = nullptr;
    DecQueryIOSurf = nullptr;
    DecInit = nullptr;
    DecReset = nullptr;
    DecClose = nullptr;
    DecGetVideoParam = nullptr;
    DecDecodeFrameAsync = nullptr;
  }

  bool ResolveSymbols(HMODULE mod) {
    InitEx = reinterpret_cast<FnInitEx>(GetProcAddress(mod, "MFXInitEx"));
    Close = reinterpret_cast<FnClose>(GetProcAddress(mod, "MFXClose"));
    QueryVersion = reinterpret_cast<FnQueryVersion>(
        GetProcAddress(mod, "MFXQueryVersion"));
    SetHandle = reinterpret_cast<FnSetHandle>(
        GetProcAddress(mod, "MFXVideoCORE_SetHandle"));
    SetFrameAllocator = reinterpret_cast<FnSetFrameAllocator>(
        GetProcAddress(mod, "MFXVideoCORE_SetFrameAllocator"));
    SyncOperation = reinterpret_cast<FnSyncOperation>(
        GetProcAddress(mod, "MFXVideoCORE_SyncOperation"));

    EncQuery = reinterpret_cast<FnEncQuery>(
        GetProcAddress(mod, "MFXVideoENCODE_Query"));
    EncQueryIOSurf = reinterpret_cast<FnEncQueryIOSurf>(
        GetProcAddress(mod, "MFXVideoENCODE_QueryIOSurf"));
    EncInit = reinterpret_cast<FnEncInit>(
        GetProcAddress(mod, "MFXVideoENCODE_Init"));
    EncReset = reinterpret_cast<FnEncReset>(
        GetProcAddress(mod, "MFXVideoENCODE_Reset"));
    EncClose = reinterpret_cast<FnEncClose>(
        GetProcAddress(mod, "MFXVideoENCODE_Close"));
    EncGetVideoParam = reinterpret_cast<FnEncGetVideoParam>(
        GetProcAddress(mod, "MFXVideoENCODE_GetVideoParam"));
    EncEncodeFrameAsync = reinterpret_cast<FnEncEncodeFrameAsync>(
        GetProcAddress(mod, "MFXVideoENCODE_EncodeFrameAsync"));

    DecDecodeHeader = reinterpret_cast<FnDecDecodeHeader>(
        GetProcAddress(mod, "MFXVideoDECODE_DecodeHeader"));
    DecQuery = reinterpret_cast<FnDecQuery>(
        GetProcAddress(mod, "MFXVideoDECODE_Query"));
    DecQueryIOSurf = reinterpret_cast<FnDecQueryIOSurf>(
        GetProcAddress(mod, "MFXVideoDECODE_QueryIOSurf"));
    DecInit = reinterpret_cast<FnDecInit>(
        GetProcAddress(mod, "MFXVideoDECODE_Init"));
    DecReset = reinterpret_cast<FnDecReset>(
        GetProcAddress(mod, "MFXVideoDECODE_Reset"));
    DecClose = reinterpret_cast<FnDecClose>(
        GetProcAddress(mod, "MFXVideoDECODE_Close"));
    DecGetVideoParam = reinterpret_cast<FnDecGetVideoParam>(
        GetProcAddress(mod, "MFXVideoDECODE_GetVideoParam"));
    DecDecodeFrameAsync = reinterpret_cast<FnDecDecodeFrameAsync>(
        GetProcAddress(mod, "MFXVideoDECODE_DecodeFrameAsync"));

    return InitEx && Close && QueryVersion && SetHandle && SetFrameAllocator &&
           SyncOperation && EncQuery && EncQueryIOSurf && EncInit && EncReset &&
           EncClose && EncGetVideoParam && EncEncodeFrameAsync &&
           DecDecodeHeader && DecQuery && DecQueryIOSurf && DecInit &&
           DecReset && DecClose && DecGetVideoParam && DecDecodeFrameAsync;
  }

  static std::vector<std::wstring> FindDriverStoreDllPaths() {
    std::vector<std::wstring> paths;
    const wchar_t *display_guid = L"{4d36e968-e325-11ce-bfc1-08002be10318}";
    ULONG buf_len = 0;
    if (CM_Get_Device_ID_List_SizeW(&buf_len, display_guid,
                                    CM_GETIDLIST_FILTER_CLASS |
                                        CM_GETIDLIST_FILTER_PRESENT) !=
            CR_SUCCESS ||
        buf_len == 0) {
      return paths;
    }
    std::vector<wchar_t> id_list(buf_len, 0);
    if (CM_Get_Device_ID_ListW(display_guid, id_list.data(), buf_len,
                               CM_GETIDLIST_FILTER_CLASS |
                                   CM_GETIDLIST_FILTER_PRESENT) != CR_SUCCESS) {
      return paths;
    }

    auto read_reg_str = [](HKEY key, const wchar_t *name) -> std::wstring {
      DWORD type = 0;
      DWORD cb = 0;
      if (RegQueryValueExW(key, name, nullptr, &type, nullptr, &cb) !=
              ERROR_SUCCESS ||
          cb == 0) {
        return {};
      }
      if (type != REG_SZ && type != REG_EXPAND_SZ && type != REG_MULTI_SZ) {
        return {};
      }
      std::vector<wchar_t> buf(cb / sizeof(wchar_t) + 2, 0);
      if (RegQueryValueExW(key, name, nullptr, &type,
                           reinterpret_cast<LPBYTE>(buf.data()),
                           &cb) != ERROR_SUCCESS) {
        return {};
      }
      return std::wstring(buf.data());
    };

    for (const wchar_t *dev_id = id_list.data(); *dev_id != L'\0';
         dev_id += wcslen(dev_id) + 1) {
      std::wstring id_str(dev_id);
      if (id_str.find(L"VEN_8086") == std::wstring::npos &&
          id_str.find(L"ven_8086") == std::wstring::npos) {
        continue;
      }
      DEVINST dev_inst = 0;
      if (CM_Locate_DevNodeW(&dev_inst, const_cast<DEVINSTID_W>(dev_id),
                             CM_LOCATE_DEVNODE_NORMAL) != CR_SUCCESS) {
        continue;
      }
      HKEY hkey = nullptr;
      if (CM_Open_DevNode_Key(dev_inst, KEY_READ, 0, RegDisposition_OpenExisting,
                              &hkey, CM_REGISTRY_SOFTWARE) != CR_SUCCESS ||
          !hkey) {
        continue;
      }

      // Check DriverStore directory from UserModeDriverName / OpenCLDriverName
      // or explicit Intel Media / VPL registry keys.
      const wchar_t *candidates[] = {L"IntelMediaRuntime", L"MFXPath",
                                     L"UserModeDriverName",
                                     L"OpenCLDriverName"};
      for (const wchar_t *val_name : candidates) {
        std::wstring v = read_reg_str(hkey, val_name);
        if (v.empty())
          continue;
        // Strip filename to get DriverStore folder.
        size_t slash = v.find_last_of(L"\\/");
        if (slash == std::wstring::npos)
          continue;
        std::wstring dir = v.substr(0, slash);
        std::wstring vpl_gen = dir + L"\\libmfx64-gen.dll";
        std::wstring mfx_hw = dir + L"\\libmfxhw64.dll";
        if (GetFileAttributesW(vpl_gen.c_str()) != INVALID_FILE_ATTRIBUTES) {
          paths.push_back(vpl_gen);
        }
        if (GetFileAttributesW(mfx_hw.c_str()) != INVALID_FILE_ATTRIBUTES) {
          paths.push_back(mfx_hw);
        }
      }
      RegCloseKey(hkey);
    }
    return paths;
  }

  bool Load() {
    if (dll) {
      return true;
    }

    // 1. Prefer modern Intel VPL GPU runtime (libmfx64-gen.dll) from Windows
    //    DriverStore (Gen12 Xe / Arc / Core Ultra), then fallback to standard
    //    DLL search paths and legacy libmfxhw64.dll.
    std::vector<std::wstring> candidates = FindDriverStoreDllPaths();
    candidates.push_back(L"libmfx64-gen.dll");
    candidates.push_back(L"libmfxhw64.dll");

    for (const auto &path : candidates) {
      HMODULE mod = LoadLibraryExW(path.c_str(), nullptr,
                                   LOAD_WITH_ALTERED_SEARCH_PATH);
      if (!mod) {
        mod = LoadLibraryW(path.c_str());
      }
      if (!mod) {
        continue;
      }
      if (ResolveSymbols(mod)) {
        dll = mod;
        is_vpl_gen = (path.find(L"libmfx64-gen") != std::wstring::npos);
        return true;
      }
      FreeLibrary(mod);
    }
    return false;
  }

  // Create a D3D11 hardware VPL session targeting the given adapter index
  // (0..3 -> MFX_IMPL_HARDWARE .. MFX_IMPL_HARDWARE4).
  mfxStatus CreateHardwareSession(int adapter_index, mfxSession *out_session) {
    if (!InitEx || !out_session) {
      return MFX_ERR_UNSUPPORTED;
    }
    mfxIMPL base_impl = MFX_IMPL_HARDWARE_ANY;
    switch (adapter_index) {
    case 0:
      base_impl = MFX_IMPL_HARDWARE;
      break;
    case 1:
      base_impl = MFX_IMPL_HARDWARE2;
      break;
    case 2:
      base_impl = MFX_IMPL_HARDWARE3;
      break;
    case 3:
      base_impl = MFX_IMPL_HARDWARE4;
      break;
    default:
      base_impl = MFX_IMPL_HARDWARE_ANY;
      break;
    }

    // Try modern VPL 2.0 first, then fallback to 1.35 / 1.0 for broader
    // driver compatibility across modern Gen12+ Intel GPUs.
    const mfxVersion versions[] = {{0, 2}, {35, 1}, {0, 1}};
    for (const auto &ver : versions) {
      mfxInitParam par{};
      par.Implementation = base_impl | MFX_IMPL_VIA_D3D11;
      par.Version = ver;
      par.GPUCopy = MFX_GPUCOPY_OFF;
      mfxStatus sts = InitEx(par, out_session);
      if (sts == MFX_ERR_NONE && *out_session) {
        return MFX_ERR_NONE;
      }
      if (base_impl != MFX_IMPL_HARDWARE_ANY) {
        par.Implementation = MFX_IMPL_HARDWARE_ANY | MFX_IMPL_VIA_D3D11;
        sts = InitEx(par, out_session);
        if (sts == MFX_ERR_NONE && *out_session) {
          return MFX_ERR_NONE;
        }
      }
    }
    return MFX_ERR_UNSUPPORTED;
  }
};

// Zero-copy D3D11 mfxFrameAllocator backed by real ID3D11Texture2D surfaces on
// NativeDevice::device_. Each allocated surface has its own ID3D11Texture2D
// (subresource 0) so we can hand it directly to BgraToNv12 / Nv12ToBgra /
// VideoProcessor without texture array indexing issues.
class D3D11FrameAllocator {
public:
  struct SurfaceEntry {
    ComPtr<ID3D11Texture2D> tex;
    mfxHDLPair hdl{nullptr, nullptr};
    DXGI_FORMAT dxgi_fmt = DXGI_FORMAT_NV12;
  };

  explicit D3D11FrameAllocator(ID3D11Device *dev) : device_(dev) {
    std::memset(&allocator_, 0, sizeof(allocator_));
    allocator_.pthis = this;
    allocator_.Alloc = &AllocCB;
    allocator_.Lock = &LockCB;
    allocator_.Unlock = &UnlockCB;
    allocator_.GetHDL = &GetHDLCB;
    allocator_.Free = &FreeCB;
  }

  ~D3D11FrameAllocator() { entries_.clear(); }

  mfxFrameAllocator *GetAllocator() { return &allocator_; }

  static ID3D11Texture2D *TextureFromMid(mfxMemId mid) {
    if (!mid)
      return nullptr;
    auto *entry = reinterpret_cast<SurfaceEntry *>(mid);
    return entry->tex.Get();
  }

private:
  static DXGI_FORMAT FourccToDxgi(mfxU32 fourcc) {
    switch (fourcc) {
    case MFX_FOURCC_P010:
      return DXGI_FORMAT_P010;
    case MFX_FOURCC_RGB4:
      return DXGI_FORMAT_B8G8R8A8_UNORM;
    case MFX_FOURCC_NV12:
    default:
      return DXGI_FORMAT_NV12;
    }
  }

  mfxStatus Alloc(mfxFrameAllocRequest *request,
                  mfxFrameAllocResponse *response) {
    if (!device_ || !request || !response || request->NumFrameSuggested == 0) {
      return MFX_ERR_INVALID_VIDEO_PARAM;
    }

    DXGI_FORMAT fmt = FourccToDxgi(request->Info.FourCC);
    const bool is_decode_target =
        (request->Type & MFX_MEMTYPE_FROM_DECODE) != 0 ||
        ((request->Type & MFX_MEMTYPE_VIDEO_MEMORY_DECODER_TARGET) != 0 &&
         (request->Type & MFX_MEMTYPE_FROM_ENCODE) == 0);
    UINT bind = is_decode_target
                    ? (D3D11_BIND_DECODER | D3D11_BIND_SHADER_RESOURCE)
                    : (D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE);

    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = request->Info.Width;
    desc.Height = request->Info.Height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = fmt;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = bind;
    desc.CPUAccessFlags = 0;
    desc.MiscFlags = 0;

    std::vector<mfxMemId> mids;
    mids.reserve(request->NumFrameSuggested);

    for (mfxU16 i = 0; i < request->NumFrameSuggested; ++i) {
      auto entry = std::make_unique<SurfaceEntry>();
      entry->dxgi_fmt = fmt;
      HRESULT hr =
          device_->CreateTexture2D(&desc, nullptr, entry->tex.GetAddressOf());
      if (FAILED(hr) && (bind & D3D11_BIND_SHADER_RESOURCE)) {
        // Some drivers restrict BIND_SHADER_RESOURCE on P010 / decoder targets.
        D3D11_TEXTURE2D_DESC fallback = desc;
        fallback.BindFlags = bind & ~D3D11_BIND_SHADER_RESOURCE;
        hr = device_->CreateTexture2D(&fallback, nullptr,
                                      entry->tex.GetAddressOf());
      }
      if (FAILED(hr)) {
        D3D11_TEXTURE2D_DESC fallback = desc;
        fallback.BindFlags = is_decode_target ? D3D11_BIND_DECODER
                                              : D3D11_BIND_RENDER_TARGET;
        hr = device_->CreateTexture2D(&fallback, nullptr,
                                      entry->tex.GetAddressOf());
      }
      if (FAILED(hr) || !entry->tex) {
        return MFX_ERR_MEMORY_ALLOC;
      }
      entry->hdl.first = entry->tex.Get();
      entry->hdl.second = nullptr; // subresource 0
      mids.push_back(reinterpret_cast<mfxMemId>(entry.get()));
      entries_.push_back(std::move(entry));
    }

    auto *mid_arr = new mfxMemId[mids.size()];
    std::memcpy(mid_arr, mids.data(), mids.size() * sizeof(mfxMemId));
    response->mids = mid_arr;
    response->NumFrameActual = static_cast<mfxU16>(mids.size());
    return MFX_ERR_NONE;
  }

  mfxStatus GetHDL(mfxMemId mid, mfxHDL *handle) {
    if (!mid || !handle)
      return MFX_ERR_INVALID_HANDLE;
    auto *entry = reinterpret_cast<SurfaceEntry *>(mid);
    // Intel oneVPL / MediaSDK D3D11 ABI: `handle` points directly to a
    // caller-allocated `mfxHDLPair` struct ({ID3D11Texture2D*, subresource}).
    auto *pair = reinterpret_cast<mfxHDLPair *>(handle);
    pair->first = entry->tex.Get();
    pair->second = nullptr; // subresource 0
    return MFX_ERR_NONE;
  }

  mfxStatus Free(mfxFrameAllocResponse *response) {
    if (response && response->mids) {
      delete[] response->mids;
      response->mids = nullptr;
      response->NumFrameActual = 0;
    }
    return MFX_ERR_NONE;
  }

  static mfxStatus MFX_CDECL AllocCB(mfxHDL pthis,
                                     mfxFrameAllocRequest *request,
                                     mfxFrameAllocResponse *response) {
    return static_cast<D3D11FrameAllocator *>(pthis)->Alloc(request, response);
  }
  static mfxStatus MFX_CDECL LockCB(mfxHDL, mfxMemId, mfxFrameData *) {
    return MFX_ERR_UNSUPPORTED;
  }
  static mfxStatus MFX_CDECL UnlockCB(mfxHDL, mfxMemId, mfxFrameData *) {
    return MFX_ERR_UNSUPPORTED;
  }
  static mfxStatus MFX_CDECL GetHDLCB(mfxHDL pthis, mfxMemId mid,
                                      mfxHDL *handle) {
    return static_cast<D3D11FrameAllocator *>(pthis)->GetHDL(mid, handle);
  }
  static mfxStatus MFX_CDECL FreeCB(mfxHDL pthis,
                                    mfxFrameAllocResponse *response) {
    return static_cast<D3D11FrameAllocator *>(pthis)->Free(response);
  }

  ID3D11Device *device_ = nullptr;
  mfxFrameAllocator allocator_{};
  std::vector<std::unique_ptr<SurfaceEntry>> entries_;
};

// Find DXGI adapter index (0..N) for a given LUID so MFX_IMPL_HARDWARE* maps
// accurately on multi-GPU laptops (e.g. Intel iGPU + NVIDIA/AMD dGPU).
static inline int FindDxgiAdapterIndex(int64_t luid) {
  if (luid == 0)
    return 0;
  ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory) {
    return 0;
  }
  for (UINT i = 0; i < 16; ++i) {
    ComPtr<IDXGIAdapter1> adapter;
    if (factory->EnumAdapters1(i, &adapter) == DXGI_ERROR_NOT_FOUND) {
      break;
    }
    DXGI_ADAPTER_DESC1 desc{};
    if (SUCCEEDED(adapter->GetDesc1(&desc))) {
      int64_t cur =
          (static_cast<int64_t>(desc.AdapterLuid.HighPart) << 32) |
          static_cast<uint32_t>(desc.AdapterLuid.LowPart);
      if (cur == luid) {
        return static_cast<int>(i);
      }
    }
  }
  return 0;
}

} // namespace qsv_vpl

#endif // QSV_VPL_COMMON_H
