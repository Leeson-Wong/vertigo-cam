#include "tracker.h"
#include <algorithm>
#include <cmath>

namespace tracking {

float Image::sample(float x, float yPos) const
{
    x = std::clamp(x, 0.f, float(width - 2));
    yPos = std::clamp(yPos, 0.f, float(height - 2));
    int ix = int(x), iy = int(yPos);
    float u = x - ix, v = yPos - iy;
    const uint8_t* p = y + iy * stride + ix;
    return (1 - v) * (p[0] + u * (p[1] - p[0])) +
           v * (p[stride] + u * (p[stride + 1] - p[stride]));
}

float Pose::radius() const
{
    return std::sqrt(a * a + b * b);
}

// Sample only the marked region. Normalize intensities to tolerate AE and average
// four subpixels per cell so that small changes of scale do not alias the template.
float Tracker::Level::read(const Image& frame, Pose p)
{
    current.resize(n * n);
    float sum = 0, sumSq = 0;
    const float d = p.radius() * .48f / n;
    const float aspect = std::exp(p.stretch);
    for (int j = 0; j < n; j++) {
        float v = ((2.f * j + 1) / n - 1) / aspect;
        for (int i = 0; i < n; i++) {
            float u = ((2.f * i + 1) / n - 1) * aspect;
            float x = p.x + p.a * u - p.b * v, y = p.y + p.b * u + p.a * v;
            float f = (frame.sample(x - d, y - d) + frame.sample(x + d, y - d) +
                       frame.sample(x - d, y + d) + frame.sample(x + d, y + d)) * .25f;
            current[j * n + i] = f;
            sum += f;
            sumSq += f * f;
        }
    }
    float mean = sum / current.size();
    float sigma = std::sqrt(std::max(0.f, sumSq / current.size() - mean * mean));
    for (float& f : current) {
        f = (f - mean) / std::max(4.f, sigma);
    }
    return sigma;
}

// Translation, scale, rotation and change of aspect under perspective.
static void solve(float h[5][6], float delta[5])
{
    for (int i = 0; i < 5; i++) {
        h[i][i] += 0.25f;
        for (int j = i + 1; j < 5; j++) {
            float m = h[j][i] / h[i][i];
            for (int k = i; k <= 5; k++) {
                h[j][k] -= m * h[i][k];
            }
        }
    }
    for (int i = 4; i >= 0; i--) {
        float v = h[i][5];
        for (int j = i + 1; j < 5; j++) {
            v -= h[i][j] * delta[j];
        }
        delta[i] = v / h[i][i];
    }
}

// Two-resolution Lucas-Kanade registration to the active reference. A robust
// residual weight reduces the influence of background visible near the edges.
float Tracker::Level::align(const Image& frame, Pose& p, int iterations)
{
    Pose best = p;
    float score = -1;
    for (int pass = 0; pass <= iterations; pass++) {
        if (read(frame, p) < 4.f) {
            break;
        }
        float h[5][6]{};
        const float aspect = std::exp(p.stretch);
        const float ratio = aspect * aspect;
        float cost = 0, total = 0;
        for (int j = 1; j < n - 1; j++) {
            float v = (2.f * j + 1) / n - 1;
            for (int i = 1; i < n - 1; i++) {
                float u = (2.f * i + 1) / n - 1;
                int k = j * n + i;
                float e = reference[k] - current[k];
                float center = 1.f - .38f * (u*u + v*v);
                cost += center * std::min(e*e, 4.f);
                total += center;
                if (pass == iterations) {
                    continue;
                }
                float weight = center / (1.f + e*e);
                float dx = .25f * (reference[k+1] - reference[k-1] + current[k+1] - current[k-1]);
                float dy = .25f * (reference[k+n] - reference[k-n] + current[k+n] - current[k-n]);
                float g[6] = {dx, dy, dx*u + dy*v, dy*u*ratio - dx*v/ratio, dx*u - dy*v, e};
                for (int a = 0; a < 5; a++) {
                    for (int b = 0; b < 6; b++) {
                        h[a][b] += weight * g[a] * g[b];
                    }
                }
            }
        }
        float fit = 1.f - .5f * cost / total;
        if (fit > score) {
            best = p;
            score = fit;
        } else if (fit < score - .015f) {
            break;
        }
        if (pass == iterations) {
            break;
        }
        float d[5]{};
        solve(h, d);
        float step = 0;
        for (float& value : d) {
            value = std::clamp(value, -1.f, 1.f);
            step += value * value;
        }
        if (step < .0004f) {
            break;
        }
        float a = 2 * p.a / n, b = 2 * p.b / n;
        p.x += a * aspect * d[0] - b / aspect * d[1];
        p.y += b * aspect * d[0] + a / aspect * d[1];
        p.a += a * d[2] - b * d[3];
        p.b += b * d[2] + a * d[3];
        p.stretch = std::clamp(p.stretch + 2 * d[4] / n, -.20f, .20f);
    }
    p = best;
    return score;
}

void Tracker::Anchor::capture(const Image& frame, Pose p)
{
    for (Level* level : {&coarse, &fine}) {
        level->read(frame, p);
        level->reference = level->current;
    }
}

// Confirm a viewpoint change using independent local correlations. A single
// strong contour or uniform background shouldn't seed a new reference.
bool Tracker::Anchor::supported(const Image& frame, Pose p)
{
    fine.read(frame, p);
    const int n = fine.n, side = n / 3;
    int support = 0;
    for (int row = 0; row < 3; ++row) {
        for (int col = 0; col < 3; ++col) {
            float sx = 0, sy = 0, xx = 0, yy = 0, xy = 0;
            for (int j = 0; j < side; ++j) {
                int k = (row * side + j) * n + col * side;
                for (int i = k; i < k + side; ++i) {
                    float x = fine.reference[i], y = fine.current[i];
                    sx += x;
                    sy += y;
                    xx += x*x;
                    xy += x*y;
                    yy += y*y;
                }
            }
            const float count = side * side;
            xx -= sx*sx/count;
            xy -= sx*sy/count;
            yy -= sy*sy/count;
            if (std::min(xx, yy) > count * .015f && xy > .62f * std::sqrt(xx * yy)) {
                ++support;
            }
        }
    }
    return support >= 4;
}

bool Tracker::start(const Image& frame, float x, float y)
{
    active = age = 0;
    Level& fine = anchors[0].fine;
    initial = 0;
    velocity = {};
    misses = 0;
    for (float fraction : {.145f, .205f, .26f}) {
        pose = {y * frame.width, (1 - x) * frame.height, fraction * frame.height, 0};
        if (fine.read(frame, pose) < 8.f) {
            continue;
        }
        // Reject a featureless area or a single straight edge (aperture ambiguity).
        float xx = 0, xy = 0, yy = 0;
        const int n = fine.n;
        const auto& f = fine.current;
        for (int j = 2; j < n-2; j++) {
            for (int i = 2; i < n-2; i++) {
                int k = j*n+i;
                float dx = f[k+1] - f[k-1], dy = f[k+n] - f[k-n];
                xx += dx*dx;
                xy += dx*dy;
                yy += dy*dy;
            }
        }
        if (xx*yy - xy*xy < 18.f * (xx + yy) || xx + yy < 100.f) {
            continue;
        }
        anchors[0].capture(frame, pose);
        initial = pose.a;
        return true;
    }
    return false;
}

float Tracker::update(const Image& frame)
{
    Pose p{pose.x + velocity.x, pose.y + velocity.y, pose.a + velocity.a, pose.b + velocity.b, pose.stretch};
    auto& coarse = anchors[active].coarse;
    auto& fine = anchors[active].fine;
    float fit = coarse.align(frame, p, 5);
    if (fit < .78f) {
        // Bounded local search for a fast pan or a dropped frame. Never jump
        // to an arbitrary similar object elsewhere in the image.
        float step = pose.radius() * .16f;
        for (int i = -2; i <= 2; i++) {
            for (int j = -2; j <= 2; j++) {
                Pose candidate = pose;
                candidate.x += step*i;
                candidate.y += step*j;
                float test = coarse.align(frame, candidate, 0);
                if (test > fit) {
                    p = candidate;
                    fit = test;
                }
            }
        }
        coarse.align(frame, p, 4);
    }
    fit = fine.align(frame, p, 6);
    // Revisit earlier views when returning. Prefer the original if it fits.
    int chosen = active;
    if (active && (age % 4 == 0 || fit < .8f)) {
        for (int index : {0, active - 1}) {
            Pose q = p;
            float test = anchors[index].fine.align(frame, q, 4);
            if (test > .94f && test > fit - .018f &&
                std::abs(std::log(q.radius() / p.radius())) < .035f) {
                fit = test;
                p = q;
                chosen = index;
                break;
            }
            if (active == 1) {
                break;
            }
        }
    }
    const float r = p.radius(), old = pose.radius();
    if (fit < (misses ? .82f : .76f) || r < initial * .38f || r > initial * 3.f ||
        r < old * .87f || r > old * 1.15f || p.x < .28f*r || p.x > frame.width - .28f*r ||
        p.y < .28f*r || p.y > frame.height - .28f*r ||
        std::hypot(p.x - pose.x, p.y - pose.y) > old * .5f) {
        velocity = {};
        return 0;
    }
    velocity = {.65f * (p.x - pose.x), .65f * (p.y - pose.y),
                .55f * (p.a - pose.a), .55f * (p.b - pose.b)};
    pose = p;
    // References share the original coordinate system. Never rescale the
    // target or replace the initial appearance after it has been selected.
    if (chosen != active) {
        active = chosen;
        age = 0;
    } else if (++age >= 6 && !misses && active + 1 < maxAnchors &&
               fit < .91f && fit > .83f && anchors[active].supported(frame, p)) {
        anchors[++active].capture(frame, p);
        age = 0;
    }
    return fit;
}

bool Tracker::process(const Image& frame, float tapX, float tapY, Result& out)
{
    float confidence = 1;
    if (tapX >= 0 && tapY >= 0) {
        if (!start(frame, tapX, tapY)) {
            return false;
        }
    } else if (!initial) {
        return false;
    } else {
        confidence = update(frame);
        if (confidence == 0 && ++misses >= maxMisses) {
            initial = 0;
            return false;
        }
        if (confidence > 0) {
            misses = 0;
        }
    }
    // Landscape camera buffer to portrait preview, without a full frame copy.
    // The buffer's first axis maps to portrait height. Opposite stretch
    // factors cancel in the size sent to zoom, even when one edge dominates.
    const float side = 2 * pose.radius() / frame.height;
    const float aspect = std::exp(pose.stretch);
    out = {1 - pose.y / frame.height, pose.x / frame.width,
           pose.radius() / initial, confidence, side / aspect, side * aspect};
    return true;
}
} // namespace tracking
