#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
namespace ongaku {
struct WarmShaper {
    // Cubic soft clip with continuous slope at the saturation boundaries.
    static double shape(double x) noexcept {
        x = std::clamp(x, -1.0, 1.0);
        return x * (1.0 - x * x / 3.0);
    }
    static double primitive(double x) noexcept {
        x = std::abs(x);
        if (x >= 1) return 5.0 / 12.0 + (x - 1) * (2.0 / 3.0);
        const double square = x * x;
        return square * (0.5 - square / 12.0);
    }
    std::atomic<float> drive{1};
    std::atomic<bool> adaa{false}, reset{true};
    double previous[8]{};
    unsigned channels = 0;
    void prepare(unsigned count, double) noexcept { channels = count; requestReset(); }
    void requestReset() noexcept { reset.store(true, std::memory_order_relaxed); }
    void process(const float *const *in, float *const *out, unsigned frames) noexcept {
        const double gain = drive.load(std::memory_order_relaxed);
        const bool antialias = adaa.load(std::memory_order_relaxed);
        const bool clear = reset.exchange(false, std::memory_order_relaxed);
        for (unsigned ch = 0; ch < channels; ++ch) {
            double last = clear ? 0 : previous[ch];
            double integral = antialias ? primitive(last * gain) : 0;
            for (unsigned i = 0; i < frames; ++i) {
                const double sample = std::isfinite(in[ch][i]) ? in[ch][i] : 0;
                const double x = sample * gain;
                double y = shape(x);
                if (antialias) {
                    const double next = primitive(x);
                    const double delta = (sample - last) * gain;
                    y = std::abs(delta) < 1e-6 ? shape((sample + last) * gain * 0.5)
                                               : (next - integral) / delta;
                    integral = next;
                }
                out[ch][i] = float(y / gain);
                last = sample;
            }
            previous[ch] = last;
        }
    }
};
}
