"""Web app: paste a Kick VOD link (or upload a video), follow the analysis,
calibrate the court and watch the results."""
from __future__ import annotations

import hmac
import os
import secrets
import threading
from pathlib import Path

from fastapi import FastAPI, File, HTTPException, Request, UploadFile
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

from . import jobs

STATIC = Path(__file__).resolve().parent.parent / "static"


def _load_key() -> str:
    """Moderator key: TENIS_KEY, else one generated once and kept next to the
    data (never in the repo)."""
    if os.environ.get("TENIS_KEY"):
        return os.environ["TENIS_KEY"]
    p = jobs.DATA / "moderator-key.txt"
    if not p.exists():
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(secrets.token_urlsafe(12), "utf-8")
    return p.read_text("utf-8").strip()


KEY = _load_key()
if not os.environ.get("TENIS_KEY"):
    print(f"Clave de moderador en {jobs.DATA / 'moderator-key.txt'}", flush=True)


app = FastAPI(title="Tenis CV")


@app.middleware("http")
async def moderator(request: Request, call_next):
    """Changes need the key; watching results doesn't. Checked before the body
    is read, so uploads without the key never reach the disk."""
    if request.method not in ("GET", "HEAD") and not hmac.compare_digest(
            request.headers.get("x-key", "").encode(), KEY.encode()):
        return JSONResponse({"detail": "Clave de moderador incorrecta"}, status_code=401)
    return await call_next(request)


app.add_middleware(GZipMiddleware, minimum_size=2048)
app.mount("/static", StaticFiles(directory=STATIC), name="static")


@app.on_event("startup")
def _start_worker() -> None:
    threading.Thread(target=jobs.worker, daemon=True).start()


def _job(job_id: str) -> dict:
    try:
        return jobs.load(job_id)
    except KeyError:
        raise HTTPException(404, "No existe ese análisis")


def _file(job_id: str, name: str) -> Path:
    _job(job_id)
    p = jobs.JOBS / job_id / name
    if not p.exists():
        raise HTTPException(404, "Todavía no está disponible")
    return p


@app.get("/")
def index() -> FileResponse:
    return FileResponse(STATIC / "index.html")


@app.get("/job/{job_id}")
def job_page(job_id: str) -> FileResponse:
    _job(job_id)
    return FileResponse(STATIC / "job.html")


@app.post("/api/check")
def check_key() -> dict:
    """Lets the page validate the key before sending a large upload."""
    return {"ok": True}


class NewJob(BaseModel):
    url: str


@app.post("/api/jobs")
def create_job(body: NewJob) -> dict:
    try:
        url = jobs.validate_kick_url(body.url)
    except ValueError as e:
        raise HTTPException(400, str(e))
    return jobs.create({"kind": "kick", "url": url}, title=url)


@app.post("/api/jobs/upload")
def upload_job(file: UploadFile = File(...)) -> dict:
    if Path(file.filename or "").suffix.lower() not in jobs.VIDEO_EXTS:
        raise HTTPException(400, f"Formato no soportado. Usá uno de: {', '.join(jobs.VIDEO_EXTS)}")
    job = jobs.create({"kind": "upload", "name": file.filename}, title=file.filename or "Video", enqueue=False)
    try:
        jobs.save_upload(job["id"], file.filename or "video.mp4", file.file)
    except ValueError as e:
        jobs.update(job["id"], status="error", stage="Error", error=str(e))
        raise HTTPException(400, str(e))
    jobs.enqueue(job["id"])
    return job


@app.get("/api/jobs")
def list_jobs() -> list[dict]:
    return jobs.list_jobs()


@app.get("/api/jobs/{job_id}")
def get_job(job_id: str) -> dict:
    return _job(job_id)


@app.get("/api/jobs/{job_id}/frame.jpg")
def frame(job_id: str) -> FileResponse:
    return FileResponse(_file(job_id, "frame.jpg"))


@app.get("/api/jobs/{job_id}/video")
def video(job_id: str) -> FileResponse:
    # FileResponse answers Range requests, so the player can seek.
    return FileResponse(_file(job_id, "video.mp4"), media_type="video/mp4")


@app.get("/api/jobs/{job_id}/result")
def result(job_id: str) -> FileResponse:
    return FileResponse(_file(job_id, "result.json"), media_type="application/json")


class Calibration(BaseModel):
    corners: list[list[float]] | None = Field(None, description="near-left, near-right, far-right, far-left, px")
    right_handed: bool = True


@app.post("/api/jobs/{job_id}/calibration")
def calibrate(job_id: str, body: Calibration) -> dict:
    _job(job_id)
    if body.corners is not None and (len(body.corners) != 4 or any(len(c) != 2 for c in body.corners)):
        raise HTTPException(400, "Hacen falta 4 esquinas")
    try:
        jobs.set_calibration(job_id, body.corners, body.right_handed)
    except Exception as e:  # e.g. degenerate corners make the homography singular
        raise HTTPException(400, f"No se pudo calibrar: {e}")
    return jobs.load(job_id)
