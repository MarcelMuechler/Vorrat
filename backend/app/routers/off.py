from fastapi import APIRouter, HTTPException, Query

from app.off_client import OffLookupError, search_off

router = APIRouter(prefix="/api/off", tags=["off"])


@router.get("/search")
async def search(q: str = Query(min_length=2, max_length=100)):
    """Open Food Facts name search (#337), offered when a barcode misses."""
    try:
        return await search_off(q.strip())
    except OffLookupError:
        raise HTTPException(503, {"source": "none", "reason": "off_unreachable"}) from None
