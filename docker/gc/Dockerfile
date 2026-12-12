# matrix-gc — single-member room garbage collector for Synapse.
# Pure stdlib Python, no third-party deps; slim base keeps the image tiny.
# Published as ghcr.io/aws300/matrix:gc (linux/arm64 + linux/amd64) by
# `scripts/deploy.sh gc`.
FROM python:3.13-slim

LABEL org.opencontainers.image.source="https://github.com/aws300/matrix" \
      org.opencontainers.image.description="matrix-gc: single-member room cleanup for Synapse" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /app
COPY gc.py /app/gc.py

# Run as a non-root user. A numeric UID needs no RUN step, so the image
# cross-builds for every platform without emulation.
USER 1000:1000

ENTRYPOINT ["python3", "-u", "/app/gc.py"]
