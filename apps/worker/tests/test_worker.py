from fastapi.testclient import TestClient

from app.main import app


def test_health():
    with TestClient(app) as client:
        assert client.get("/health").json() == {"status": "ok"}


def test_job_is_accepted():
    with TestClient(app) as client:
        response = client.post("/jobs", json={
            "job_id": "test-1", "item": "Laptop", "quantity": 1, "request_id": "req-1"
        })
        assert response.status_code == 202
        assert response.json()["status"] == "accepted"
