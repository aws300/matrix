# matrix-gc — single-member room garbage collector for Synapse.
# Pure stdlib Python, no third-party deps; slim base keeps the image tiny.
FROM python:3.13-slim

WORKDIR /app
COPY gc.py /app/gc.py

# Run as a non-root user.
RUN useradd --system --uid 1000 gc
USER gc

ENTRYPOINT ["python3", "-u", "/app/gc.py"]
