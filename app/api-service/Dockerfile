# ─────────────────────────────────────────────────────────────
# Multi-Cloud DR — API Service Dockerfile
# Multi-stage build for minimal, secure production image
# ─────────────────────────────────────────────────────────────

# Stage 1: Build dependencies
FROM python:3.11-slim AS builder

WORKDIR /build

# Install build dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    gcc \
    libpq-dev \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --upgrade pip && \
    pip install --no-cache-dir --user -r requirements.txt

# ─────────────────────────────────────────────
# Stage 2: Runtime image (minimal)
# ─────────────────────────────────────────────
FROM python:3.11-slim AS runtime

ARG BUILD_DATE
ARG GIT_SHA

LABEL maintainer="devops@yourdomain.com" \
      version="1.0.0" \
      description="MCDR API Service" \
      build_date="${BUILD_DATE}" \
      git_sha="${GIT_SHA}"

# Security: run as non-root user
RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser

# Runtime dependencies only
RUN apt-get update && apt-get install -y --no-install-recommends \
    libpq5 \
    curl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Copy Python packages from builder
COPY --from=builder /root/.local /home/appuser/.local

# Copy application code
COPY --chown=appuser:appuser . .

# Switch to non-root user
USER appuser

ENV PATH=/home/appuser/.local/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8000

EXPOSE 8000

# Health check for Docker
HEALTHCHECK --interval=15s --timeout=5s --start-period=30s --retries=3 \
    CMD curl -f http://localhost:8000/health/live || exit 1

# Use gunicorn in production, uvicorn in dev
CMD ["python", "-m", "uvicorn", "app:app", \
     "--host", "0.0.0.0", \
     "--port", "8000", \
     "--workers", "4", \
     "--timeout-keep-alive", "30", \
     "--access-log"]
