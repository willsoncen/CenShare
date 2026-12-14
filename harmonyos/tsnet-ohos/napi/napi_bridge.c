#include <napi/native_api.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void (*fn_set_ifaces)(const char*);
typedef void (*fn_start)(const char*, const char*, const char*, const char*, int);
typedef void (*fn_stop)(void);
typedef char* (*fn_status_json)(void);
typedef void (*fn_free)(char*);

static void* g_handle = NULL;
static char g_dl_err[512] = {0};
static fn_set_ifaces p_set_ifaces = NULL;
static fn_start p_start = NULL;
static fn_stop p_stop = NULL;
static fn_status_json p_status_json = NULL;
static fn_free p_free = NULL;

static int ensure_loaded(void) {
    if (g_handle != NULL && p_start != NULL) {
        return 1;
    }
    g_handle = dlopen("libtsnet.so", RTLD_LAZY | RTLD_GLOBAL);
    if (!g_handle) {
        const char* e = dlerror();
        snprintf(g_dl_err, sizeof(g_dl_err), "dlopen libtsnet.so failed: %s", e ? e : "unknown");
        return 0;
    }
    p_set_ifaces = (fn_set_ifaces)dlsym(g_handle, "TsnetSetInterfaces");
    p_start = (fn_start)dlsym(g_handle, "TsnetStart");
    p_stop = (fn_stop)dlsym(g_handle, "TsnetStop");
    p_status_json = (fn_status_json)dlsym(g_handle, "TsnetStatusJson");
    p_free = (fn_free)dlsym(g_handle, "TsnetFree");
    if (!p_start || !p_status_json) {
        const char* e = dlerror();
        snprintf(g_dl_err, sizeof(g_dl_err), "dlsym failed: %s", e ? e : "missing symbol");
        return 0;
    }
    g_dl_err[0] = '\0';
    return 1;
}

static char* get_utf8_arg(napi_env env, napi_value val) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, val, NULL, 0, &len) != napi_ok) {
        return NULL;
    }
    char* buf = (char*)malloc(len + 1);
    if (!buf) return NULL;
    size_t copied = 0;
    napi_get_value_string_utf8(env, val, buf, len + 1, &copied);
    buf[copied] = '\0';
    return buf;
}

static napi_value SetInterfaces(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, NULL, NULL);
    if (argc >= 1 && ensure_loaded() && p_set_ifaces) {
        char* json = get_utf8_arg(env, args[0]);
        if (json) {
            p_set_ifaces(json);
            free(json);
        }
    }
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

static napi_value Start(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5];
    napi_get_cb_info(env, info, &argc, args, NULL, NULL);
    if (argc >= 5 && ensure_loaded() && p_start) {
        char* stateDir = get_utf8_arg(env, args[0]);
        char* hostname = get_utf8_arg(env, args[1]);
        char* authKey = get_utf8_arg(env, args[2]);
        char* controlURL = get_utf8_arg(env, args[3]);
        int32_t port = 53317;
        napi_get_value_int32(env, args[4], &port);
        p_start(stateDir, hostname, authKey, controlURL, (int)port);
        if (stateDir) free(stateDir);
        if (hostname) free(hostname);
        if (authKey) free(authKey);
        if (controlURL) free(controlURL);
    }
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

static napi_value Stop(napi_env env, napi_callback_info info) {
    (void)info;
    if (g_handle && p_stop) {
        p_stop();
    }
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

static void write_json_escaped(char* dst, size_t dst_size, const char* src) {
    if (!dst || dst_size == 0) return;
    size_t j = 0;
    for (size_t i = 0; src && src[i] != '\0' && j + 2 < dst_size; ++i) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (j + 3 >= dst_size) break;
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c == '\n' || c == '\r' || c == '\t') {
            dst[j++] = ' ';
        } else if (c >= 0x20) {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static napi_value StatusJson(napi_env env, napi_callback_info info) {
    (void)info;
    napi_value res;
    if (!ensure_loaded() || !p_status_json) {
        char escaped[512];
        write_json_escaped(escaped, sizeof(escaped),
                           g_dl_err[0] ? g_dl_err : "libtsnet.so not loaded");
        char errJson[640];
        snprintf(errJson, sizeof(errJson), "{\"state\":\"error\",\"error\":\"%s\"}", escaped);
        napi_create_string_utf8(env, errJson, strlen(errJson), &res);
        return res;
    }
    char* json = p_status_json();
    if (json) {
        napi_create_string_utf8(env, json, strlen(json), &res);
        if (p_free) p_free(json);
    } else {
        napi_create_string_utf8(env, "{\"state\":\"stopped\"}", NAPI_AUTO_LENGTH, &res);
    }
    return res;
}

static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"setInterfaces", NULL, SetInterfaces, NULL, NULL, NULL, napi_default, NULL},
        {"start", NULL, Start, NULL, NULL, NULL, napi_default, NULL},
        {"stop", NULL, Stop, NULL, NULL, NULL, napi_default, NULL},
        {"statusJson", NULL, StatusJson, NULL, NULL, NULL, napi_default, NULL},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module tsnetModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = NULL,
    .nm_register_func = Init,
    .nm_modname = "tsnet_napi",
    .nm_priv = NULL,
    .reserved = {0},
};

__attribute__((constructor)) void RegisterTsnetModule(void) {
    napi_module_register(&tsnetModule);
}
