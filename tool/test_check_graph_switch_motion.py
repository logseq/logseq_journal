#!/usr/bin/env python3
"""Deterministic unit tests for tail-hold measurement in the motion checker."""
import importlib.util
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parents[1]
MODULE = ROOT / "tool/check_graph_switch_motion.py"
spec = importlib.util.spec_from_file_location("check_graph_switch_motion", MODULE)
motion = importlib.util.module_from_spec(spec)
spec.loader.exec_module(motion)

WIDTH, HEIGHT = 300, 400
BAND_H = int(HEIGHT * .474)
HORIZONTAL = bytes((i * 73 + (i * i * 31) % 101) % 256 for i in range(WIDTH))
VERTICAL = bytes((i * 41 + (i * i * 7) % 113) % 256 for i in range(BAND_H))
RESULT_KEYS = {"video", "start", "end", "trace", "motion_observed", "failures", "passed"}
FRAME_KEYS = {"time", "x_from_settled_px", "y_from_settled_px", "match_error",
              "vertical_match_error"}


def horizontal_frame(x):
    return bytes(HORIZONTAL[j - x] if 0 <= j - x < WIDTH else 0 for j in range(WIDTH))


def vertical_frame(y):
    return bytes(VERTICAL[j - y] if 0 <= j - y < BAND_H else 0 for j in range(BAND_H))


def check_trace(times, xs, ys=None):
    ys = ys if ys is not None else [0] * len(xs)
    assert len(times) == len(xs) == len(ys) and xs[-1] == ys[-1] == 0

    def fake_check_output(command):
        if command[0] == "ffprobe":
            metadata = {"streams": [{"width": WIDTH, "height": HEIGHT}],
                        "frames": [{"pts_time": time} for time in times]}
            return json.dumps(metadata).encode()
        filter_graph = command[command.index("-vf") + 1]
        if f"scale={WIDTH}:1" in filter_graph:
            return b"".join(horizontal_frame(x) for x in xs)
        return b"".join(vertical_frame(y) for y in ys)

    with mock.patch.object(motion.subprocess, "check_output", side_effect=fake_check_output):
        return motion.check("synthetic.mkv", 0, 1)


class GraphSwitchMotionHoldTest(unittest.TestCase):
    def test_normal_motion_and_settled_frames_pass(self):
        times = [f"{i * 0.02:.2f}" for i in range(21)]
        xs = [-80, -60, -40, -30, -20, -10] + [0] * 15
        result = check_trace(times, xs)
        self.assertTrue(result["motion_observed"])
        self.assertEqual(result["failures"], [])
        self.assertTrue(result["passed"])

    def test_long_cfr_repeated_frames_fail_once_with_hold_endpoints(self):
        times = [f"{i / 50:.2f}" for i in range(31)]
        xs = [-80, -40] + [-20] * 25 + [-10, 0, 0, 0]
        result = check_trace(times, xs)
        self.assertEqual(set(result), RESULT_KEYS)
        self.assertEqual(set(result["trace"][0]), FRAME_KEYS)
        self.assertFalse(result["passed"])
        self.assertTrue(result["motion_observed"])
        self.assertEqual(len(result["failures"]), 1)
        failure = result["failures"][0]
        self.assertEqual(set(failure), {"kind", "from", "to", "seconds"})
        self.assertEqual(failure["kind"], "unfinished_tail_hold")
        self.assertEqual(failure["from"], result["trace"][2])
        self.assertEqual(failure["to"], result["trace"][27])
        self.assertEqual(failure["from"]["x_from_settled_px"], -20)
        self.assertEqual(failure["to"]["x_from_settled_px"], -10)
        self.assertAlmostEqual(failure["from"]["time"], 0.04)
        self.assertAlmostEqual(failure["to"]["time"], 0.54)
        self.assertAlmostEqual(failure["seconds"], 0.50)

    def test_sparse_timestamp_gap_still_fails_hold(self):
        result = check_trace(["0.000", "0.017", "0.333", "0.350", "0.367"],
                             [-40, -20, 0, 0, 0])
        self.assertFalse(result["passed"])
        self.assertEqual([f["kind"] for f in result["failures"]], ["unfinished_tail_hold"])
        failure = result["failures"][0]
        self.assertEqual(failure["from"], result["trace"][1])
        self.assertEqual(failure["to"], result["trace"][2])
        self.assertEqual(failure["from"]["x_from_settled_px"], -20)
        self.assertEqual(failure["to"]["x_from_settled_px"], 0)
        self.assertAlmostEqual(failure["seconds"], 0.316)

    def test_exact_90ms_hold_passes_boundary(self):
        times = ["0.000", "0.040", "0.050", "0.060", "0.070", "0.080",
                 "0.140", "0.160", "0.180", "0.200"]
        xs = [-80, -40, -20, -20, -20, -20, -10, 0, 0, 0]
        self.assertGreater(0.14 - 0.05, 0.09)
        result = check_trace(times, xs)
        self.assertEqual(result["failures"], [])
        self.assertTrue(result["passed"])

    def test_over_90ms_hold_fails_boundary(self):
        times = ["0.000", "0.040", "0.050", "0.060", "0.070", "0.080",
                 "0.141", "0.160", "0.180", "0.200"]
        xs = [-80, -40, -20, -20, -20, -20, -10, 0, 0, 0]
        result = check_trace(times, xs)
        self.assertFalse(result["passed"])
        self.assertEqual([f["kind"] for f in result["failures"]], ["unfinished_tail_hold"])
        failure = result["failures"][0]
        self.assertEqual(failure["from"], result["trace"][2])
        self.assertEqual(failure["to"], result["trace"][6])
        self.assertAlmostEqual(failure["seconds"], 0.091)

    def test_two_distinct_holds_each_fail(self):
        times = [f"{i * 0.05:.2f}" for i in range(11)]
        xs = [-80, -3, -3, -3, 8, -3, -3, -3, 0, 0, 0]
        result = check_trace(times, xs)
        self.assertFalse(result["passed"])
        self.assertEqual([f["kind"] for f in result["failures"]],
                         ["unfinished_tail_hold", "unfinished_tail_hold"])
        first, second = result["failures"]
        self.assertEqual((first["from"]["x_from_settled_px"],
                          first["to"]["x_from_settled_px"]), (-3, 8))
        self.assertEqual((second["from"]["x_from_settled_px"],
                          second["to"]["x_from_settled_px"]), (-3, 0))
        self.assertAlmostEqual(first["from"]["time"], 0.05)
        self.assertAlmostEqual(first["to"]["time"], 0.20)
        self.assertAlmostEqual(second["from"]["time"], 0.25)
        self.assertAlmostEqual(second["to"]["time"], 0.40)
        self.assertAlmostEqual(first["seconds"], 0.15)
        self.assertAlmostEqual(second["seconds"], 0.15)

    def test_backward_and_vertical_controls_unchanged(self):
        with self.subTest(kind="backward"):
            times = [f"{i * 0.02:.2f}" for i in range(8)]
            result = check_trace(times, [-80, -40, -20, -30, -20, 0, 0, 0])
            self.assertFalse(result["passed"])
            self.assertEqual([f["kind"] for f in result["failures"]],
                             ["tail_moves_backwards"])
        with self.subTest(kind="vertical"):
            times = [f"{i * 0.02:.2f}" for i in range(7)]
            result = check_trace(times, [-80, -40, -20, 0, 0, 0, 0],
                                 [0, 0, 5, 0, 0, 0, 0])
            self.assertFalse(result["passed"])
            self.assertEqual([f["kind"] for f in result["failures"]],
                             ["vertical_tail_displacement"])
            self.assertEqual(result["failures"][0]["frame"]["x_from_settled_px"], -20)
            self.assertEqual(result["failures"][0]["frame"]["y_from_settled_px"], 5)


def cli_gray_frame(shift):
    rows = []
    for y in range(HEIGHT):
        row = bytearray(WIDTH)
        for x in range(WIDTH):
            sx = x - shift
            if 0 <= sx < WIDTH:
                row[x] = ((sx * 37 + (sx * sx * 11) % 67) % 128
                          + (y * 19 + (y * y * 7) % 41) % 96)
        rows.append(row)
    return b"".join(rows)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"),
                     "ffmpeg and ffprobe required for CLI regression")
class GraphSwitchMotionCliTest(unittest.TestCase):
    def run_checker(self, video, start, end):
        process = subprocess.run([sys.executable, str(MODULE), str(video), start, end],
                                 capture_output=True, text=True)
        if not process.stdout.strip():
            self.fail(process.stderr)
        return process.returncode, json.loads(process.stdout)

    def test_original_pts_endpoint_and_hold_use_same_frames_in_both_projections(self):
        shifts = [-80, -40, 0, 0, 0, 0, -3, -3, -3, -3, -3, -3, 0, 0, 0]
        with tempfile.TemporaryDirectory() as directory:
            video = pathlib.Path(directory) / "offset.mkv"
            encode = subprocess.run([
                "ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray",
                "-s", f"{WIDTH}x{HEIGHT}", "-framerate", "50", "-i", "-",
                "-vf", "setpts=PTS+5/TB", "-copyts", "-avoid_negative_ts", "disabled",
                "-c:v", "ffv1", "-pix_fmt", "gray", str(video)],
                input=b"".join(cli_gray_frame(shift) for shift in shifts), capture_output=True)
            self.assertEqual(encode.returncode, 0, encode.stderr.decode())
            code, result = self.run_checker(video, "5.0", "5.1")
            self.assertEqual(code, 0)
            self.assertTrue(result["passed"])
            self.assertEqual(set(result), RESULT_KEYS)
            self.assertEqual(set(result["trace"][0]), FRAME_KEYS)
            self.assertEqual([frame["time"] for frame in result["trace"]],
                             [5.0, 5.02, 5.04, 5.06, 5.08, 5.1])
            self.assertEqual([frame["x_from_settled_px"] for frame in result["trace"]], shifts[:6])
            self.assertEqual([frame["match_error"] for frame in result["trace"]], [0] * 6)
            code, result = self.run_checker(video, "5.0", "5.28")
            self.assertEqual(code, 1)
            self.assertFalse(result["passed"])
            self.assertTrue(result["motion_observed"])
            self.assertEqual([frame["time"] for frame in result["trace"]],
                             [round(5 + i * 0.02, 2) for i in range(15)])
            self.assertEqual([frame["x_from_settled_px"] for frame in result["trace"]], shifts)
            self.assertEqual([frame["match_error"] for frame in result["trace"]], [0] * 15)
            self.assertEqual(len(result["failures"]), 1)
            failure = result["failures"][0]
            self.assertEqual(failure["kind"], "unfinished_tail_hold")
            self.assertEqual(failure["from"], result["trace"][6])
            self.assertEqual(failure["to"], result["trace"][12])
            self.assertEqual((failure["from"]["x_from_settled_px"],
                              failure["to"]["x_from_settled_px"]), (-3, 0))
            self.assertAlmostEqual(failure["from"]["time"], 5.12)
            self.assertAlmostEqual(failure["to"]["time"], 5.24)
            self.assertAlmostEqual(failure["seconds"], 0.12)


if __name__ == "__main__":
    unittest.main()
