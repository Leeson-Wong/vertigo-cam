#include "tracker.h"
#include "process_clip.h"
#include <cmath>
#include <exception>
#include <napi/native_api.h>

namespace {
// The camera page owns one receiver. No pointer into an Image survives this call.
napi_value Track(napi_env env, napi_callback_info info)
{
    thread_local tracking::Tracker tracker;
    size_t argc = 6;
    napi_value args[6];
    void* data = nullptr;
    size_t length = 0;
    int32_t w, h, stride;
    double x, y;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 6 ||
        napi_get_arraybuffer_info(env, args[0], &data, &length) != napi_ok || !data ||
        napi_get_value_int32(env, args[1], &w) != napi_ok ||
        napi_get_value_int32(env, args[2], &h) != napi_ok ||
        napi_get_value_int32(env, args[3], &stride) != napi_ok ||
        napi_get_value_double(env, args[4], &x) != napi_ok ||
        napi_get_value_double(env, args[5], &y) != napi_ok ||
        w < 64 || h < 64 || w > 4096 || h > 4096 || stride < w || stride > 16384 ||
        length < size_t(stride) * h || !std::isfinite(x) || !std::isfinite(y) ||
        x < -1 || x > 1 || y < -1 || y > 1) {
        napi_throw_type_error(env, nullptr, "Invalid tracking frame");
        return nullptr;
    }
    tracking::Result result{};
    const bool ok = tracker.process({static_cast<const uint8_t*>(data), w, h, stride}, x, y, result);
    napi_value array;
    napi_create_array(env, &array);
    if (ok) {
        const float values[] = {result.x, result.y, result.scale, result.confidence, result.width, result.height};
        for (uint32_t i = 0; i < sizeof(values) / sizeof(values[0]); i++) {
            napi_value value;
            napi_create_double(env, values[i], &value);
            napi_set_element(env, array, i, value);
        }
    }
    return array;
}

// Only called by the ArkTS task pool. No state is shared with the camera tracker.
napi_value Process(napi_env env, napi_callback_info info)
{
    size_t count = 7;
    napi_value args[7];
    int32_t input, output, priority;
    double coord[4];
    bool valid = napi_get_cb_info(env,info,&count,args,nullptr,nullptr) == napi_ok && count == 7 &&
                 napi_get_value_int32(env,args[0],&input) == napi_ok &&
                 napi_get_value_int32(env,args[1],&output) == napi_ok && input >= 0 && output >= 0 &&
                 input != output && napi_get_value_int32(env,args[6],&priority) == napi_ok &&
                 priority >= -1 && priority <= 1;
    for (int i = 0; i < 4 && valid; ++i) {
        valid = napi_get_value_double(env,args[2+i],&coord[i]) == napi_ok &&
                coord[i] >= 0 && coord[i] <= 1;
    }
    if (!valid) {
        napi_throw_type_error(env,nullptr,"Invalid clip or subject");
        return nullptr;
    }
    try {
        tracking::Mark mark{float(coord[0]),float(coord[1]),float(coord[2]),float(coord[3]),priority};
        int frames = tracking::processClip(input,output,mark);
        napi_value result;
        napi_create_int32(env,frames,&result);
        return result;
    } catch (const std::exception& e) {
        napi_throw_error(env,nullptr,e.what());
        return nullptr;
    }
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor methods[] = {
        {"track", nullptr, Track, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stabilize", nullptr, Process, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, 2, methods);
    return exports;
}

napi_module module = {1, 0, nullptr, Init, "tracking", nullptr, {nullptr}};
}

extern "C" __attribute__((constructor)) void RegisterTracking()
{
    napi_module_register(&module);
}
