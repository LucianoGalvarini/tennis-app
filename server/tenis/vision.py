"""YOLO26 ONNX inference (ball + people, and pose) on DirectML, CPU fallback."""
from __future__ import annotations

from pathlib import Path

import cv2
import numpy as np
import onnxruntime as ort

from .analysis import Ball, Box

MODELS = Path(__file__).resolve().parent.parent / "models"
PERSON, SPORTS_BALL = 0, 32  # COCO class ids
PROVIDERS = ["DmlExecutionProvider", "CPUExecutionProvider"]


class _Model:
    def __init__(self, name: str):
        self.s = ort.InferenceSession(str(MODELS / name), providers=PROVIDERS)
        inp = self.s.get_inputs()[0]
        self.name, self.size = inp.name, inp.shape[2]

    def run(self, frame: np.ndarray) -> tuple[np.ndarray, float, float, float]:
        """Letterboxes the frame to the model size; returns raw output (C, N)
        plus the scale and padding to map boxes back to frame pixels."""
        h, w = frame.shape[:2]
        r = self.size / max(h, w)
        nw, nh = round(w * r), round(h * r)
        px, py = (self.size - nw) // 2, (self.size - nh) // 2
        img = np.full((self.size, self.size, 3), 114, np.uint8)
        img[py:py + nh, px:px + nw] = cv2.resize(frame, (nw, nh), interpolation=cv2.INTER_LINEAR)
        x = cv2.dnn.blobFromImage(img, 1 / 255, swapRB=True)
        return self.s.run(None, {self.name: x})[0][0], r, px, py


def _boxes(out: np.ndarray, scores: np.ndarray, thr: float, r: float, px: float, py: float,
           nms: float = 0.5) -> list[tuple[np.ndarray, float, int]]:
    """Filters by score, applies NMS, returns (xyxy in frame px, score, column)."""
    idx = np.flatnonzero(scores > thr)
    if len(idx) == 0:
        return []
    cx, cy, bw, bh = out[0, idx], out[1, idx], out[2, idx], out[3, idx]
    xywh = np.stack([cx - bw / 2, cy - bh / 2, bw, bh], 1)
    keep = cv2.dnn.NMSBoxes(xywh.tolist(), scores[idx].tolist(), thr, nms)
    res = []
    for k in np.array(keep).flatten():
        x1, y1, w, h = xywh[k]
        xyxy = np.array([(x1 - px) / r, (y1 - py) / r, (x1 + w - px) / r, (y1 + h - py) / r])
        res.append((xyxy, float(scores[idx[k]]), int(idx[k])))
    return res


class Detector:
    """Ball candidates and people from one 1280 px pass (small ball needs the resolution)."""

    def __init__(self):
        self.m = _Model("yolo26n.onnx")

    def __call__(self, frame: np.ndarray) -> tuple[list[Ball], list[Box]]:
        out, r, px, py = self.m.run(frame)
        balls = [Ball(float((b[0] + b[2]) / 2), float((b[1] + b[3]) / 2),
                      float((b[2] - b[0] + b[3] - b[1]) / 2), s)
                 for b, s, _ in _boxes(out, out[4 + SPORTS_BALL], 0.1, r, px, py, nms=0.3)]
        people = [(*map(float, b), s) for b, s, _ in _boxes(out, out[4 + PERSON], 0.4, r, px, py)]
        return balls, people


class Pose:
    """17 COCO keypoints for every person in the frame."""

    def __init__(self):
        self.m = _Model("yolo26n-pose.onnx")

    def __call__(self, frame: np.ndarray) -> list[tuple[Box, list[tuple[float, float, float]]]]:
        out, r, px, py = self.m.run(frame)
        res = []
        for b, s, i in _boxes(out, out[4], 0.4, r, px, py):
            k = out[5:, i].reshape(17, 3)
            kps = [(float((x - px) / r), float((y - py) / r), float(c)) for x, y, c in k]
            res.append(((*map(float, b), s), kps))
        return res
