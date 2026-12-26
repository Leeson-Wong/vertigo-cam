#pragma once
#include "tracker.h"

namespace tracking {
// Rectangle in the portrait image. Uniform scaling preserves perspective.
struct Crop {
    float left = 0, top = 0, size = 1;
};
struct Mark {
    float x, y;               // tracking position as recording starts
    float targetX, targetY;   // original composition chosen by the photographer
    int priority;             // 1 width, 0 balanced, -1 height
};

class Stabilizer {
public:
    explicit Stabilizer(Mark mark);
    bool update(const Image& image, Crop& crop);
private:
    Mark mark;
    Tracker tracker;
    int count = 0;
    Result first{};
    float logScale = 0, x = 0, y = 0;
};

// Input and output are separate 8-bit semi-planar buffers in sensor orientation.
struct Yuv {
    uint8_t* data;
    int stride, slice;
    bool vu;
};
void render(Yuv src, Yuv dst, int width, int height, Crop crop);
}
