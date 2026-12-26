#pragma once
#include <cstdint>
#include <vector>

namespace tracking {
struct Image {
    const uint8_t* y;
    int width, height, stride;
    float sample(float x, float y) const;
};

struct Pose {
    float x, y, a, b; // center and rotation scaled by the geometric mean half-side
    float stretch = 0; // half log ratio of the two sides, independent of area
    float radius() const;
};

struct Result {
    float x, y, scale, confidence, width, height;
};

class Tracker {
public:
    bool process(const Image& frame, float tapX, float tapY, Result& result);

private:
    struct Level {
        int n;
        std::vector<float> reference;
        std::vector<float> current;
        float read(const Image& frame, Pose pose);
        float align(const Image& frame, Pose& pose, int iterations);
    };
    struct Anchor {
        Level coarse{14, {}, {}}, fine{36, {}, {}};
        void capture(const Image& frame, Pose p);
        bool supported(const Image& frame, Pose p);
    };
    static constexpr int maxAnchors = 5;
    static constexpr int maxMisses = 12; // 0.4 s at 30 fps, freeze zoom while uncertain
    Anchor anchors[maxAnchors];
    int active = 0;
    int age = 0;
    Pose pose{}, velocity{};
    float initial = 0;
    int misses = 0;
    bool start(const Image& frame, float x, float y);
    float update(const Image& frame);
};
}
