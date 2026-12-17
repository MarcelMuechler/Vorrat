"""Stock-take (#336): POST /api/stock/inventory."""
from datetime import date, timedelta


def _setup(client, **product):
    p = client.post("/api/products", json={"name": "Milk", **product}).json()
    return p["id"]


def _add(client, pid, amount, bb=None):
    body = {"product_id": pid, "amount": amount}
    if bb:
        body["best_before_date"] = bb.isoformat()
    return client.post("/api/stock", json=body).json()


def _total(client, pid):
    return sum(e["amount"] for e in client.get("/api/stock").json() if e["product_id"] == pid)


def test_shortfall_consumes_soonest_expiring_first_as_correction(client):
    pid = _setup(client)
    today = date.today()
    late = _add(client, pid, 2, today + timedelta(days=20))
    soon = _add(client, pid, 2, today + timedelta(days=2))

    r = client.post("/api/stock/inventory", json=[{"product_id": pid, "amount": 1}])
    assert r.json() == [{"product_id": pid, "previous_amount": 4, "amount": 1}]

    left = {e["id"]: e["amount"] for e in client.get("/api/stock").json()}
    assert soon["id"] not in left  # fully taken
    assert left[late["id"]] == 1  # 1 more taken from the later batch
    log = client.get("/api/consumption-log").json()
    assert {l["reason"] for l in log} == {"correction"}
    assert client.get("/api/consumption-log", params={"reason": "spoiled"}).json() == []


def test_surplus_adds_a_batch_with_default_best_before(client):
    pid = _setup(client, default_best_before_days=7)
    _add(client, pid, 1)

    client.post("/api/stock/inventory", json=[{"product_id": pid, "amount": 3}])

    assert _total(client, pid) == 3
    dates = {e["best_before_date"] for e in client.get("/api/stock").json()}
    assert (date.today() + timedelta(days=7)).isoformat() in dates


def test_zero_clears_and_unchanged_is_a_noop(client):
    pid = _setup(client)
    _add(client, pid, 2)
    client.post("/api/stock/inventory", json=[{"product_id": pid, "amount": 2}])
    assert client.get("/api/consumption-log").json() == []
    client.post("/api/stock/inventory", json=[{"product_id": pid, "amount": 0}])
    assert _total(client, pid) == 0


def test_unknown_product_rejects_the_whole_take(client):
    pid = _setup(client)
    _add(client, pid, 2)
    r = client.post(
        "/api/stock/inventory",
        json=[{"product_id": pid, "amount": 0}, {"product_id": 999, "amount": 1}],
    )
    assert r.status_code == 404
    assert _total(client, pid) == 2


def test_duplicate_products_are_rejected(client):
    pid = _setup(client)
    r = client.post("/api/stock/inventory", json=[{"product_id": pid, "amount": 1}] * 2)
    assert r.status_code == 422
