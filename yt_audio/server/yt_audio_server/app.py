"""yt_audio fallback server.

Resolves YouTube audio with yt-dlp (in-process, auto-updated) and streams the
bytes with HTTP Range support. Streaming through the server is required
because googlevideo URLs are bound to the IP address that requested them.

Endpoints:
  GET       /v1/audio/{id}?pref=balanced|fastStart|bestQuality&compat=m4a|any
  GET|HEAD  /v1/audio/{id}/stream?pref=..&compat=..&itag=..
  GET       /v1/config   remote client config for the yt_audio Dart package
  GET       /healthz
"""

from __future__ import annotations

import asyncio
import hmac
import logging
import os
import re
import time
from dataclasses import dataclass
from pathlib import Path

import httpx
import yt_dlp
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, JSONResponse, Response, StreamingResponse

log = logging.getLogger("yt_audio_server")
logging.basicConfig(level=os.environ.get("YTA_LOG_LEVEL", "INFO"))

API_KEY = os.environ.get("YTA_API_KEY") or None
CONFIG_PATH = Path(os.environ.get("YTA_CONFIG_PATH", "/app/config/yt_audio_config.json"))
POT_PROVIDER_URL = os.environ.get("YTA_POT_PROVIDER_URL")  # e.g. http://bgutil:4416
COOKIES_FILE = os.environ.get("YTA_COOKIES_FILE")
# JS-less clients first: their formats are not gated behind pre-roll ads.
# "default" appends yt-dlp's own (auto-updated) default clients.
PLAYER_CLIENTS = [c for c in os.environ.get("YTA_PLAYER_CLIENTS", "visionos,default").split(",") if c]
CHUNK_SIZE = int(os.environ.get("YTA_CHUNK_SIZE", str(10 * 1024 * 1024)))
CACHE_MARGIN = 10 * 60
VIDEO_ID_RE = re.compile(r"^[A-Za-z0-9_-]{11}$")

FORMATS = {
    # compat=m4a: AAC only (iOS AVPlayer). compat=any: AAC or Opus.
    ("m4a", "balanced"): "140/bestaudio[ext=m4a]",
    ("m4a", "fastStart"): "139/140/worstaudio[ext=m4a]",
    ("m4a", "bestQuality"): "bestaudio[ext=m4a]",
    ("any", "balanced"): "140/251/bestaudio",
    ("any", "fastStart"): "249/139/250/140/worstaudio",
    ("any", "bestQuality"): "bestaudio",
}

app = FastAPI(title="yt_audio_server", docs_url=None, redoc_url=None)
http = httpx.AsyncClient(timeout=httpx.Timeout(20.0, read=60.0), follow_redirects=True)


@dataclass
class Resolved:
    url: str
    headers: dict[str, str]
    itag: int
    ext: str
    mime_type: str
    abr: float | None
    content_length: int | None
    duration: float | None
    expires_at: int
    available_at: int
    client: str | None

    def public(self) -> dict:
        return {
            "itag": self.itag,
            "ext": self.ext,
            "mime_type": self.mime_type,
            "abr": self.abr,
            "content_length": self.content_length,
            "duration": self.duration,
            "expires_at": self.expires_at,
            "client": self.client or "yt-dlp",
        }


_cache: dict[tuple[str, str, str], Resolved] = {}
_locks: dict[tuple[str, str, str], asyncio.Lock] = {}


def _ydl_opts(fmt: str) -> dict:
    opts: dict = {
        "quiet": True,
        "no_warnings": True,
        "skip_download": True,
        "noplaylist": True,
        "format": fmt,
        "js_runtimes": {"deno": {}, "node": {}},
        "extractor_args": {"youtube": {"player_client": PLAYER_CLIENTS}} if PLAYER_CLIENTS else {},
    }
    if POT_PROVIDER_URL:
        opts["extractor_args"]["youtubepot-bgutilhttp"] = {"base_url": [POT_PROVIDER_URL]}
    if COOKIES_FILE:
        opts["cookiefile"] = COOKIES_FILE
    return opts


def _extract(video_id: str, pref: str, compat: str) -> Resolved:
    fmt = FORMATS[(compat, pref)]
    with yt_dlp.YoutubeDL(_ydl_opts(fmt)) as ydl:
        info = ydl.extract_info(f"https://www.youtube.com/watch?v={video_id}", download=False)
    chosen = (info.get("requested_formats") or [info])[0]
    url = chosen["url"]
    expire = re.search(r"[?&]expire=(\d+)", url)
    ext = chosen.get("ext") or "m4a"
    return Resolved(
        url=url,
        headers=dict(chosen.get("http_headers") or {}),
        itag=int(chosen.get("format_id", "0").split("-")[0]),
        ext=ext,
        mime_type="audio/webm" if ext == "webm" else "audio/mp4",
        abr=chosen.get("abr"),
        content_length=chosen.get("filesize"),
        duration=info.get("duration"),
        expires_at=int(expire.group(1)) if expire else int(time.time()) + 3600,
        # googlevideo answers 403 until pre-roll ads would have finished.
        available_at=int(chosen.get("available_at") or 0),
        client=chosen.get("__yt_dlp_client"),
    )


async def resolve(video_id: str, pref: str, compat: str, force: bool = False) -> Resolved:
    if not VIDEO_ID_RE.match(video_id):
        raise HTTPException(400, "invalid video id")
    if (compat, pref) not in FORMATS:
        raise HTTPException(400, "invalid pref/compat")
    key = (video_id, pref, compat)
    lock = _locks.setdefault(key, asyncio.Lock())
    async with lock:
        cached = _cache.get(key)
        if cached and not force and cached.expires_at - CACHE_MARGIN > time.time():
            return cached
        try:
            resolved = await asyncio.to_thread(_extract, video_id, pref, compat)
        except yt_dlp.utils.DownloadError as e:
            msg = str(e)
            status = 404 if any(s in msg for s in ("unavailable", "Private video", "removed")) else 502
            raise HTTPException(status, msg) from e
        wait = resolved.available_at - time.time()
        if wait > 0:
            await asyncio.sleep(wait + 0.5)
        if resolved.content_length is None:
            resolved.content_length = await _probe_length(resolved)
        _cache[key] = resolved
        return resolved


async def _probe_length(r: Resolved) -> int | None:
    resp = await http.get(r.url, headers={**r.headers, "Range": "bytes=0-0"})
    match = re.search(r"/(\d+)$", resp.headers.get("content-range", ""))
    return int(match.group(1)) if match else None


def _check_auth(request: Request) -> None:
    if API_KEY is None:
        return
    supplied = request.headers.get("x-api-key") or request.query_params.get("key") or ""
    if not hmac.compare_digest(supplied, API_KEY):
        raise HTTPException(401, "unauthorized")


@app.get("/healthz")
async def healthz() -> dict:
    return {"ok": True, "yt_dlp": yt_dlp.version.__version__}


@app.get("/v1/config")
async def config() -> Response:
    if not CONFIG_PATH.exists():
        raise HTTPException(404, "config not found")
    return FileResponse(CONFIG_PATH, media_type="application/json")


@app.get("/v1/audio/{video_id}")
async def audio_info(
    video_id: str,
    request: Request,
    pref: str = Query("balanced"),
    compat: str = Query("any"),
) -> JSONResponse:
    _check_auth(request)
    resolved = await resolve(video_id, pref, compat)
    return JSONResponse(resolved.public())


_RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")


@app.api_route("/v1/audio/{video_id}/stream", methods=["GET", "HEAD"])
async def audio_stream(
    video_id: str,
    request: Request,
    pref: str = Query("balanced"),
    compat: str = Query("any"),
    itag: int | None = Query(None),
) -> Response:
    _check_auth(request)
    resolved = await resolve(video_id, pref, compat)
    if itag is not None and resolved.itag != itag:
        raise HTTPException(409, f"itag changed ({resolved.itag})")
    total = resolved.content_length
    if total is None:
        raise HTTPException(502, "unknown content length")

    start, end, partial = 0, total - 1, False
    match = _RANGE_RE.match(request.headers.get("range", ""))
    if match:
        a, b = match.groups()
        partial = True
        if a == "":
            start = max(0, total - int(b))
        else:
            start = int(a)
            if b:
                end = min(int(b), total - 1)
    if start >= total or start > end:
        return Response(status_code=416, headers={"Content-Range": f"bytes */{total}"})

    headers = {
        "Accept-Ranges": "bytes",
        "Content-Length": str(end - start + 1),
        "Cache-Control": "no-store",
    }
    if partial:
        headers["Content-Range"] = f"bytes {start}-{end}/{total}"
    status = 206 if partial else 200
    if request.method == "HEAD":
        return Response(status_code=status, headers=headers, media_type=resolved.mime_type)

    async def body():
        current = resolved
        pos, refreshed = start, False
        while pos <= end:
            chunk_end = min(pos + CHUNK_SIZE - 1, end)
            req_headers = {**current.headers, "Range": f"bytes={pos}-{chunk_end}"}
            async with http.stream("GET", current.url, headers=req_headers) as upstream:
                if upstream.status_code not in (200, 206):
                    if refreshed:
                        log.warning("upstream %s for %s after refresh", upstream.status_code, video_id)
                        return
                    log.info("upstream %s for %s, re-resolving", upstream.status_code, video_id)
                    fresh = await resolve(video_id, pref, compat, force=True)
                    if fresh.itag != current.itag or fresh.content_length != total:
                        return
                    current, refreshed = fresh, True
                    continue
                refreshed = False
                received = 0
                async for data in upstream.aiter_bytes():
                    received += len(data)
                    yield data
                if received == 0:
                    return
                pos += received

    return StreamingResponse(body(), status_code=status, headers=headers, media_type=resolved.mime_type)
