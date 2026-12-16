// SPDX-License-Identifier: MIT
// Native Darwin (macOS 27+ Apple Silicon) Wine UnixLib for FEX-Emu.
// Enables per-thread hardware TSO via thread_set_x86_64_compat(1) and keeps
// TSO enabled by default to avoid costly per-syscall toggle overhead.
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mach/mach_traps.h>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <type_traits>
#include <unistd.h>

#include "FEXUnixLib.h"

template<typename Enum>
[[nodiscard]]
constexpr std::underlying_type_t<Enum> ToUnderlying(Enum e) noexcept {
  return static_cast<std::underlying_type_t<Enum>>(e);
}

using NTSTATUS = int32_t;
using unixlib_entry_t = NTSTATUS (*)(void*);

constexpr NTSTATUS STATUS_SUCCESS = 0;
constexpr NTSTATUS STATUS_NOT_SUPPORTED = static_cast<NTSTATUS>(0xC00000BB);
constexpr NTSTATUS STATUS_INTERNAL_ERROR = static_cast<NTSTATUS>(0xC00000E5);

static NTSTATUS FEXUnixLib_SetHardwareTSOControlHandler(void* _Args) {
  auto Args = reinterpret_cast<const FEXUnixLib_SetHardwareTSOControlArgs*>(_Args);
  static const bool allow_disable = []() {
    const char* v = std::getenv("AMPHORA_TSO_TOGGLE");
    return v && std::strcmp(v, "1") == 0;
  }();
  if (Args->Enable) {
    return thread_set_x86_64_compat(1) == KERN_SUCCESS ? STATUS_SUCCESS : STATUS_NOT_SUPPORTED;
  }
  if (allow_disable) {
    thread_set_x86_64_compat(0);
  }
  return STATUS_SUCCESS;
}

static NTSTATUS FEXUnixLib_SetKernelUnalignedAtomicControlHandler(void*) {
  return STATUS_NOT_SUPPORTED;
}

static NTSTATUS FEXUnixLib_MadviseHandler(void* _Args) {
  auto Args = reinterpret_cast<const FEXUnixLib_Madvise*>(_Args);
  return madvise(const_cast<void*>(Args->Addr), Args->Size, Args->Advise) == 0 ? STATUS_SUCCESS : STATUS_INTERNAL_ERROR;
}

static NTSTATUS FEXUnixLib_SetVMANameHandler(void*) {
  return STATUS_SUCCESS;
}

static NTSTATUS FEXUnixLib_GetSHMStatsVMAHandler(void* _Args) {
  auto Args = reinterpret_cast<FEXUnixLib_GetSHMStatsVMA*>(_Args);
  if (Args->SHMBase != nullptr) {
    return STATUS_SUCCESS;
  }
  // Pre-allocate anonymous shared buffer (avoids macOS ftruncate-on-shm_open limit >38 threads)
  uint32_t alloc_size = Args->MapSize > (4u << 20) ? Args->MapSize : (4u << 20);
  if (alloc_size > Args->MaxSize) alloc_size = Args->MaxSize;
  void* base = mmap(nullptr, Args->MaxSize, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
  if (base == MAP_FAILED) return STATUS_INTERNAL_ERROR;
  void* rw = mmap(base, alloc_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
  if (rw == MAP_FAILED) {
    munmap(base, Args->MaxSize);
    return STATUS_INTERNAL_ERROR;
  }
  Args->SHMBase = base;
  return STATUS_SUCCESS;
}

static NTSTATUS FEXUnixLib_DeleteSHMStatsFileHandler(void*) {
  return STATUS_SUCCESS;
}

static NTSTATUS FEXUnixLib_MapFileHandler(void* _Args) {
  auto Args = reinterpret_cast<FEXUnixLib_MapFile*>(_Args);
  Args->Result = mmap(nullptr, Args->MapSize, PROT_READ, MAP_SHARED, Args->FD, 0);
  close(Args->FD);
  if (Args->Result == MAP_FAILED) {
    Args->Result = nullptr;
    return STATUS_INTERNAL_ERROR;
  }
  return STATUS_SUCCESS;
}

static NTSTATUS FEXUnixLib_GetPIDHandler(void* _Args) {
  auto Args = reinterpret_cast<FEXUnixLib_GetPID*>(_Args);
  Args->Result = ::getpid();
  return STATUS_SUCCESS;
}

static NTSTATUS FEXUnixLib_CheckSupportsTPIDRRO_CPUHandler(void* _Args) {
  auto Args = reinterpret_cast<FEXUnixLib_CheckSupportsTPIDRRO_CPU*>(_Args);
  Args->Result = 0;
  return STATUS_SUCCESS;
}

extern "C" const unixlib_entry_t __wine_unix_call_funcs[] = {
  FEXUnixLib_SetHardwareTSOControlHandler,
  FEXUnixLib_SetKernelUnalignedAtomicControlHandler,
  FEXUnixLib_MadviseHandler,
  FEXUnixLib_SetVMANameHandler,
  FEXUnixLib_GetSHMStatsVMAHandler,
  FEXUnixLib_DeleteSHMStatsFileHandler,
  FEXUnixLib_MapFileHandler,
  FEXUnixLib_GetPIDHandler,
  FEXUnixLib_CheckSupportsTPIDRRO_CPUHandler,
};

static_assert(sizeof(__wine_unix_call_funcs) / sizeof(__wine_unix_call_funcs[0]) == ToUnderlying(FEXUnixLibFunctions::MAX));
