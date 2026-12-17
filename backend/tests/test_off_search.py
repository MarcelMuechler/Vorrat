from app.off_client import OffLookupError
from app.routers import off as off_router


def test_search_route_returns_results(client, monkeypatch):
    async def fake(q):
        return [{"name": "Nutella", "category": None, "image_url": None}]

    monkeypatch.setattr(off_router, "search_off", fake)
    assert client.get("/api/off/search", params={"q": "nutella"}).json()[0]["name"] == "Nutella"


def test_search_route_503_when_off_is_down(client, monkeypatch):
    async def fake(q):
        raise OffLookupError

    monkeypatch.setattr(off_router, "search_off", fake)
    assert client.get("/api/off/search", params={"q": "nutella"}).status_code == 503


def test_search_route_rejects_short_query(client):
    assert client.get("/api/off/search", params={"q": "a"}).status_code == 422
