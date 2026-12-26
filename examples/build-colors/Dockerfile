# Copy a small artifact so BuildKit runs both stages.
FROM debian:bookworm-slim AS deb
RUN apt-get update && apt-get install -y --no-install-recommends hello \
    && hello > /greeting

FROM python:3.13-alpine
COPY --from=deb /greeting /greeting
RUN apk add --no-cache jq
RUN python -m pip install --no-cache-dir --disable-pip-version-check \
    --progress-bar off idna==3.10

# Synthetic diagnostics keep the error example reproducible without failing the build.
RUN cat /greeting && printf '%s\n' \
    '2026-01-02 12:34:56 Compiling demo v1.2.3' \
    'Finished in 125ms' \
    'WARNING retrying http://127.0.0.1:8080/health' \
    'ERROR simulated timeout (demo only)' \
    'Successfully installed demo-1.2.3' \
    'Resolved 3 packages in 24ms' \
    ' + httpx==0.28.1' \
    'npm warn deprecated example' \
    'added 42 packages in 2s' \
    'go: downloading example.org/demo v1.2.3' \
    'INFO Listening on [::1]:8080' \
    '127.0.0.1 "GET /health HTTP/1.1" 200 1.2 KiB' \
    'POST /demo 404 3ms' \
    'level=warn method=POST status=503 elapsed=1.5s msg="demo retry"' \
    '{"level":"info","status":200,"cached":true,"size":"512KB"}' \
    'Plain text for comparison'
CMD ["cat", "/greeting"]
