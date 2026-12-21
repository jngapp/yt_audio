"""Offline tests: yt-dlp extraction and googlevideo are faked.

Run: pip install -r requirements.txt pytest && pytest -q
Live smoke test: YTA_LIVE=1 pytest -q -k live
"""

import os
import time

import httpx
import pytest
from fastapi.testclient import TestClient

import app as server

DATA = bytes(i % 251 for i in range(100_000))


def _resolved(url: str = "https://gv.test/ok", available_at: int = 0) -> server.Resolved:
    return server.Resolved(
        url=url,
        headers={"User-Agent": "UA"},
        itag=140,
        ext="m4a",
        mime_type="audio/mp4",
        abr=129.5,
        content_length=len(DATA),
        duration=213.0,
        expires_at=int(time.time()) + 6 * 3600,
        available_at=available_at,
        client=None,
    )


def _upstream(request: httpx.Request) -> httpx.Response:
    if request.url.path.startswith("/expired"):
        return httpx.Response(403)
    start, end = 0, len(DATA) - 1
    rng = request.headers.get("range")
    if rng:
        a, b = rng.removeprefix("bytes=").split("-")
        start, end = int(a), min(int(b), end)
    return httpx.Response(206, content=DATA[start : end + 1])


@pytest.fixture()
def client(monkeypatch):
    calls = {"extract": 0, "urls": []}

    def fake_extract(video_id, pref, compat):
        calls["extract"] += 1
        return _resolved(calls["urls"].pop(0) if calls["urls"] else "https://gv.test/ok")

    server._cache.clear()
    monkeypatch.setattr(server, "_extract", fake_extract)
    monkeypatch.setattr(server, "http", httpx.AsyncClient(transport=httpx.MockTransport(_upstream)))
    monkeypatch.setattr(server, "API_KEY", "k")
    monkeypatch.setattr(server, "CHUNK_SIZE", 30_000)
    with TestClient(server.app) as c:
        c.calls = calls
        yield c


H = {"X-Api-Key": "k"}


def test_auth_required(client):
    assert client.get("/v1/audio/dQw4w9WgXcQ").status_code == 401
    assert client.get("/v1/audio/dQw4w9WgXcQ", headers={"X-Api-Key": "bad"}).status_code == 401


def test_info_and_cache(client):
    r = client.get("/v1/audio/dQw4w9WgXcQ?compat=m4a", headers=H)
    assert r.status_code == 200
    body = r.json()
    assert body["itag"] == 140 and body["content_length"] == len(DATA)
    assert body["client"] == "yt-dlp"
    client.get("/v1/audio/dQw4w9WgXcQ?compat=m4a", headers=H)
    assert client.calls["extract"] == 1


def test_validation(client):
    assert client.get("/v1/audio/bad", headers=H).status_code == 400
    assert client.get("/v1/audio/dQw4w9WgXcQ?pref=nope", headers=H).status_code == 400


def test_full_stream_in_chunks(client):
    r = client.get("/v1/audio/dQw4w9WgXcQ/stream", headers=H)
    assert r.status_code == 200
    assert r.content == DATA
    assert r.headers["content-type"] == "audio/mp4"


def test_ranges(client):
    r = client.get("/v1/audio/dQw4w9WgXcQ/stream", headers={**H, "Range": "bytes=1000-1999"})
    assert r.status_code == 206
    assert r.headers["content-range"] == f"bytes 1000-1999/{len(DATA)}"
    assert r.content == DATA[1000:2000]
    r = client.get("/v1/audio/dQw4w9WgXcQ/stream", headers={**H, "Range": "bytes=-10"})
    assert r.content == DATA[-10:]
    r = client.get("/v1/audio/dQw4w9WgXcQ/stream", headers={**H, "Range": "bytes=999999-"})
    assert r.status_code == 416


def test_head(client):
    r = client.head("/v1/audio/dQw4w9WgXcQ/stream", headers=H)
    assert r.status_code == 200
    assert r.headers["content-length"] == str(len(DATA))


def test_reresolves_on_403(client):
    client.calls["urls"] = ["https://gv.test/expired", "https://gv.test/ok"]
    r = client.get("/v1/audio/dQw4w9WgXcQ/stream", headers={**H, "Range": "bytes=0-999"})
    assert r.content == DATA[:1000]
    assert client.calls["extract"] == 2


def test_itag_mismatch(client):
    r = client.get("/v1/audio/dQw4w9WgXcQ/stream?itag=251", headers=H)
    assert r.status_code == 409


def test_config(client, monkeypatch, tmp_path):
    cfg = tmp_path / "c.json"
    cfg.write_text('{"schemaVersion": 1}')
    monkeypatch.setattr(server, "CONFIG_PATH", cfg)
    assert client.get("/v1/config").json() == {"schemaVersion": 1}


@pytest.mark.skipif(not os.environ.get("YTA_LIVE"), reason="set YTA_LIVE=1")
def test_live_resolve_and_stream(monkeypatch):
    monkeypatch.setattr(server, "API_KEY", None)
    server._cache.clear()
    with TestClient(server.app) as c:
        r = c.get("/v1/audio/dQw4w9WgXcQ?compat=m4a")
        assert r.status_code == 200, r.text
        s = c.get("/v1/audio/dQw4w9WgXcQ/stream?compat=m4a", headers={"Range": "bytes=0-65535"})
        assert s.status_code == 206 and len(s.content) == 65536
        assert s.content[4:8] == b"ftyp"
