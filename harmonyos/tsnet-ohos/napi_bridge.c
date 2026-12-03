#include <napi/native_api.h>
#include <stdlib.h>
#include <string.h>
#include "libtsnet.h"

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
    if (argc >= 1) {
        char* json = get_utf8_arg(env, args[0]);
        if (json) {
            TsnetSetInterfaces(json);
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
    if (argc >= 5) {
        char* stateDir = get_utf8_arg(env, args[0]);
        char* hostname = get_utf8_arg(env, args[1]);
        char* authKey = get_utf8_arg(env, args[2]);
        char* controlURL = get_utf8_arg(env, args[3]);
        int32_t port = 53317;
        napi_get_value_int32(env, args[4], &port);
        TsnetStart(stateDir, hostname, authKey, controlURL, (int)port);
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
    TsnetStop();
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

static napi_value StatusJson(napi_env env, napi_callback_info info) {
    (void)info;
    char* json = TsnetStatusJson();
    napi_value res;
    if (json) {
        napi_create_string_utf8(env, json, strlen(json), &res);
        TsnetFree(json);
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
