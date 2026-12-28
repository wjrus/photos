FROM python:3.13-slim

COPY --from=ghcr.io/astral-sh/uv:0.13.17 /uv /uvx /bin/

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    UV_PYTHON_DOWNLOADS=never \
    PATH="/app/.venv/bin:$PATH"

WORKDIR /app

COPY pyproject.toml uv.lock ./
# CVE-2026-137940 affects only ImageMath. Drop its unused native extension
# from the same layer that installs Pillow until the fixed wheel is locked.
RUN uv sync --locked --no-dev --no-cache && python - <<'PY'
from importlib.metadata import version
from importlib.util import find_spec
from pathlib import Path

if version("pillow") == "13.0.0":
    Path(find_spec("PIL._imagingmath").origin).unlink()
    assert find_spec("PIL._imagingmath") is None
PY

COPY app ./app

EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
