#!/usr/bin/env python3
"""points_sequence.py

深度の列 (と、あれば画素ごとの 3D の動き) を、1 フレーム 1 ファイルの点群 (.ply) に書き出す。
書き出した列は report.json の 1 item (type=point_cloud、metadata.sequence) になり、
try-to-use のビューアが時間方向に再生する。動きがあれば各点に motion_x/y/z として添えるので、
ビューアは次のフレームまで点を動かし、動きの線も引ける。

入力の .npz:
  depth   (T, H, W)      メートルなどの奥行き。無効な画素は 0 / NaN / inf
  rgb     (T, H, W, 3)   uint8
  K       (3, 3) か (T, 3, 3)
  motion  (T, H, W, 3)   省略可。フレーム t の点が t+1 までに動く量。depth と同じ単位、カメラ座標系
  valid   (T, H, W)      省略可。False の画素は捨てる
1 枚だけなら先頭の T の次元は省いてよい。

出力: <out-dir>/<name>_0000.ply … (OpenCV 規約、バイナリ)。stdout に item の metadata に使う JSON。

numpy だけで動く。
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np

MAX_FRAMES = 48


def write_ply(path: Path, xyz: np.ndarray, rgb: np.ndarray, motion: np.ndarray | None = None) -> None:
    fields = [("x", "<f4"), ("y", "<f4"), ("z", "<f4"), ("red", "u1"), ("green", "u1"), ("blue", "u1")]
    if motion is not None:
        fields += [("motion_x", "<f4"), ("motion_y", "<f4"), ("motion_z", "<f4")]
    v = np.empty(len(xyz), dtype=fields)
    for i, k in enumerate("xyz"):
        v[k] = xyz[:, i]
        if motion is not None:
            v[f"motion_{k}"] = motion[:, i]
    for i, k in enumerate(("red", "green", "blue")):
        v[k] = rgb[:, i]
    names = {"<f4": "float", "u1": "uchar"}
    head = ["ply", "format binary_little_endian 1.0", f"element vertex {len(v)}",
            *[f"property {names[t]} {n}" for n, t in fields], "end_header"]
    path.write_bytes(("\n".join(head) + "\n").encode() + v.tobytes())


def frame_points(depth, rgb, K, step: int, motion=None, valid=None):
    """1 フレームを step 画素おきの格子で点にする。格子は全フレームで同じなので、再生してもちらつかない。"""
    v, u = np.mgrid[step // 2:depth.shape[0]:step, step // 2:depth.shape[1]:step]
    v, u = v.ravel(), u.ravel()
    z = depth[v, u].astype(np.float64)
    ok = np.isfinite(z) & (z > 0)
    if valid is not None:
        ok &= valid[v, u].astype(bool)
    m = None
    if motion is not None:
        m = motion[v, u].astype(np.float64)
        ok &= np.isfinite(m).all(axis=1)
    v, u, z = v[ok], u[ok], z[ok]
    xyz = np.stack([(u - K[0, 2]) * z / K[0, 0], (v - K[1, 2]) * z / K[1, 1], z], axis=1)
    return xyz, rgb[v, u], m[ok] if m is not None else None


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--npz", required=True, type=Path)
    ap.add_argument("--out-dir", required=True, type=Path)
    ap.add_argument("--name", required=True, help="ファイル名の先頭")
    ap.add_argument("--fps", required=True, type=float, help="列の 1 秒あたりのフレーム数 (元の動画の fps / 間引きの幅)")
    ap.add_argument("--max-points", type=int, default=20_000, help="1 フレームの点数の上限。1 枚だけなら 200000 にする")
    a = ap.parse_args()

    d = np.load(a.npz)
    depth, rgb, K = d["depth"], d["rgb"], d["K"].astype(np.float64)
    motion = d["motion"] if "motion" in d else None
    valid = d["valid"] if "valid" in d else None
    if depth.ndim == 2:
        depth, rgb = depth[None], rgb[None]
        motion = None if motion is None else motion[None]
        valid = None if valid is None else valid[None]
    T, H, W = depth.shape
    if K.ndim == 2:
        K = np.broadcast_to(K, (T, 3, 3))
    for name, got, want in (("rgb", rgb.shape, (T, H, W, 3)), ("K", K.shape, (T, 3, 3)),
                            ("motion", None if motion is None else motion.shape, (T, H, W, 3)),
                            ("valid", None if valid is None else valid.shape, (T, H, W))):
        if got is not None and tuple(got) != want:
            print(f"FAIL: {name} is {tuple(got)}, expected {want}", file=sys.stderr)
            return 1
    if T > MAX_FRAMES:
        print(f"FAIL: {T} frames, at most {MAX_FRAMES}; cut the clip or thin it out first", file=sys.stderr)
        return 1

    step = max(1, int(np.ceil(np.sqrt(H * W / a.max_points))))
    a.out_dir.mkdir(parents=True, exist_ok=True)
    files, counts = [], []
    for t in range(T):
        xyz, col, m = frame_points(depth[t], rgb[t], K[t], step, None if motion is None else motion[t],
                                   None if valid is None else valid[t])
        if not len(xyz):
            print(f"FAIL: frame {t} has no valid depth", file=sys.stderr)
            return 1
        path = a.out_dir / f"{a.name}_{t:04d}.ply"
        write_ply(path, xyz, col, m)
        files.append(str(path))
        counts.append(len(xyz))
    print(json.dumps({"output_paths": files, "metadata": {
        "format": "ply", "point_count": max(counts), "has_color": True, "coord_convention": "opencv",
        **({"sequence": {"fps": a.fps, "frames": T, "has_motion": motion is not None,
                         # 1 点が張る角度。ビューアはこれと奥行きから点の大きさを決め、奥の面もすき間なく見せる
                         "point_angle": round(float(step / K[:, 0, 0].mean()), 6)}} if T > 1 or motion is not None else {})}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
