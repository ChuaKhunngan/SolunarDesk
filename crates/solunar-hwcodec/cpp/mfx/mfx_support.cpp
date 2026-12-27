// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#if defined(_M_IX86) || defined(_M_X64)
#include "qsv_vpl_common.h"

#include <dxgi.h>
#include <wrl/client.h>

#define LOG_MODULE "MFX_SUPPORT"
#include "log.h"

extern "C" {

int64_t qsv_find_intel_adapter_luid(char *desc_buf, int desc_buf_len) noexcept {
  if (desc_buf && desc_buf_len > 0) {
    desc_buf[0] = '\0';
  }
  try {
    Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory) {
      return 0;
    }
    for (UINT i = 0;; ++i) {
      Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
      if (factory->EnumAdapters1(i, &adapter) == DXGI_ERROR_NOT_FOUND) {
        break;
      }
      if (!adapter) {
        continue;
      }
      DXGI_ADAPTER_DESC1 desc{};
      if (FAILED(adapter->GetDesc1(&desc))) {
        continue;
      }
      if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) {
        continue;
      }
      if (desc.VendorId == 0x8086) {
        if (desc_buf && desc_buf_len > 0) {
          int written = WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1,
                                            desc_buf, desc_buf_len, nullptr,
                                            nullptr);
          if (written <= 0) {
            desc_buf[0] = '\0';
          }
        }
        return (((int64_t)desc.AdapterLuid.HighPart << 32) |
                (uint32_t)desc.AdapterLuid.LowPart);
      }
    }
  } catch (...) {
  }
  return 0;
}

int mfx_driver_support() noexcept {
  // Never let an exception escape this extern "C" boundary.
  try {
    qsv_vpl::VplRuntime rt;
    if (!rt.Load()) {
      return -1;
    }
    mfxSession session = nullptr;
    mfxStatus sts = rt.CreateHardwareSession(0, &session);
    if (sts == MFX_ERR_NONE && session) {
      rt.Close(session);
      return 0;
    }
    return -1;
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("mfx_driver_support exception: ") + e.what());
  } catch (...) {
    LOG_ERROR(std::string("mfx_driver_support unknown exception"));
  }
  return -1;
}

} // extern "C"
#else
#include <stdint.h>
extern "C" int64_t qsv_find_intel_adapter_luid(char *desc_buf,
                                               int desc_buf_len) noexcept {
  if (desc_buf && desc_buf_len > 0) {
    desc_buf[0] = '\0';
  }
  return 0;
}
extern "C" int mfx_driver_support() noexcept { return -1; }
#endif
