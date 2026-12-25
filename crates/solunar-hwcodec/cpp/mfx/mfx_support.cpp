#if defined(_M_IX86) || defined(_M_X64)
#include "qsv_vpl_common.h"

#define LOG_MODULE "MFX_SUPPORT"
#include "log.h"

extern "C" {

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
extern "C" int mfx_driver_support() noexcept { return -1; }
#endif
