"""ASGI entrypoint forwarding to app.main:app.

This allows running both:
    uvicorn app.main:app --app-dir backend --port 8001
and:
    python backend/main.py
"""

import sys
from pathlib import Path

BACKEND_DIR = Path(__file__).resolve().parent
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from app.config import settings
from app.main import app

if __name__ == "__main__":
    import uvicorn
    uvicorn.run(
        "app.main:app",
        host=settings.backend_host,
        port=settings.backend_port,
        reload=True,
        app_dir=str(BACKEND_DIR),
    )

