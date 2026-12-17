/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * easytier_napi.h - NAPI bridge for the EasyTier strict direct runtime.
 *
 * EasyTier itself lives in libeasytier_ffi.so (built from the AlkaidLab
 * EasyTier strict branch). The library is loaded lazily with dlopen so a
 * build without the .so keeps the rest of the app working; the JS side
 * reports the feature as unavailable.
 */

#ifndef EASYTIER_NAPI_H
#define EASYTIER_NAPI_H

#include <napi/native_api.h>

#ifdef __cplusplus
extern "C" {
#endif

void EasyTierNapi_Init(napi_env env, napi_value exports);

#ifdef __cplusplus
}
#endif

#endif // EASYTIER_NAPI_H
