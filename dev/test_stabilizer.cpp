// Exercise sensor-to-portrait mapping, independent padding, chroma order and loss.
#include "stabilizer.h"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <vector>

int main()
{
    constexpr int W = 320, H = 180;
    constexpr int inStride = 352, outStride = 336, inSlice = 192, outSlice = 184;
    std::vector<uint8_t> input(inStride*inSlice*3/2, 0);
    std::vector<uint8_t> output(outStride*outSlice*3/2, 255);
    tracking::Yuv in{input.data(),inStride,inSlice,true};
    tracking::Yuv out{output.data(),outStride,outSlice,false};
    for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x)
        input[y*inStride+x] = (x + 2*y)/3;
    for (int y = 0; y < H/2; ++y) for (int x = 0; x < W; x += 2) {
        input[(y+inSlice)*inStride+x] = 140;
        input[(y+inSlice)*inStride+x+1] = 78;
    }
    for (auto crop : {tracking::Crop{},tracking::Crop{0,.2f,.8f},tracking::Crop{.2f,0,.8f}}) {
        tracking::render(in,out,W,H,crop);
        for (int y = 0; y < H; ++y) {
            for (int x = 0; x < W; ++x) {
                float gx = W*crop.top+(x+.5f)*crop.size-.5f;
                float gy = H*(1-crop.left-crop.size)+(y+.5f)*crop.size-.5f;
                assert(std::abs(output[y*outStride+x]-(gx+2*gy)/3) < 1.25f);
            }
            assert(output[y*outStride+W] == 255);
        }
        for (int y = 0; y < H/2; ++y) {
            auto uv = &output[(y+outSlice)*outStride];
            assert(uv[W] == 255);
            for (int x = 0; x < W; x += 2) assert(uv[x] == 78 && uv[x+1] == 140);
        }
    }
    tracking::Stabilizer s({.5f,.5f,.5f,.5f,1});
    tracking::Image image{in.data,W,H,inStride};
    tracking::Crop crop;
    std::fill(input.begin(),input.end(),90);
    assert(!s.update(image,crop)); // featureless first frame
    for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x)
        input[y*inStride+x] = ((x/11+y/13)%2)*180+20;
    assert(s.update(image,crop));
    float start = crop.size;
    std::fill(input.begin(),input.end(),90);
    for (int i = 0; i < 11; i++) {
        assert(s.update(image,crop));
        assert(crop.size == start);
    }
    assert(!s.update(image,crop));
}
