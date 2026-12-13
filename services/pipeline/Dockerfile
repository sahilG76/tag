FROM ghcr.io/astral-sh/uv:0.13.15-python3.14-trixie-slim

ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    PYTHONUNBUFFERED=1 \
    PATH="/app/.venv/bin:$PATH"

WORKDIR /app

COPY services/pipeline/pyproject.toml services/pipeline/uv.lock ./
RUN uv sync --locked --no-dev --no-install-project

COPY services/pipeline/src ./src
RUN uv sync --locked --no-dev

CMD ["tag-pipeline-worker"]
