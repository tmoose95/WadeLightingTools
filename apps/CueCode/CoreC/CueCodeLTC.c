/* Original CueCode implementation of the bit layout and modulation specified
 * by SMPTE ST 12-1:2014, section 9. No libltc source is included.
 * Reference: https://pub.smpte.org/latest/st12-1/st0012-1-2014.pdf */
#include "CueCodeLTC.h"
#include <limits.h>
#include <math.h>
#include <string.h>

static int supported_rate(int fps) { return fps == 24 || fps == 25 || fps == 30; }

static int64_t wrapped_frame(int64_t frame, int fps) {
    const int64_t day = (int64_t)fps * 86400;
    const int64_t remainder = frame % day;
    return remainder < 0 ? remainder + day : remainder;
}

static void write_digit(uint8_t *bits, int offset, unsigned digit, int width) {
    for (int i = 0; i < width; ++i) bits[offset + i] = (uint8_t)((digit >> i) & 1U);
}

int cc_ltc_bits(uint8_t bits[80], int64_t absolute_frame, int fps) {
    if (bits == NULL) return -1;
    memset(bits, 0, 80);
    if (!supported_rate(fps)) return -1;
    const int64_t frame = wrapped_frame(absolute_frame, fps);
    const unsigned ff = (unsigned)(frame % fps);
    const unsigned ss = (unsigned)((frame / fps) % 60);
    const unsigned mm = (unsigned)((frame / fps / 60) % 60);
    const unsigned hh = (unsigned)(frame / fps / 3600);
    write_digit(bits, 0, ff % 10, 4);
    write_digit(bits, 8, ff / 10, 2);
    write_digit(bits, 16, ss % 10, 4);
    write_digit(bits, 24, ss / 10, 3);
    write_digit(bits, 32, mm % 10, 4);
    write_digit(bits, 40, mm / 10, 3);
    write_digit(bits, 48, hh % 10, 4);
    write_digit(bits, 56, hh / 10, 2);
    /* Transmission order of the sync field: 0011111111111101. */
    for (int i = 66; i <= 77; ++i) bits[i] = 1;
    bits[79] = 1;
    unsigned ones = 0;
    for (int i = 0; i < 80; ++i) ones += bits[i];
    /* Even ones == even zeros in this 80-bit codeword. */
    bits[fps == 25 ? 59 : 27] = (uint8_t)(ones & 1U);
    return 0;
}

static void frame_levels(int8_t levels[160], int64_t frame, int fps) {
    uint8_t bits[80];
    (void)cc_ltc_bits(bits, frame, fps);
    int8_t polarity = -1;
    for (int bit = 0; bit < 80; ++bit) {
        polarity = (int8_t)-polarity; /* Every bit starts with a transition. */
        levels[bit * 2] = polarity;
        if (bits[bit]) polarity = (int8_t)-polarity;
        levels[bit * 2 + 1] = polarity;
    }
}

void cc_ltc_render(float *output, size_t count, int64_t start_sample,
                   int sample_rate, int fps, int64_t start_timecode_frame,
                   float amplitude) {
    if (output == NULL) return;
    if (!supported_rate(fps) || sample_rate < fps * 160 || start_sample < 0 ||
        !isfinite(amplitude) || amplitude <= 0) {
        for (size_t i = 0; i < count; ++i) output[i] = 0;
        return;
    }
    if (amplitude > 1) amplitude = 1;
    const int64_t half_rate = (int64_t)fps * 160;
    const int64_t day = (int64_t)fps * 86400;
    const int64_t origin = wrapped_frame(start_timecode_frame, fps);
    const double ramp_half_width = (double)half_rate * 0.000025;
    int64_t cached_frame = -1;
    int8_t levels[160];

    for (size_t i = 0; i < count; ++i) {
        if ((uint64_t)i > (uint64_t)(INT64_MAX - start_sample)) {
            output[i] = 0;
            continue;
        }
        const int64_t sample = start_sample + (int64_t)i;
        /* Splitting into whole seconds avoids large sample*rate products.
         * Because sample_rate >= half_rate, the resulting index fits int64. */
        const int64_t whole_seconds = sample / sample_rate;
        const int64_t product = (sample % sample_rate) * half_rate;
        const int64_t half_index = whole_seconds * half_rate + product / sample_rate;
        const int64_t frame_index = half_index / 160;
        const int half = (int)(half_index % 160);
        if (frame_index != cached_frame) {
            frame_levels(levels, (origin + frame_index % day) % day, fps);
            cached_frame = frame_index;
        }
        const double phase = (double)(product % sample_rate) / (double)sample_rate;
        const int current = levels[half];
        const int previous = half == 0 ? -1 : levels[half - 1];
        const int next = half == 159 ? 1 : levels[half + 1];
        double shape = (double)current;
        /* Centered linear ramps preserve exact sub-sample transition times.
         * Even parity makes frame boundaries deterministic without history. */
        if (previous != current && phase < ramp_half_width) {
            shape *= phase / ramp_half_width;
        } else if (next != current && 1.0 - phase < ramp_half_width) {
            shape *= (1.0 - phase) / ramp_half_width;
        }
        output[i] = (float)(shape * (double)amplitude);
    }
}
