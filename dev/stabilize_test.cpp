#include "stabilizer.h"
#include <memory>

using namespace tracking;
static std::unique_ptr<Stabilizer> stabilizer;

extern "C" void begin_take(float x, float y, float targetX, float targetY, int priority)
{
    stabilizer = std::make_unique<Stabilizer>(Mark{x,y,targetX,targetY,priority});
}

// Input and output are NV12 in the exact orientation of the camera's AVC stream.
extern "C" int process_frame(uint8_t* src, uint8_t* dst, int width, int height, float* rect)
{
    Crop crop;
    if (!stabilizer->update({src,width,height,width},crop)) return 0;
    rect[0] = crop.left;
    rect[1] = crop.top;
    rect[2] = crop.size;
    if (dst) render({src,width,height,false},{dst,width,height,false},width,height,crop);
    return 1;
}
