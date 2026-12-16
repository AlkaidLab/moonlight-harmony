#pragma once
// Minimal N-API surface for the host test of the USB/IP glue
// (usbip_napi_test.cpp provides every function). It is not an SDK ABI
// check; the server transport test only needs the header to exist.
#include <cstddef>
#include <cstdint>

using napi_env = void *;
using napi_value = void *;
using napi_callback_info = void *;
using napi_threadsafe_function = void *;

enum napi_status : int { napi_ok = 0, napi_generic_failure = 1, napi_closing = 10 };
enum napi_threadsafe_function_call_mode : int { napi_tsfn_blocking = 0, napi_tsfn_nonblocking = 1 };
enum napi_threadsafe_function_release_mode : int { napi_tsfn_release = 0 };
enum napi_property_attributes : int { napi_default = 0 };

constexpr size_t NAPI_AUTO_LENGTH = static_cast<size_t>(-1);

using napi_callback = napi_value (*)(napi_env, napi_callback_info);
using napi_finalize = void (*)(napi_env, void *, void *);
using napi_threadsafe_function_call_js = void (*)(napi_env, napi_value, void *, void *);

struct napi_property_descriptor {
    const char *utf8name;
    napi_value name;
    napi_callback method;
    napi_callback getter;
    napi_callback setter;
    napi_value value;
    napi_property_attributes attributes;
    void *data;
};

#define NAPI_EXTERN extern "C"

NAPI_EXTERN napi_status napi_create_object(napi_env env, napi_value *result);
NAPI_EXTERN napi_status napi_create_string_utf8(napi_env env, const char *str, size_t length,
                                                napi_value *result);
NAPI_EXTERN napi_status napi_create_int64(napi_env env, int64_t value, napi_value *result);
NAPI_EXTERN napi_status napi_get_undefined(napi_env env, napi_value *result);
NAPI_EXTERN napi_status napi_get_named_property(napi_env env, napi_value object,
                                                const char *utf8Name, napi_value *result);
NAPI_EXTERN napi_status napi_set_named_property(napi_env env, napi_value object,
                                                const char *utf8Name, napi_value value);
NAPI_EXTERN napi_status napi_get_value_int32(napi_env env, napi_value value, int32_t *result);
NAPI_EXTERN napi_status napi_get_value_string_utf8(napi_env env, napi_value value, char *buf,
                                                   size_t bufsize, size_t *result);
NAPI_EXTERN napi_status napi_get_cb_info(napi_env env, napi_callback_info info, size_t *argc,
                                         napi_value *argv, napi_value *thisArg, void **data);
NAPI_EXTERN napi_status napi_call_function(napi_env env, napi_value recv, napi_value func,
                                           size_t argc, const napi_value *argv,
                                           napi_value *result);
NAPI_EXTERN napi_status napi_define_properties(napi_env env, napi_value object, size_t count,
                                               const napi_property_descriptor *properties);
NAPI_EXTERN napi_status napi_create_threadsafe_function(
    napi_env env, napi_value func, napi_value asyncResource, napi_value asyncResourceName,
    size_t maxQueueSize, size_t initialThreadCount, void *threadFinalizeData,
    napi_finalize threadFinalizeCb, void *context, napi_threadsafe_function_call_js callJsCb,
    napi_threadsafe_function *result);
NAPI_EXTERN napi_status napi_call_threadsafe_function(napi_threadsafe_function tsfn, void *data,
                                                      napi_threadsafe_function_call_mode mode);
NAPI_EXTERN napi_status napi_release_threadsafe_function(
    napi_threadsafe_function tsfn, napi_threadsafe_function_release_mode mode);
