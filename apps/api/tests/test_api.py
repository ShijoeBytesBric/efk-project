from fastapi.testclient import TestClient

from app.main import app


class FakeResponse:
    def raise_for_status(self):
        return None

    def json(self):
        return {"queue_depth": 1}


class FakeHTTP:
    async def post(self, *_args, **_kwargs):
        return FakeResponse()

    async def aclose(self):
        pass


def test_health():
    with TestClient(app) as client:
        assert client.get("/health").json() == {"status": "ok"}


def test_order_is_handed_to_worker():
    with TestClient(app) as client:
        client.app.state.http = FakeHTTP()
        response = client.post("/orders", json={"item": "Laptop", "quantity": 1})
    assert response.status_code == 202
    assert response.json()["status"] == "accepted"
    assert response.headers["x-job-id"] == response.json()["order_id"]
