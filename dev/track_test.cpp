#include "tracker.h"
extern "C" int track_frame(const unsigned char* pixels, int width, int height, int stride,
                           float x, float y, float* out)
{
    static tracking::Tracker tracker;
    tracking::Result result{};
    if (!tracker.process({pixels, width, height, stride}, x, y, result)) return 0;
    out[0] = result.x;
    out[1] = result.y;
    out[2] = result.scale;
    out[3] = result.confidence;
    out[4] = result.width;
    out[5] = result.height;
    return 1;
}
