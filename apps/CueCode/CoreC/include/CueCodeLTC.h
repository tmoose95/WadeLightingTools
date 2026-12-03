#ifndef CUECODE_LTC_H
#define CUECODE_LTC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Encode 80 bits in transmission order. Only integer 24, 25, 30 fps NDF
 * are supported. Time addresses wrap at 24 hours, including negative values.
 * User/format flags are zero except the required phase correction and sync.
 * Returns 0 on success, -1 for NULL output or an unsupported frame rate. */
int cc_ltc_bits(uint8_t bits[80], int64_t absolute_frame, int fps);

/* Stateless PCM renderer. start_sample is an absolute, nonnegative sample
 * position relative to the start of this stream; start_timecode_frame labels
 * stream frame zero and may be negative (e.g. pre-roll across midnight).
 * Arbitrary chunks give exactly the same samples as one continuous call.
 * Uses rational timing, with no rounded samples-per-frame/bit accumulation.
 * Edge ramps are centered on transitions, 50us total / 40us 10%-90% nominal.
 * amplitude is clamped to [0,1]; invalid parameters produce silence.
 * sample_rate must be at least fps*160 (44.1/48kHz are tested).
 * Pure PCM generation does not certify the physical interface's voltage,
 * clock accuracy, output latency, or electrical rise/fall performance. */
void cc_ltc_render(float *output, size_t count, int64_t start_sample,
                   int sample_rate, int fps, int64_t start_timecode_frame,
                   float amplitude);

#ifdef __cplusplus
}
#endif
#endif
