#!/usr/bin/env python3
"""Compile the original C encoder and decode its actual PCM using transitions.

The decoder never calls cc_ltc_bits and does not know the renderer's sample
phase, frame boundaries, cache, or smoothing algorithm. It recovers bits from
the measured spacing of sign changes, locates the transmitted sync pattern,
and checks decoded addresses against elapsed PCM time.

Run: python3 Tests/test_ltc.py   (requires a C compiler; no Python packages)
"""
import ctypes
import math
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SYNC = tuple(int(c) for c in "0011111111111101")


def transitions(samples):
    result = []
    previous = None
    for index, value in enumerate(samples):
        if value == 0:
            continue
        if previous is not None:
            previous_index, previous_value = previous
            if (previous_value < 0) != (value < 0):
                # Interpolate through zero rather than quantizing a crossing.
                fraction = -previous_value / (value - previous_value)
                result.append(previous_index + fraction * (index - previous_index))
        previous = index, value
    return result


def decode_pcm(samples, sample_rate, fps):
    edges = transitions(samples)
    bit_period = sample_rate / (fps * 80)
    # A full-length interval must be a zero bit, giving a bit-boundary lock.
    start = next(i for i in range(len(edges) - 1)
                 if edges[i + 1] - edges[i] > bit_period * 0.75)
    bits, starts = [], []
    index = start
    while index + 1 < len(edges):
        interval = edges[index + 1] - edges[index]
        if interval > bit_period * 0.75:
            assert abs(interval - bit_period) < 0.25, ("bad zero interval", interval)
            bits.append(0)
            starts.append(edges[index])
            index += 1
        else:
            if index + 2 >= len(edges):
                break
            second = edges[index + 2] - edges[index + 1]
            assert abs(interval - bit_period / 2) < 0.25, ("bad first half", interval)
            assert abs(second - bit_period / 2) < 0.25, ("bad second half", second)
            bits.append(1)
            starts.append(edges[index])
            index += 2

    frames = []
    for end in range(80, len(bits) + 1):
        if tuple(bits[end - 16:end]) != SYNC:
            continue
        word = bits[end - 80:end]
        assert sum(word) % 2 == 0, "codeword polarity parity failed"
        def digit(offset, width):
            return sum(word[offset + i] * (2 ** i) for i in range(width))
        ff = digit(0, 4) + 10 * digit(8, 2)
        ss = digit(16, 4) + 10 * digit(24, 3)
        mm = digit(32, 4) + 10 * digit(40, 3)
        hh = digit(48, 4) + 10 * digit(56, 2)
        assert ff < fps and ss < 60 and mm < 60 and hh < 24
        assert word[10] == 0 and word[11] == 0
        frames.append(((((hh * 60) + mm) * 60 + ss) * fps + ff, starts[end - 80]))
    return frames, edges


class LTCEncoderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="cuecode-ltc-test-")
        output = Path(cls.temp.name) / ("ltc.dylib" if sys.platform == "darwin" else "ltc.so")
        compiler = os.environ.get("CC", "cc")
        link_flag = "-dynamiclib" if sys.platform == "darwin" else "-shared"
        subprocess.run([compiler, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-fPIC", link_flag, str(ROOT / "CoreC/CueCodeLTC.c"),
                        "-I", str(ROOT / "CoreC/include"), "-o", str(output)], check=True)
        cls.lib = ctypes.CDLL(str(output))
        cls.lib.cc_ltc_bits.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_int64, ctypes.c_int]
        cls.lib.cc_ltc_bits.restype = ctypes.c_int
        cls.lib.cc_ltc_render.argtypes = [ctypes.POINTER(ctypes.c_float), ctypes.c_size_t,
                                        ctypes.c_int64, ctypes.c_int, ctypes.c_int,
                                        ctypes.c_int64, ctypes.c_float]
        cls.lib.cc_ltc_render.restype = None

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def render(self, count, sample_rate, fps, origin=0, start_sample=0, amplitude=0.25):
        buffer = (ctypes.c_float * count)()
        self.lib.cc_ltc_render(buffer, count, start_sample, sample_rate, fps, origin, amplitude)
        return list(buffer)

    def word(self, absolute_frame, fps):
        buffer = (ctypes.c_uint8 * 80)()
        self.assertEqual(self.lib.cc_ltc_bits(buffer, absolute_frame, fps), 0)
        return list(buffer)

    def test_known_zero_codewords_and_parity_locations(self):
        for fps in (24, 25, 30):
            word = self.word(0, fps)
            expected = [0] * 80
            expected[64:] = SYNC
            expected[59 if fps == 25 else 27] = 1
            self.assertEqual(word, expected)

    def test_bcd_fields_flags_and_midnight_wrap(self):
        for fps in (24, 25, 30):
            address = ((23 * 60 + 45) * 60 + 56) * fps + 12
            word = self.word(address, fps)
            def read(offset, width):
                return sum(word[offset + bit] << bit for bit in range(width))
            self.assertEqual([read(0, 4), read(8, 2), read(16, 4), read(24, 3),
                              read(32, 4), read(40, 3), read(48, 4), read(56, 2)],
                             [2, 1, 6, 5, 5, 4, 3, 2])
            self.assertEqual(tuple(word[64:]), SYNC)
            self.assertEqual(sum(word) % 2, 0)
            self.assertEqual(self.word(fps * 86400, fps), self.word(0, fps))
            self.assertEqual(self.word(-1, fps), self.word(fps * 86400 - 1, fps))
            reserved = [4, 5, 6, 7, 10, 11, 12, 13, 14, 15, 20, 21, 22, 23,
                        28, 29, 30, 31, 36, 37, 38, 39, 43, 44, 45, 46, 47,
                        52, 53, 54, 55, 58, 60, 61, 62, 63]
            reserved.append(27 if fps == 25 else 59)
            self.assertTrue(all(word[index] == 0 for index in reserved))

    def test_pcm_independent_decoder_all_rates_and_sample_rates(self):
        decoded_count = 0
        for fps in (24, 25, 30):
            for sample_rate in (44100, 48000):
                with self.subTest(fps=fps, sample_rate=sample_rate):
                    origin = -fps  # Cross midnight during the tested stream.
                    start = 1379  # Start at an arbitrary sample, not a frame/bit boundary.
                    pcm = self.render(sample_rate * 3, sample_rate, fps, origin, start)
                    frames, edges = decode_pcm(pcm, sample_rate, fps)
                    self.assertGreater(len(frames), fps * 2)
                    self.assertLessEqual(max(map(abs, pcm)), 0.25)
                    for value, local_start in frames:
                        elapsed_frames = round((start + local_start) * fps / sample_rate)
                        self.assertEqual(value, (origin + elapsed_frames) % (fps * 86400))
                    for (a, _), (b, _) in zip(frames, frames[1:]):
                        self.assertEqual(b, (a + 1) % (fps * 86400))
                    # Sub-sample edges stay aligned to the rational half-bit clock.
                    for edge in edges:
                        cell = (start + edge) * fps * 160 / sample_rate
                        self.assertLess(abs(cell - round(cell)), 0.025)
                    decoded_count += len(frames)
        print(f"Independent PCM decoder verified {decoded_count} consecutive LTC frames across six rate combinations.")

    def test_random_access_matches_continuous_render_exactly(self):
        rng = random.Random(4057)
        for fps in (24, 25, 30):
            for sample_rate in (44100, 48000):
                start = sample_rate * 71 + 139
                count = sample_rate + 53
                whole = self.render(count, sample_rate, fps, -2 * fps, start)
                cursor = 0
                chunks = []
                while cursor < count:
                    size = min(rng.randrange(1, 2050), count - cursor)
                    chunks.extend(self.render(size, sample_rate, fps, -2 * fps, start + cursor))
                    cursor += size
                self.assertEqual(chunks, whole)
                for _ in range(10):
                    offset = rng.randrange(count - 29)
                    self.assertEqual(self.render(29, sample_rate, fps, -2 * fps, start + offset),
                                     whole[offset:offset + 29])

    def test_long_timeline_has_no_clock_accumulation(self):
        for fps in (24, 25, 30):
            sample_rate = 44100
            start = sample_rate * (3600 * 31 + 59) + 723
            pcm = self.render(sample_rate * 2, sample_rate, fps, 17, start)
            frames, _ = decode_pcm(pcm, sample_rate, fps)
            self.assertGreater(len(frames), fps)
            for value, position in frames:
                expected = (17 + round((start + position) * fps / sample_rate)) % (86400 * fps)
                self.assertEqual(value, expected)

    def test_invalid_parameters_silence_and_amplitude_bounds(self):
        for args in [(0, 30, 0, 0.25), (48000, 29, 0, 0.25), (48000, 30, -1, 0.25),
                     (48000, 30, 0, math.nan), (48000, 30, 0, -1)]:
            sample_rate, fps, start, amplitude = args
            self.assertEqual(self.render(200, sample_rate, fps, start_sample=start,
                                         amplitude=amplitude), [0.0] * 200)
        self.assertLessEqual(max(map(abs, self.render(200, 48000, 30, amplitude=4))), 1)
        bits = (ctypes.c_uint8 * 80)()
        self.assertEqual(self.lib.cc_ltc_bits(bits, 0, 29), -1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
