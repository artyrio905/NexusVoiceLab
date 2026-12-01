#include "../App/Probe.h"
#include <algorithm>
#include <array>
#include <cstdio>
#include <vector>

int main() {
    for (int rate : {20,100,300,600,1200,2400}) {
        std::array<uint8_t,18> packet = {0x4e,0x58,1,4,2,77,81,34,91,66,19,77,203,192,88,17};
        int tx = nx_open(rate,38400);
        if (tx < 0) return 1;
        int size = nx_encode(tx,packet.data(),nullptr,0);
        if (size <= 0) return 2;
        std::vector<float> audio(size + 8192);
        if (nx_encode(tx,packet.data(),audio.data()+4096,size) != size) return 3;
        nx_close(tx);
        int rx = nx_open(rate,38400);
        if (rx < 0) return 4;
        bool recovered = false;
        std::array<uint8_t,18> decoded{};
        for (size_t i=0; i<audio.size(); i+=512) {
            int n = nx_decode(rx,audio.data()+i,(int)std::min<size_t>(512,audio.size()-i),decoded.data());
            if (n == 18 && decoded == packet) recovered = true;
        }
        nx_close(rx);
        std::printf("%d bit/s: %d waveform samples, exact payload %s\n",rate,size,recovered?"YES":"NO");
        if (!recovered) return 5;
    }
    return 0;
}
