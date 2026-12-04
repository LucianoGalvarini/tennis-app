"""Analysis jobs: download a Kick VOD (or take an upload), run the models over
every frame once, then compute stats. Stats are recomputed from the stored
detections whenever the court calibration changes, without re-running models."""
from __future__ import annotations

import gzip
import json
import os
import queue
import shutil
import subprocess
import threading
import time
import traceback
import uuid
from pathlib import Path
from urllib.parse import urlparse

import cv2

from . import analysis
from .analysis import Ball

DATA = Path(os.environ.get("TENIS_DATA", Path.home() / ".tenis-cv" / "data"))
JOBS = DATA / "jobs"
ANALYSIS_FPS = 30  # 60 fps sources are analysed every other frame
POSE_EVERY = 2     # pose on every 2nd analysed frame
VIDEO_EXTS = (".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi", ".mts", ".m2ts", ".ts", ".wmv")

_lock = threading.Lock()
_queue: "queue.Queue[str]" = queue.Queue()


def ffmpeg() -> str:
    import imageio_ffmpeg
    return imageio_ffmpeg.get_ffmpeg_exe()


# --------------------------------------------------------------------------- storage

def _dir(job_id: str) -> Path:
    # Ids are generated here; reject anything else so paths can't escape JOBS.
    if not job_id.isalnum():
        raise KeyError(job_id)
    return JOBS / job_id


def load(job_id: str) -> dict:
    p = _dir(job_id) / "job.json"
    if not p.exists():
        raise KeyError(job_id)
    return json.loads(p.read_text("utf-8"))


def save(job: dict) -> None:
    with _lock:
        p = _dir(job["id"]) / "job.json"
        tmp = p.with_suffix(".tmp")
        tmp.write_text(json.dumps(job, ensure_ascii=False), "utf-8")
        tmp.replace(p)


def update(job_id: str, **fields) -> dict:
    job = load(job_id)
    job.update(fields)
    save(job)
    return job


def list_jobs() -> list[dict]:
    if not JOBS.exists():
        return []
    jobs = []
    for d in JOBS.iterdir():
        try:
            jobs.append(load(d.name))
        except (KeyError, json.JSONDecodeError):
            pass
    return sorted(jobs, key=lambda j: j["created"], reverse=True)


def create(source: dict, title: str, enqueue: bool = True) -> dict:
    job_id = uuid.uuid4().hex[:12]
    _dir(job_id).mkdir(parents=True)
    job = {"id": job_id, "title": title, "source": source, "created": time.time(),
           "status": "queued", "stage": "En cola", "progress": 0.0, "error": None,
           "meta": None, "calibration": None, "right_handed": True}
    save(job)
    if enqueue:
        _queue.put(job_id)
    return job


def enqueue(job_id: str) -> None:
    _queue.put(job_id)


def validate_kick_url(url: str) -> str:
    u = urlparse(url.strip())
    host = (u.hostname or "").lower()
    if u.scheme != "https" or not (host == "kick.com" or host.endswith(".kick.com")):
        raise ValueError("El link tiene que ser de kick.com (https)")
    return u.geturl()


# --------------------------------------------------------------------------- pipeline

def worker() -> None:
    """Runs jobs one at a time: the GPU is the bottleneck."""
    for job in list_jobs():  # resume work interrupted by a restart
        if job["status"] in ("queued", "downloading", "processing"):
            _queue.put(job["id"])
    while True:
        job_id = _queue.get()
        try:
            _run(job_id)
        except Exception as e:  # keep the worker alive; the job shows the error
            traceback.print_exc()
            update(job_id, status="error", stage="Error", error=str(e))


def _run(job_id: str) -> None:
    d = _dir(job_id)
    job = load(job_id)
    video = d / "video.mp4"
    if not video.exists():
        update(job_id, status="downloading", stage="Descargando", progress=0.0)
        if job["source"]["kind"] == "kick":
            _download(job_id, job["source"]["url"], d)
        _make_playable(job_id, d)
    meta = _probe(video)
    update(job_id, meta=meta)
    _first_frame(video, d / "frame.jpg")
    if not (d / "raw.json.gz").exists():
        update(job_id, status="processing", stage="Analizando", progress=0.0)
        _infer(job_id, video, meta, d / "raw.json.gz")
    recompute(job_id)
    update(job_id, status="done", stage="Listo", progress=1.0)


def _download(job_id: str, url: str, d: Path) -> None:
    import yt_dlp

    def hook(s: dict) -> None:
        total = s.get("total_bytes") or s.get("total_bytes_estimate")
        if s.get("status") == "downloading" and total:
            update(job_id, progress=min(0.99, s.get("downloaded_bytes", 0) / total))

    opts = {
        # Up to 1080p is plenty for the near player and keeps downloads sane.
        "format": "bv*[height<=1080]+ba/b[height<=1080]/b",
        "outtmpl": str(d / "source.%(ext)s"),
        "merge_output_format": "mp4",
        "ffmpeg_location": ffmpeg(),
        "progress_hooks": [hook],
        "quiet": True,
        "noprogress": True,
    }
    with yt_dlp.YoutubeDL(opts) as y:
        info = y.extract_info(url, download=True)
    if info.get("title"):
        update(job_id, title=info["title"])


def _make_playable(job_id: str, d: Path) -> None:
    """Browsers play H.264 in MP4. Kick VODs only need a remux; iPhone HEVC
    uploads need a transcode."""
    src = next(p for p in d.iterdir() if p.stem == "source")
    cap = cv2.VideoCapture(str(src))
    fourcc = int(cap.get(cv2.CAP_PROP_FOURCC)).to_bytes(4, "little").decode("latin-1").lower()
    cap.release()
    h264 = fourcc in ("avc1", "h264", "x264")
    update(job_id, stage="Preparando video" if h264 else "Convirtiendo video (HEVC → H.264)")
    vcodec = ["-c:v", "copy"] if h264 else ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20"]
    subprocess.run([ffmpeg(), "-y", "-loglevel", "error", "-i", str(src), *vcodec,
                    "-c:a", "aac", "-movflags", "+faststart", str(d / "video.mp4")], check=True)
    src.unlink()


def _probe(video: Path) -> dict:
    cap = cv2.VideoCapture(str(video))
    fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
    meta = {"fps": fps, "width": cap.get(cv2.CAP_PROP_FRAME_WIDTH),
            "height": cap.get(cv2.CAP_PROP_FRAME_HEIGHT),
            "frames": int(cap.get(cv2.CAP_PROP_FRAME_COUNT))}
    cap.release()
    meta["stride"] = max(1, round(fps / ANALYSIS_FPS))
    meta["analysis_fps"] = fps / meta["stride"]
    meta["duration"] = meta["frames"] / fps
    return meta


def _first_frame(video: Path, out: Path) -> None:
    if out.exists():
        return
    cap = cv2.VideoCapture(str(video))
    cap.set(cv2.CAP_PROP_POS_FRAMES, min(30, cap.get(cv2.CAP_PROP_FRAME_COUNT) - 1))
    ok, f = cap.read()
    cap.release()
    if ok:
        cv2.imwrite(str(out), f, [cv2.IMWRITE_JPEG_QUALITY, 90])


def _reader(video: Path, stride: int, q: "queue.Queue") -> None:
    """Decodes on its own thread so the GPU never waits for the decoder."""
    cap = cv2.VideoCapture(str(video))
    i = 0
    while True:
        ok = cap.grab()
        if not ok:
            break
        if i % stride == 0:
            ok, f = cap.retrieve()
            if ok:
                q.put(f)
        i += 1
    cap.release()
    q.put(None)


def _infer(job_id: str, video: Path, meta: dict, out: Path) -> None:
    from .vision import Detector, Pose
    det, pose = Detector(), Pose()
    q: "queue.Queue" = queue.Queue(maxsize=16)
    threading.Thread(target=_reader, args=(video, meta["stride"], q), daemon=True).start()
    total = max(1, meta["frames"] // meta["stride"])
    balls, persons, poses = [], [], {}
    t0, last = time.time(), 0.0
    while (f := q.get()) is not None:
        i = len(balls)
        b, p = det(f)
        balls.append([[round(x.x, 1), round(x.y, 1), round(x.size, 1), round(x.conf, 3)] for x in b])
        persons.append([[round(v, 1) for v in box[:4]] + [round(box[4], 3)] for box in p])
        if i % POSE_EVERY == 0:
            poses[i] = [[[round(v, 1) for v in box[:4]] + [round(box[4], 3)],
                         [[round(x, 1), round(y, 1), round(c, 2)] for x, y, c in kp]] for box, kp in pose(f)]
        if time.time() - last > 1:
            last = time.time()
            rate = i / max(1e-6, last - t0)
            eta = (total - i) / rate if rate else 0
            update(job_id, progress=min(0.99, i / total), stage=f"Analizando · faltan ~{int(eta // 60)} min {int(eta % 60)} s")
    with gzip.open(out, "wt", encoding="utf-8") as fh:
        json.dump({"balls": balls, "persons": persons, "poses": poses}, fh)


def _iou(a: list, b: list) -> float:
    x1, y1, x2, y2 = max(a[0], b[0]), max(a[1], b[1]), min(a[2], b[2]), min(a[3], b[3])
    inter = max(0, x2 - x1) * max(0, y2 - y1)
    union = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / union if union > 0 else 0


def recompute(job_id: str) -> dict:
    """Stats from stored detections plus the current calibration."""
    d = _dir(job_id)
    job = load(job_id)
    meta = job["meta"]
    with gzip.open(d / "raw.json.gz", "rt", encoding="utf-8") as fh:
        raw = json.load(fh)
    balls = [[Ball(*b) for b in f] for f in raw["balls"]]
    persons = [[tuple(p) for p in f] for f in raw["persons"]]
    corners = job["calibration"]
    res0 = analysis.analyze(balls, persons, {}, meta["analysis_fps"], meta["width"], meta["height"],
                            [tuple(c) for c in corners] if corners else None, job["right_handed"])
    # Pose of the near player: the pose detection overlapping the near box.
    poses = {}
    for k, cand in raw["poses"].items():
        i = int(k)
        nb = res0["near"][i] if i < len(res0["near"]) else None
        if nb is None or not cand:
            continue
        box, kps = max(cand, key=lambda c: _iou(c[0], nb))
        if _iou(box, nb) > 0.3:
            poses[i] = kps
    res = analysis.analyze(balls, persons, poses, meta["analysis_fps"], meta["width"], meta["height"],
                           [tuple(c) for c in corners] if corners else None, job["right_handed"])
    result = {
        "meta": meta,
        "calibrated": bool(corners),
        "stats": res["stats"],
        "hits": res["hits"],
        "rallies": res["rallies"],
        "track": [[round(p[0]), round(p[1])] if p else None for p in res["track"]],
        "near": [[round(v) for v in b[:4]] if b else None for b in res["near"]],
        "poses": {i: [[round(x), round(y), c] for x, y, c in kp] for i, kp in poses.items()},
    }
    (d / "result.json").write_text(json.dumps(result), "utf-8")
    return result


def set_calibration(job_id: str, corners: list | None, right_handed: bool) -> None:
    if corners:  # raises on degenerate corners, before anything is stored
        analysis.homography([tuple(c) for c in corners], analysis.COURT_CORNERS_M)
    update(job_id, calibration=corners, right_handed=right_handed)
    if (_dir(job_id) / "raw.json.gz").exists():
        recompute(job_id)


def save_upload(job_id: str, filename: str, fileobj) -> None:
    ext = Path(filename).suffix.lower() or ".mp4"
    if ext not in VIDEO_EXTS:
        raise ValueError(f"Formato no soportado. Usá uno de: {', '.join(VIDEO_EXTS)}")
    with open(_dir(job_id) / f"source{ext}", "wb") as fh:
        shutil.copyfileobj(fileobj, fh, 1024 * 1024)
