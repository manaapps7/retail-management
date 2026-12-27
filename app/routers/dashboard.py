from typing import Literal

from fastapi import APIRouter, Depends, HTTPException, Query

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import DashboardOut
from app.utils import friendly_db_error

router = APIRouter(prefix="/dashboard", tags=["Dashboard"])


@router.get("", response_model=DashboardOut, summary="Pre-aggregated dashboard summary (single fast query)")
def get_dashboard(
    range_: Literal["7d", "6m"] = Query("7d", alias="range"),
    tz: str = Query("Asia/Kolkata", max_length=64),
    user: CurrentUser = Depends(get_current_user),
):
    try:
        res = get_admin_client().rpc(
            "get_dashboard_summary",
            {"p_user_id": user.id, "p_range": range_, "p_tz": tz},
        ).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)
    if not res.data:
        raise HTTPException(500, "Could not load dashboard summary")
    return res.data
