#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Serialize use of this API. Profiles share upstream protocol tables.
// Fixed-length probes contain exactly 18 bytes. Audio buffers are mono Float32.
int nx_open(int rate, float inputHz);
int nx_encode(int handle, const uint8_t *packet, float *output, int capacity);
int nx_decode(int handle, const float *samples, int count, uint8_t *packet);
void nx_close(int handle);
#ifdef __cplusplus
}
#endif
