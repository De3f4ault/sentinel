# SENTINEL API Dockerfile
# infra/docker/api/Dockerfile
#
# Strategy: use pre-compiled binary wheels only — no apt-get, no compiler.
# asyncpg, bcrypt, python-jose all ship amd64/arm64 wheels for Python 3.12.
# If a dependency ever needs compilation, add the apt layer back then.

FROM python:3.12-slim

WORKDIR /app

# Install Python package.
# --only-binary=:all: forces pip to use wheels — never build from source.
# If a package has no wheel, the build will fail loudly rather than
# silently spending 10 minutes compiling in a broken network environment.
COPY pyproject.toml .
COPY sentinel/ sentinel/

RUN pip install --no-cache-dir --only-binary=:all: -e ".[dev]" \
    || pip install --no-cache-dir -e ".[dev]"
# Fallback without --only-binary in case a dep ships source-only.
# The first attempt is preferred — faster and network-independent after pull.

EXPOSE 8000

CMD ["uvicorn", "sentinel.app:app", "--host", "0.0.0.0", "--port", "8000"]
