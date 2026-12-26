#include "stabilizer.h"
#include <algorithm>
#include <cmath>
#include <vector>

namespace tracking {
Stabilizer::Stabilizer(Mark m) : mark(m)
{
    // A large reposition before pressing record can be intentional.
    mark.targetX = std::clamp(mark.targetX, m.x - .045f, m.x + .045f);
    mark.targetY = std::clamp(mark.targetY, m.y - .035f, m.y + .035f);
}

bool Stabilizer::update(const Image& image, Crop& crop)
{
    Result r{};
    if (!tracker.process(image, count ? -1 : mark.x, count ? -1 : mark.y, r)) return false;
    if (!count++) {
        first = r;
        x = r.x;
        y = r.y;
    }
    if (r.confidence >= .8f) {
        // Only correct residual size error. The camera already does the large zoom.
        float aspect = std::log((r.width * first.height) / (r.height * first.width));
        float error = std::log(r.scale) + std::clamp(.4f * mark.priority * aspect, -.06f, .06f);
        logScale += std::clamp(.34f * (error - logScale), -.009f, .009f);
        x += std::clamp(.88f * (r.x - x), -.035f, .035f);
        y += std::clamp(.88f * (r.y - y), -.025f, .025f);
    }
    // Maintain room for translation, never synthesize missing borders.
    crop.size = std::clamp(std::exp(logScale) / 1.16f, .78f, .98f);
    crop.left = std::clamp(x - mark.targetX * crop.size, 0.f, 1.f - crop.size);
    crop.top = std::clamp(y - mark.targetY * crop.size, 0.f, 1.f - crop.size);
    return true;
}

namespace {
// Use the same sample coordinates on luma and chroma, including fractional pans.
template<int channels>
void plane(const uint8_t* in, uint8_t* out, int strideIn, int strideOut,
           int w, int h, Crop crop, bool swap)
{
    struct Sample { int index, fraction; };
    auto at = [crop](float start, int i, int n) {
        float pos = std::clamp(start * n + (i + .5f) * crop.size - .5f, 0.f, float(n-1));
        int index = std::min(int(pos), n-2);
        return Sample{index, int(.5f + 256.f * (pos - index))};
    };
    // 90 degree clockwise display rotation: raw x is portrait y, raw y is reversed x.
    std::vector<Sample> cols(w);
    for (int i = 0; i < w; ++i) cols[i] = at(crop.top, i, w);
    for (int j = 0; j < h; ++j) {
        Sample row = at(1.f - crop.left - crop.size, j, h);
        auto a = in + row.index * strideIn;
        auto b = a + strideIn;
        auto dst = out + j * strideOut;
        for (int i = 0; i < w; ++i) {
            auto [index, u] = cols[i];
            for (int c = 0; c < channels; ++c) {
                int k = index * channels + (swap ? 1-c : c);
                int top = a[k] * (256-u) + a[k+channels] * u;
                int bottom = b[k] * (256-u) + b[k+channels] * u;
                dst[i*channels+c] = uint8_t((top * (256-row.fraction) + bottom * row.fraction + 32768) >> 16);
            }
        }
    }
}
}

void render(Yuv src, Yuv dst, int width, int height, Crop crop)
{
    plane<1>(src.data, dst.data, src.stride, dst.stride, width, height, crop, false);
    plane<2>(src.data + src.stride*src.slice, dst.data + dst.stride*dst.slice,
             src.stride, dst.stride, width/2, height/2, crop, src.vu != dst.vu);
}
}
