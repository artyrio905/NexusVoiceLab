#include "Probe.h"
#include <array>
#include <algorithm>
#include "ggwave/ggwave.h"

static constexpr auto profile = GGWAVE_PROTOCOL_CUSTOM_0;

// The harness owns one serial session. Stagger FFT windows by half a frame
// so that an arbitrary offset in a call recording cannot put every window
// directly on a symbol boundary.
struct Receiver {
    int id = -1;
    std::array<float,512> frame{};
    int used = 0;
};
static std::array<Receiver,2> receivers;
static double step, nextPosition;
static float previous;
static bool primed;

int nx_open(int rate, float inputHz) {
    int8_t frames, bytes = 1;
    switch (rate) {
        case 20: frames = 30; break;
        case 100: frames = 6; break;
        case 300: frames = 2; break;
        case 600: frames = 1; break;
        case 1200: frames = 1; bytes = 2; break;
        case 2400: frames = 1; bytes = 4; break;
        default: return -1;
    }
    if (!(inputHz >= 8000 && inputHz <= 96000)) return -1;
    GGWave::Protocol p = {"Nexus", 8, frames, bytes, 1, true};
    auto &tx = GGWave::Protocols::tx();
    auto &rx = GGWave::Protocols::rx();
    tx[profile] = rx[profile] = p;
    tx.only(profile);
    rx.only(profile);
    auto config = ggwave_getDefaultParameters();
    config.payloadLength = 18;
    config.samplesPerFrame = 512;
    config.sampleRate = config.sampleRateOut = 38400;
    config.sampleRateInp = config.sampleRate;
    config.sampleFormatInp = config.sampleFormatOut = GGWAVE_SAMPLE_FORMAT_F32;
    if (receivers[0].id >= 0) return -1;
    step = inputHz / 38400.0;
    nextPosition = 0;
    primed = false;
    receivers = {};
    receivers[0].id = ggwave_init(config);
    config.operatingMode = GGWAVE_OPERATING_MODE_RX;
    receivers[1].id = ggwave_init(config);
    receivers[1].used = 256;
    if (receivers[0].id < 0 || receivers[1].id < 0) {
        nx_close(receivers[0].id);
        return -1;
    }
    return receivers[0].id;
}

int nx_encode(int h, const uint8_t *packet, float *output, int capacity) {
    if (h < 0 || h >= GGWAVE_MAX_INSTANCES || !packet) return -1;
    int samples = ggwave_encode(h, packet, 18, profile, 18, nullptr, 2);
    if (!output || samples <= 0) return samples;
    if (capacity < samples) return -1;
    int bytes = ggwave_encode(h, packet, 18, profile, 18, output, 0);
    return bytes > 0 ? bytes / sizeof(float) : -1;
}

int nx_decode(int h, const float *samples, int count, uint8_t *packet) {
    if (h < 0 || h >= GGWAVE_MAX_INSTANCES || !samples || !packet || count < 1 || count > 512) return -1;
    if (h != receivers[0].id) return -1;
    int result = 0;
    for (int i = 0; i < count; ++i) {
        const float current = samples[i];
        if (!primed) { previous = current; primed = true; continue; }
        while (nextPosition < 1.0) {
            const float value = previous + float(nextPosition) * (current - previous);
            for (auto &r : receivers) {
                r.frame[r.used++] = value;
                if (r.used != 512) continue;
                r.used = 0;
                std::array<uint8_t,18> candidate{};
                int n = ggwave_ndecode(r.id, r.frame.data(), 512*sizeof(float), candidate.data(), 18);
                if (n == 18 && result == 0) {
                    std::copy(candidate.begin(),candidate.end(),packet);
                    result = n;
                }
            }
            nextPosition += step;
        }
        nextPosition -= 1.0;
        previous = current;
    }
    return result;
}

void nx_close(int h) {
    if (h != receivers[0].id) return;
    for (auto &r : receivers) {
        if (r.id >= 0) ggwave_free(r.id);
        r = Receiver{};
    }
}
