"""Reports repository — manages consumer & pharmacist verification concern reports."""

from __future__ import annotations

import logging
import uuid
from datetime import datetime, timezone
from typing import Any
from app.db.supabase_client import get_supabase_client
from app.utils.timestamps import to_iso_utc

logger = logging.getLogger("medverify.repo.reports")

# In-memory storage for reports fallback
_reports_store: list[dict[str, Any]] = []


class ReportsRepository:
    """Repository handling suspicious reports and verification concerns."""

    def create(self, data: dict[str, Any]) -> dict[str, Any]:
        """Submit a new report."""
        report_id = str(data.get("id") or uuid.uuid4())
        now = datetime.now(timezone.utc)
        doc = {
            "id": report_id,
            "user_id": data.get("user_id"),
            "verification_id": data.get("verification_id"),
            "report_type": data.get("report_type", "VERIFICATION_CONCERN"),
            "description": data.get("description", ""),
            "status": "OPEN",
            "created_at": to_iso_utc(now),
        }

        client = get_supabase_client()
        if client:
            try:
                uuid.UUID(str(doc["user_id"]))
                res = client.table("reports").insert(doc).execute()
                if res.data:
                    return res.data[0]
            except Exception as exc:
                logger.warning("Supabase report insert failed: %s", exc)

        _reports_store.append(doc)
        return doc

    def list_reports(self, user_id: str | None = None) -> list[dict[str, Any]]:
        """List reports, optionally scoped to a user."""
        reports = [r for r in _reports_store if user_id is None or r.get("user_id") == user_id]
        client = get_supabase_client()
        if client:
            try:
                q = client.table("reports").select("*")
                if user_id:
                    uuid.UUID(user_id)
                    q = q.eq("user_id", user_id)
                res = q.order("created_at", desc=True).execute()
                reports.extend(res.data or [])
            except Exception as exc:
                logger.warning("Supabase list_reports failed: %s", exc)

        by_id = {report["id"]: report for report in reports}
        return sorted(by_id.values(), key=lambda report: report["created_at"], reverse=True)
