"""points_sequence.py: depth (and per-pixel motion) to one .ply per frame."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "points_sequence.py"


def read_ply(path):
    raw = Path(path).read_bytes()
    head, body = raw.split(b"end_header\n", 1)
    types = {"float": "<f4", "uchar": "u1"}
    props = [line.split()[1:] for line in head.decode().splitlines() if line.startswith("property")]
    return np.frombuffer(body, dtype=[(n, types[t]) for t, n in props])


class PointsSequenceTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.addCleanup(self.tmp.cleanup)

    def run_script(self, *extra, **arrays):
        np.savez(self.root / "in.npz", **arrays)
        return subprocess.run([sys.executable, str(SCRIPT), "--npz", str(self.root / "in.npz"), "--out-dir",
                               str(self.root / "out"), "--name", "clip", "--fps", "12", *extra], capture_output=True, text=True)

    def clip(self, T=3, H=40, W=60):
        K = np.array([[50.0, 0, 30], [0, 50, 20], [0, 0, 1]])
        return {"depth": np.full((T, H, W), 2.0, np.float32), "rgb": np.full((T, H, W, 3), 7, np.uint8), "K": K,
                "motion": np.tile(np.float32([0.1, 0, -0.2]), (T, H, W, 1))}

    def test_frames_carry_position_color_and_motion(self):
        r = self.run_script(**self.clip())
        self.assertEqual(r.returncode, 0, r.stderr)
        out = json.loads(r.stdout)
        self.assertEqual(out["metadata"]["sequence"], {"fps": 12.0, "frames": 3, "has_motion": True, "point_angle": 0.02})
        self.assertEqual(len(out["output_paths"]), 3)
        v = read_ply(out["output_paths"][0])
        self.assertEqual(len(v), 40 * 60)
        self.assertAlmostEqual(float(v["x"][0]), (0 - 30) * 2 / 50, places=5)  # pinhole, x right
        self.assertAlmostEqual(float(v["y"][0]), (0 - 20) * 2 / 50, places=5)
        self.assertAlmostEqual(float(v["motion_z"][0]), -0.2, places=5)

    def test_invalid_pixels_are_dropped_and_points_capped(self):
        c = self.clip()
        c["depth"][:, :20] = 0
        c["motion"][:, 20:22] = np.nan
        r = self.run_script(**c)
        self.assertEqual(len(read_ply(json.loads(r.stdout)["output_paths"][0])), 18 * 60)
        r = self.run_script("--max-points", "500", **self.clip())
        self.assertLessEqual(len(read_ply(json.loads(r.stdout)["output_paths"][0])), 500)

    def test_single_depth_map_is_not_a_sequence(self):
        c = self.clip()
        r = self.run_script(depth=c["depth"][0], rgb=c["rgb"][0], K=c["K"])
        self.assertNotIn("sequence", json.loads(r.stdout)["metadata"])

    def test_wrong_shape_and_too_many_frames_fail(self):
        c = self.clip()
        c["motion"] = c["motion"][:2]
        self.assertIn("motion", self.run_script(**c).stderr)
        self.assertEqual(self.run_script(**self.clip(T=49, H=4, W=4)).returncode, 1)


if __name__ == "__main__":
    unittest.main()
