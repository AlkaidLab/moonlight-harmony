/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * easytier_napi.cpp - NAPI glue for EasyTier strict direct connections.
 *
 * The Rust EasyTier core is loaded from libeasytier_ffi.so at runtime. The
 * exported C ABI is intentionally tiny:
 *   run_network_instance(config)
 *   delete_network_instance(names, count)
 *   collect_network_infos(infos, max)
 *   free_string / get_error_msg
 *
 * The enrollment proof (X25519 + HMAC-SHA256) is implemented here with the
 * OpenSSL already linked into the module, so ArkTS does not need to handle
 * raw private key material through a JSI crypto layer.
 */

#define LOG_TAG "EasyTierNapi"
#include "easytier_napi.h"

#include <dlfcn.h>
#include <link.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>

#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include <hilog/log.h>
#include <napi/native_api.h>

#define LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)

namespace {

// Keep this in sync with easytier-contrib/easytier-ffi/src/types.rs.
struct KeyValuePair {
    const char *key;
    const char *value;
};

using RunInstanceFn = int32_t (*)(const char *);
using DeleteInstancesFn = int32_t (*)(const char *const *, size_t);
using CollectInfosFn = int32_t (*)(KeyValuePair *, size_t);
using FreeStringFn = void (*)(const char *);
using GetErrorFn = void (*)(const char **);

struct Api {
    void *handle = nullptr;
    RunInstanceFn run = nullptr;
    DeleteInstancesFn remove = nullptr;
    CollectInfosFn collect = nullptr;
    FreeStringFn freeString = nullptr;
    GetErrorFn getError = nullptr;
};

std::mutex g_mutex;
Api g_api;
bool g_loadAttempted = false;
bool g_loaded = false;

struct SiblingSearch {
    std::string path;
};

int findSiblingModule(struct dl_phdr_info *info, size_t, void *data) {
    auto *search = static_cast<SiblingSearch *>(data);
    const char *name = info->dlpi_name;
    if (name == nullptr) {
        return 0;
    }
    if (strstr(name, "libmoonlight_nativelib.so") == nullptr) {
        return 0;
    }
    std::string full(name);
    const size_t slash = full.find_last_of('/');
    if (slash == std::string::npos) {
        return 0;
    }
    search->path = full.substr(0, slash + 1) + "libeasytier_ffi.so";
    return 1;
}

bool ensureApi() {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_loadAttempted) {
        return g_loaded;
    }
    g_loadAttempted = true;

    // The library is packaged in libs/arm64-v8a. RTLD_LOCAL keeps EasyTier's
    // symbols out of the global namespace; all access is through dlsym.
    g_api.handle = dlopen("libeasytier_ffi.so", RTLD_NOW | RTLD_LOCAL);
    if (g_api.handle == nullptr) {
        LOGW("dlopen(libeasytier_ffi.so) failed: %{public}s", dlerror());
        // HarmonyOS may not expose the app's native library directory in the
        // default dlopen namespace. Find the directory of this NAPI module and
        // load the sibling .so by absolute path.
        SiblingSearch search;
        dl_iterate_phdr(findSiblingModule, &search);
        if (!search.path.empty()) {
            g_api.handle = dlopen(search.path.c_str(), RTLD_NOW | RTLD_LOCAL);
            if (g_api.handle != nullptr) {
                LOGI("Loaded EasyTier from %{public}s", search.path.c_str());
            } else {
                LOGW("dlopen(%{public}s) failed: %{public}s", search.path.c_str(), dlerror());
            }
        }
    }
    if (g_api.handle == nullptr) {
        return false;
    }

    g_api.run = reinterpret_cast<RunInstanceFn>(dlsym(g_api.handle, "run_network_instance"));
    g_api.remove = reinterpret_cast<DeleteInstancesFn>(dlsym(g_api.handle, "delete_network_instance"));
    g_api.collect = reinterpret_cast<CollectInfosFn>(dlsym(g_api.handle, "collect_network_infos"));
    g_api.freeString = reinterpret_cast<FreeStringFn>(dlsym(g_api.handle, "free_string"));
    g_api.getError = reinterpret_cast<GetErrorFn>(dlsym(g_api.handle, "get_error_msg"));
    if (g_api.run == nullptr || g_api.remove == nullptr || g_api.collect == nullptr ||
        g_api.freeString == nullptr || g_api.getError == nullptr) {
        LOGE("libeasytier_ffi.so is missing required C ABI symbols");
        dlclose(g_api.handle);
        g_api = Api{};
        return false;
    }
    g_loaded = true;
    LOGI("EasyTier FFI loaded");
    return true;
}

std::string lastErrorLocked() {
    if (g_api.getError == nullptr) {
        return "";
    }
    const char *raw = nullptr;
    g_api.getError(&raw);
    std::string result = raw != nullptr ? raw : "";
    if (raw != nullptr && g_api.freeString != nullptr) {
        g_api.freeString(raw);
    }
    return result;
}

bool getStringArg(napi_env env, napi_value value, std::string &out) {
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        return false;
    }
    if (length > 1024 * 1024) {
        return false;
    }
    // napi_get_value_string_utf8 writes length + 1 bytes (including NUL).
    // Never write past std::string::size(); use a vector with explicit space.
    std::vector<char> buffer(length + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, buffer.data(), buffer.size(), &copied) != napi_ok) {
        return false;
    }
    out.assign(buffer.data(), copied);
    return true;
}

napi_value makeString(napi_env env, const std::string &value) {
    napi_value result = nullptr;
    napi_create_string_utf8(env, value.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value makeBool(napi_env env, bool value) {
    napi_value result = nullptr;
    napi_get_boolean(env, value, &result);
    return result;
}

napi_value makeInt32(napi_env env, int32_t value) {
    napi_value result = nullptr;
    napi_create_int32(env, value, &result);
    return result;
}

void hexEncode(const uint8_t *data, size_t length, std::string &out) {
    static const char *digits = "0123456789abcdef";
    out.clear();
    out.reserve(length * 2);
    for (size_t i = 0; i < length; ++i) {
        out.push_back(digits[data[i] >> 4]);
        out.push_back(digits[data[i] & 0x0f]);
    }
}

bool hexDecode(const std::string &text, uint8_t *out, size_t expected) {
    if (text.size() != expected * 2) {
        return false;
    }
    for (size_t i = 0; i < expected; ++i) {
        const char hi = text[i * 2];
        const char lo = text[i * 2 + 1];
        const int high = hi >= '0' && hi <= '9' ? hi - '0'
                                             : (hi >= 'a' && hi <= 'f' ? hi - 'a' + 10 : -1);
        const int low = lo >= '0' && lo <= '9' ? lo - '0'
                                               : (lo >= 'a' && lo <= 'f' ? lo - 'a' + 10 : -1);
        if (high < 0 || low < 0) {
            return false;
        }
        out[i] = static_cast<uint8_t>((high << 4) | low);
    }
    return true;
}

void jsonEscape(const std::string &value, std::string &out) {
    for (char c : value) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) < 0x20) {
                    char buffer[8];
                    snprintf(buffer, sizeof(buffer), "\\u%04x", static_cast<unsigned char>(c));
                    out += buffer;
                } else {
                    out.push_back(c);
                }
        }
    }
}

napi_value Available(napi_env env, napi_callback_info) {
    return makeBool(env, ensureApi());
}

napi_value RunInstance(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string config;
    if (argc < 1 || !getStringArg(env, args[0], config)) {
        napi_throw_error(env, nullptr, "easytierRunInstance: config must be a string");
        return nullptr;
    }
    if (!ensureApi()) {
        return makeInt32(env, -1);
    }
    std::lock_guard<std::mutex> lock(g_mutex);
    const int32_t result = g_api.run(config.c_str());
    if (result != 0) {
        LOGW("run_network_instance failed: %{public}s", lastErrorLocked().c_str());
    }
    return makeInt32(env, result);
}

napi_value CollectNetworkInfo(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t requested = 16;
    if (argc >= 1) {
        napi_get_value_int32(env, args[0], &requested);
    }
    if (requested < 1) {
        requested = 1;
    }
    if (requested > 64) {
        requested = 64;
    }
    if (!ensureApi()) {
        return makeString(env, "");
    }

    std::vector<KeyValuePair> infos(static_cast<size_t>(requested));
    int32_t count = 0;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        count = g_api.collect(infos.data(), static_cast<size_t>(requested));
        if (count < 0) {
            LOGW("collect_network_infos failed: %{public}s", lastErrorLocked().c_str());
            return makeString(env, "");
        }
    }

    std::string json = "{\"map\":{";
    bool first = true;
    for (int32_t i = 0; i < count; ++i) {
        if (infos[i].key == nullptr || infos[i].value == nullptr) {
            continue;
        }
        if (!first) {
            json.push_back(',');
        }
        first = false;
        std::string escaped;
        jsonEscape(infos[i].key, escaped);
        json += "\"";
        json += escaped;
        json += "\":";
        json += infos[i].value;
    }
    json += "}}";

    std::lock_guard<std::mutex> lock(g_mutex);
    for (int32_t i = 0; i < count; ++i) {
        if (infos[i].key != nullptr) {
            g_api.freeString(infos[i].key);
        }
        if (infos[i].value != nullptr) {
            g_api.freeString(infos[i].value);
        }
    }
    return makeString(env, json);
}

napi_value DeleteInstance(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string name;
    if (argc < 1 || !getStringArg(env, args[0], name)) {
        napi_throw_error(env, nullptr, "easytierDeleteInstance: name must be a string");
        return nullptr;
    }
    if (!ensureApi()) {
        return makeInt32(env, -1);
    }
    std::lock_guard<std::mutex> lock(g_mutex);
    const char *names[1] = {name.c_str()};
    const int32_t result = g_api.remove(names, 1);
    if (result != 0) {
        LOGW("delete_network_instance failed: %{public}s", lastErrorLocked().c_str());
    }
    return makeInt32(env, result);
}

napi_value GetLastError(napi_env env, napi_callback_info) {
    if (!ensureApi()) {
        return makeString(env, "EasyTier native library unavailable");
    }
    std::lock_guard<std::mutex> lock(g_mutex);
    return makeString(env, lastErrorLocked());
}

// Generates a raw X25519 device key pair. EasyTier consumes the raw 32-byte
// private scalar (base64 in TOML) and the raw public key.
napi_value GenerateDeviceKey(napi_env env, napi_callback_info) {
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_X25519, nullptr);
    EVP_PKEY *key = nullptr;
    if (ctx == nullptr || EVP_PKEY_keygen_init(ctx) <= 0 || EVP_PKEY_keygen(ctx, &key) <= 0) {
        EVP_PKEY_CTX_free(ctx);
        napi_throw_error(env, nullptr, "X25519 key generation failed");
        return nullptr;
    }
    EVP_PKEY_CTX_free(ctx);

    uint8_t secret[32] = {0};
    uint8_t pub[32] = {0};
    size_t secretLength = sizeof(secret);
    size_t pubLength = sizeof(pub);
    if (EVP_PKEY_get_raw_private_key(key, secret, &secretLength) <= 0 ||
        EVP_PKEY_get_raw_public_key(key, pub, &pubLength) <= 0) {
        EVP_PKEY_free(key);
        OPENSSL_cleanse(secret, sizeof(secret));
        napi_throw_error(env, nullptr, "X25519 key export failed");
        return nullptr;
    }
    EVP_PKEY_free(key);

    std::string secretHex;
    std::string publicHex;
    hexEncode(secret, secretLength, secretHex);
    hexEncode(pub, pubLength, publicHex);
    OPENSSL_cleanse(secret, sizeof(secret));

    std::string json = "{\"privateKeyHex\":\"" + secretHex + "\",\"publicKeyHex\":\"" + publicHex + "\"}";
    OPENSSL_cleanse(secretHex.data(), secretHex.size());
    return makeString(env, json);
}

// proof = HMAC-SHA256(X25519(private, hostEphemeral),
//                     "SUNSHINE-VPLUS-LAN-ENROLL-V1\0" || challenge || hostPub || clientPub)
napi_value CreateProof(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string challengeHex;
    std::string hostPublicHex;
    std::string privateKeyHex;
    std::string publicKeyHex;
    if (argc < 4 || !getStringArg(env, args[0], challengeHex) ||
        !getStringArg(env, args[1], hostPublicHex) || !getStringArg(env, args[2], privateKeyHex) ||
        !getStringArg(env, args[3], publicKeyHex)) {
        napi_throw_error(env, nullptr, "easytierCreateProof: four hex strings required");
        return nullptr;
    }

    uint8_t challenge[32] = {0};
    uint8_t hostPublic[32] = {0};
    uint8_t privateKey[32] = {0};
    uint8_t publicKey[32] = {0};
    if (!hexDecode(challengeHex, challenge, sizeof(challenge)) ||
        !hexDecode(hostPublicHex, hostPublic, sizeof(hostPublic)) ||
        !hexDecode(privateKeyHex, privateKey, sizeof(privateKey)) ||
        !hexDecode(publicKeyHex, publicKey, sizeof(publicKey))) {
        napi_throw_error(env, nullptr, "easytierCreateProof: invalid hex input");
        return nullptr;
    }

    EVP_PKEY *privateKeyPkey = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, nullptr, privateKey,
                                                            sizeof(privateKey));
    EVP_PKEY *hostPkey = EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, nullptr, hostPublic,
                                                     sizeof(hostPublic));
    EVP_PKEY_CTX *deriveContext = privateKeyPkey != nullptr
        ? EVP_PKEY_CTX_new(privateKeyPkey, nullptr) : nullptr;
    uint8_t derivedPublic[32] = {0};
    size_t derivedPublicLength = sizeof(derivedPublic);
    uint8_t shared[32] = {0};
    size_t sharedLength = sizeof(shared);
    bool ok = privateKeyPkey != nullptr && hostPkey != nullptr && deriveContext != nullptr &&
        EVP_PKEY_get_raw_public_key(privateKeyPkey, derivedPublic, &derivedPublicLength) > 0 &&
        CRYPTO_memcmp(derivedPublic, publicKey, sizeof(publicKey)) == 0 &&
        EVP_PKEY_derive_init(deriveContext) > 0 &&
        EVP_PKEY_derive_set_peer(deriveContext, hostPkey) > 0 &&
        EVP_PKEY_derive(deriveContext, shared, &sharedLength) > 0 && sharedLength == 32;
    EVP_PKEY_CTX_free(deriveContext);
    EVP_PKEY_free(hostPkey);
    EVP_PKEY_free(privateKeyPkey);
    OPENSSL_cleanse(privateKey, sizeof(privateKey));
    OPENSSL_cleanse(derivedPublic, sizeof(derivedPublic));
    if (!ok) {
        OPENSSL_cleanse(shared, sizeof(shared));
        napi_throw_error(env, nullptr, "easytierCreateProof: device key mismatch");
        return nullptr;
    }

    // Android uses label bytes plus one terminating NUL. The implicit array
    // terminator provides exactly that, so no explicit \0 here.
    static const char label[] = "SUNSHINE-VPLUS-LAN-ENROLL-V1";
    std::vector<uint8_t> message;
    message.reserve(sizeof(label) + sizeof(challenge) + sizeof(hostPublic) + sizeof(publicKey));
    message.insert(message.end(), label, label + sizeof(label));
    message.insert(message.end(), challenge, challenge + sizeof(challenge));
    message.insert(message.end(), hostPublic, hostPublic + sizeof(hostPublic));
    message.insert(message.end(), publicKey, publicKey + sizeof(publicKey));

    uint8_t digest[EVP_MAX_MD_SIZE] = {0};
    unsigned int digestLength = 0;
    ok = HMAC(EVP_sha256(), shared, static_cast<int>(sharedLength), message.data(), message.size(),
              digest, &digestLength) != nullptr && digestLength == 32;
    OPENSSL_cleanse(shared, sizeof(shared));
    if (!ok) {
        napi_throw_error(env, nullptr, "easytierCreateProof: HMAC failed");
        return nullptr;
    }

    std::string proofHex;
    hexEncode(digest, digestLength, proofHex);
    OPENSSL_cleanse(digest, sizeof(digest));
    return makeString(env, proofHex);
}

napi_value ParseConfig(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string config;
    if (argc < 1 || !getStringArg(env, args[0], config)) {
        napi_throw_error(env, nullptr, "easytierParseConfig: config must be a string");
        return nullptr;
    }
    if (!ensureApi()) {
        return makeInt32(env, -1);
    }
    using ParseFn = int32_t (*)(const char *);
    static ParseFn parse = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        if (parse == nullptr) {
            parse = reinterpret_cast<ParseFn>(dlsym(g_api.handle, "parse_config"));
        }
    }
    if (parse == nullptr) {
        return makeInt32(env, -1);
    }
    const int32_t result = parse(config.c_str());
    if (result != 0) {
        std::lock_guard<std::mutex> lock(g_mutex);
        LOGW("parse_config failed: %{public}s", lastErrorLocked().c_str());
    }
    return makeInt32(env, result);
}

} // namespace

void EasyTierNapi_Init(napi_env env, napi_value exports) {
    napi_property_descriptor descriptors[] = {
        {"easytierAvailable", nullptr, Available, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"easytierParseConfig", nullptr, ParseConfig, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"easytierRunInstance", nullptr, RunInstance, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"easytierCollectNetworkInfo", nullptr, CollectNetworkInfo, nullptr, nullptr, nullptr, napi_default,
         nullptr},
        {"easytierDeleteInstance", nullptr, DeleteInstance, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"easytierGetLastError", nullptr, GetLastError, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"easytierGenerateDeviceKey", nullptr, GenerateDeviceKey, nullptr, nullptr, nullptr, napi_default,
         nullptr},
        {"easytierCreateProof", nullptr, CreateProof, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
    LOGI("EasyTier NAPI initialized");
}
