"""Offline match analysis focused on the player nearest the camera.

The camera sits behind one baseline. Ball tracking logic is ported from the
Flutter app (lib/analysis.dart). Coordinates are video pixels unless noted.
"""
from __future__ import annotations

import math
from dataclasses import dataclass

import numpy as np

COURT_W = 10.97  # doubles width, m
COURT_L = 23.77  # length, m
# Court corners in metres, in the order the user clicks them:
# near-left, near-right, far-right, far-left (as seen from the camera).
COURT_CORNERS_M = [(0.0, 0.0), (COURT_W, 0.0), (COURT_W, COURT_L), (0.0, COURT_L)]

LEFT_SHOULDER, RIGHT_SHOULDER = 5, 6


@dataclass
class Ball:
    x: float
    y: float
    size: float
    conf: float


# --------------------------------------------------------------------------- tracking

def drop_static(frames: list[list[Ball]], cell: float, min_run: int) -> list[list[Ball]]:
    """Drops detections that stay in one spot for min_run+ frames: balls lying on
    the court, logos and lights, never the ball in play."""
    def key(b: Ball) -> tuple[int, int]:
        return int(b.x // cell), int(b.y // cell)

    seen: dict[tuple[int, int], list[int]] = {}
    for i, f in enumerate(frames):
        for k in {key(b) for b in f}:
            seen.setdefault(k, []).append(i)
    bad: set[tuple[int, tuple[int, int]]] = set()
    for k, idx in seen.items():
        s = 0
        for j in range(1, len(idx) + 1):
            if j == len(idx) or idx[j] - idx[j - 1] > 2:
                if idx[j - 1] - idx[s] + 1 >= min_run:
                    bad.update((idx[m], k) for m in range(s, j))
                s = j
    return [[b for b in f if (i, key(b)) not in bad] for i, f in enumerate(frames)]


class _Kf:
    """Constant-velocity Kalman filter on one axis."""

    def __init__(self, p: float):
        self.p, self.v = p, 0.0
        self.p00, self.p01, self.p11 = 100.0, 0.0, 100.0

    def predict(self, q: float) -> None:
        self.p += self.v
        n00 = self.p00 + 2 * self.p01 + self.p11 + q / 4
        n01 = self.p01 + self.p11 + q / 2
        self.p11 += q
        self.p00, self.p01 = n00, n01

    def update(self, z: float, r: float) -> None:
        s = self.p00 + r
        k0, k1, e = self.p00 / s, self.p01 / s, z - self.p
        self.p += k0 * e
        self.v += k1 * e
        self.p11 -= k1 * self.p01
        self.p01 *= 1 - k0
        self.p00 *= 1 - k0


def track_ball(frames: list[list[Ball]], width: float, height: float,
               start_conf: float = 0.35, keep_conf: float = 0.1,
               max_coast: int = 8) -> list[tuple[float, float, float | None] | None]:
    """Nearest-to-prediction association, asymmetric start/keep thresholds,
    coasting up to max_coast frames, killed when predicted out of frame.
    Returns (x, y, size) per frame; size is None while coasting."""
    out: list[tuple[float, float, float | None] | None] = [None] * len(frames)
    q, r = (width * 0.015) ** 2, (width * 0.004) ** 2
    gate = width * 0.08
    kx = ky = None
    miss = 0
    for i, f in enumerate(frames):
        pick = None
        if kx is not None:
            kx.predict(q)
            ky.predict(q)
            best = gate * (1 + miss * 0.5)
            for b in f:
                d = math.hypot(b.x - kx.p, b.y - ky.p)
                if b.conf >= keep_conf and d < best:
                    best, pick = d, b
            if pick is None:
                miss += 1
                outside = not (0 <= kx.p <= width and 0 <= ky.p <= height)
                if miss > max_coast or outside:
                    kx = ky = None
                else:
                    out[i] = (kx.p, ky.p, None)
                    continue
        if kx is None:
            for b in f:
                if b.conf >= start_conf and (pick is None or b.conf > pick.conf):
                    pick = b
            if pick is None:
                continue
            kx, ky = _Kf(pick.x), _Kf(pick.y)
        else:
            kx.update(pick.x, r)
            ky.update(pick.y, r)
        miss = 0
        out[i] = (kx.p, ky.p, pick.size)
    return out


# --------------------------------------------------------------------------- geometry

def homography(src: list[tuple[float, float]], dst: list[tuple[float, float]]) -> np.ndarray:
    """3x3 homography mapping 4 src points onto 4 dst points."""
    a, b = [], []
    for (x, y), (u, v) in zip(src, dst):
        a.append([x, y, 1, 0, 0, 0, -u * x, -u * y])
        a.append([0, 0, 0, x, y, 1, -v * x, -v * y])
        b += [u, v]
    h = np.linalg.solve(np.array(a, float), np.array(b, float))
    return np.append(h, 1.0).reshape(3, 3)


def apply_h(h: np.ndarray, x: float, y: float) -> tuple[float, float]:
    u, v, w = h @ np.array([x, y, 1.0])
    return u / w, v / w


def classify_side(ball_x: float, center_x: float, body_w: float, right_handed: bool) -> str | None:
    """Forehand when contact is on the dominant side of the body. The camera is
    behind the near player, so their right is screen-right. Left/right shoulder
    labels aren't used: at contact the shoulders overlap on screen and the pose
    model swaps them. None when the ball is too close to the body to call."""
    off = ball_x - center_x
    if abs(off) < 0.15 * body_w:
        return None
    return "forehand" if (off > 0) == right_handed else "backhand"


# --------------------------------------------------------------------------- players

Box = tuple[float, float, float, float, float]  # x1, y1, x2, y2, conf


def _feet(b: Box) -> tuple[float, float]:
    return (b[0] + b[2]) / 2, b[3]


def pick_players(persons: list[list[Box]], width: float, height: float,
                 to_court: np.ndarray | None) -> tuple[list[Box | None], list[Box | None]]:
    """Near player = person standing closest to the camera; far player = the
    biggest other person. With a court calibration, people standing off the
    court (spectators, other courts) are ignored."""
    def on_court(b: Box) -> bool:
        if to_court is None:
            return True
        cx, cy = apply_h(to_court, *_feet(b))
        return -2.5 <= cx <= COURT_W + 2.5 and -5 <= cy <= COURT_L + 5

    near: list[Box | None] = []
    far: list[Box | None] = []
    min_h = height * 0.04
    for ps in persons:
        cands = [p for p in ps if p[3] - p[1] >= min_h and on_court(p)]
        n = max(cands, key=lambda p: p[3], default=None)
        rest = [p for p in cands if p is not n and p[3] < (n[1] if n else height)]
        f = max(rest, key=lambda p: (p[2] - p[0]) * (p[3] - p[1]), default=None)
        near.append(n)
        far.append(f)
    return near, far


# --------------------------------------------------------------------------- events

def _segments(track: list, min_len: int) -> list[tuple[int, int]]:
    """Runs of consecutive tracked frames, as [start, end)."""
    segs, s = [], None
    for i, p in enumerate(track + [None]):
        if p is not None and s is None:
            s = i
        elif p is None and s is not None:
            if i - s >= min_len:
                segs.append((s, i))
            s = None
    return segs


def turning_points(track: list, fps: float, height: float, sign: int, prominence: float) -> list[int]:
    """Frames where the ball's screen height turns around.
    sign=+1: lowest point on screen (ball came towards the camera and leaves) -> near hit.
    sign=-1: highest point (ball went away and comes back) -> far hit."""
    w, span = max(1, round(0.1 * fps)), max(2, round(0.4 * fps))
    p = prominence * height
    cands: list[tuple[float, int]] = []
    for s, e in _segments(track, round(0.3 * fps)):
        y = np.array([sign * track[i][1] for i in range(s, e)])
        if len(y) >= 3:  # 3-tap smoothing, edges kept as-is
            y[1:-1] = np.convolve(y, np.ones(3) / 3, mode="valid")
        for i in range(1, len(y) - 1):
            if y[i] < y[max(0, i - w):i + w + 1].max():
                continue
            before, after = y[max(0, i - span):i], y[i + 1:i + 1 + span]
            if len(before) and len(after) and y[i] - before.min() > p and y[i] - after.min() > p:
                cands.append((y[i] - after.min(), s + i))
    # A bounce just before a hit also turns the ball on screen; the hit is the
    # turn the ball leaves fastest from, so keep the strongest within 0.6 s.
    kept: list[int] = []
    for _, i in sorted(cands, reverse=True):
        if all(abs(i - k) >= 0.6 * fps for k in kept):
            kept.append(i)
    return sorted(kept)


def analyze(balls: list[list[Ball]], persons: list[list[Box]], poses: dict[int, list],
            fps: float, width: float, height: float,
            corners: list[tuple[float, float]] | None = None,
            right_handed: bool = True) -> dict:
    """Ball track, near player's hits with forehand/backhand and estimated speed,
    rallies and summary stats.

    poses maps frame index -> 17 (x, y, conf) keypoints of the near player.
    corners: 4 court corners in pixels (near-left, near-right, far-right, far-left).
    """
    clean = drop_static(balls, cell=width * 0.01, min_run=round(fps))
    track = track_ball(clean, width, height)
    to_court = homography(corners, COURT_CORNERS_M) if corners else None
    near, far = pick_players(persons, width, height, to_court)

    near_turns = turning_points(track, fps, height, +1, 0.03)
    far_turns = turning_points(track, fps, height, -1, 0.01)

    hits = []
    for i in near_turns:
        box = near[i]
        if box is None:
            continue
        x1, y1, x2, y2, _ = box
        bw, bh = x2 - x1, y2 - y1
        bx, by = track[i][0], track[i][1]
        # The racket reaches about a body width beyond the shoulders.
        if not (x1 - 0.9 * bw <= bx <= x2 + 0.9 * bw and y1 - 0.3 * bh <= by <= y2):
            continue
        hit = {"frame": i, "t": i / fps, "x": bx, "y": by, "side": None,
               "speed_kmh": None, "speed_quality": None}
        kp = _nearest_pose(poses, i, fps)
        if kp and kp[LEFT_SHOULDER][2] > 0.3 and kp[RIGHT_SHOULDER][2] > 0.3:
            hit["side"] = classify_side(bx, (kp[LEFT_SHOULDER][0] + kp[RIGHT_SHOULDER][0]) / 2, bw, right_handed)
        if to_court is not None:
            hit.update(_speed(i, far_turns, near, far, to_court, fps))
        hits.append(hit)

    rallies = _rallies(sorted([h["frame"] for h in hits] + far_turns), fps)
    return {"track": track, "near": near, "hits": hits, "far_hits": far_turns,
            "rallies": rallies, "stats": _stats(hits, rallies)}


def _nearest_pose(poses: dict[int, list], i: int, fps: float) -> list | None:
    for d in range(0, max(1, round(0.1 * fps)) + 1):
        for j in (i - d, i + d):
            if j in poses:
                return poses[j]
    return None


def _speed(i: int, far_turns: list[int], near: list, far: list, to_court: np.ndarray, fps: float) -> dict:
    """Average speed from the near player's hit to the far player's return,
    using both players' feet on the court plane. The ball slows after the
    bounce, so this reads below the speed off the racket: an estimate."""
    nxt = next((f for f in far_turns if 0 < f - i <= 3 * fps), None)
    if nxt is None or far[nxt] is None or near[i] is None:
        return {}
    ax, ay = apply_h(to_court, *_feet(near[i]))
    bx, by = apply_h(to_court, *_feet(far[nxt]))
    dist = math.hypot(bx - ax, by - ay)
    kmh = dist / ((nxt - i) / fps) * 3.6
    if not (10 <= dist <= 40 and 15 <= kmh <= 200):
        return {}
    return {"speed_kmh": round(kmh, 1), "speed_quality": "estimated"}


def _rallies(hit_frames: list[int], fps: float) -> list[dict]:
    """Groups hits (both players) into rallies: a gap over 3.5 s ends one."""
    out, cur = [], []
    for f in hit_frames:
        if cur and f - cur[-1] > 3.5 * fps:
            out.append(cur)
            cur = []
        cur.append(f)
    if cur:
        out.append(cur)
    return [{"start": r[0] / fps, "end": r[-1] / fps, "shots": len(r)} for r in out if len(r) >= 2]


def _stats(hits: list[dict], rallies: list[dict]) -> dict:
    speeds = [h["speed_kmh"] for h in hits if h["speed_kmh"]]
    return {
        "hits": len(hits),
        "forehands": sum(h["side"] == "forehand" for h in hits),
        "backhands": sum(h["side"] == "backhand" for h in hits),
        "unclassified": sum(h["side"] is None for h in hits),
        "speed_avg": round(sum(speeds) / len(speeds), 1) if speeds else None,
        "speed_max": max(speeds) if speeds else None,
        "speed_samples": len(speeds),
        "rallies": len(rallies),
        "longest_rally": max((r["shots"] for r in rallies), default=0),
    }
