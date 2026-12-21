FROM denoland/deno:bin-2.9.9 AS deno

FROM python:3.12-slim

COPY --from=deno /deno /usr/local/bin/deno

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    YTA_CONFIG_PATH=/app/config/yt_audio_config.json

WORKDIR /app
COPY requirements.txt .
RUN pip install -r requirements.txt \
    && useradd --create-home --uid 10001 yta \
    && chown -R yta /usr/local/lib/python3.12/site-packages /usr/local/bin

COPY app.py entrypoint.sh ./
COPY config/ ./config/
RUN chmod +x entrypoint.sh

USER yta
EXPOSE 8080
HEALTHCHECK --interval=60s --timeout=5s CMD python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:8080/healthz')"
ENTRYPOINT ["./entrypoint.sh"]
