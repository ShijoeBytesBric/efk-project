import json
import logging
import os
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone

import httpx
from fastapi import FastAPI, HTTPException, Request, Response
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO, format="%(message)s")
logger = logging.getLogger("api")
WORKER_URL = os.getenv("WORKER_URL", "http://worker:8081")
HTTP_TIMEOUT = float(os.getenv("WORKER_HTTP_TIMEOUT_SECONDS", "2"))


def emit(level: str, event: str, **fields: object) -> None:
    record = {
        "@timestamp": datetime.now(timezone.utc).isoformat(),
        "service": "api",
        "level": level,
        "event": event,
        **fields,
    }
    logger.log(logging.ERROR if level == "error" else logging.INFO, json.dumps(record))


class OrderRequest(BaseModel):
    item: str = Field(min_length=1, max_length=120)
    quantity: int = Field(gt=0, le=100)


@asynccontextmanager
async def lifespan(app: FastAPI):
    app.state.http = httpx.AsyncClient(timeout=HTTP_TIMEOUT)
    yield
    await app.state.http.aclose()


app = FastAPI(title="EFK Demo API", version="1.0.0", lifespan=lifespan)


@app.middleware("http")
async def request_logging(request: Request, call_next):
    request_id = request.headers.get("x-request-id", str(uuid.uuid4()))
    request.state.request_id = request_id
    started = time.perf_counter()
    try:
        response = await call_next(request)
    except Exception:
        emit("error", "request_failed", request_id=request_id, method=request.method, path=request.url.path)
        raise
    duration_ms = round((time.perf_counter() - started) * 1000, 2)
    response.headers["X-Request-ID"] = request_id
    emit(
        "info" if response.status_code < 500 else "error",
        "http_request",
        request_id=request_id,
        method=request.method,
        path=request.url.path,
        status_code=response.status_code,
        duration_ms=duration_ms,
    )
    return response


@app.get("/health")
async def health():
    return {"status": "ok"}


@app.get("/ready")
async def ready():
    return {"status": "ready"}


@app.post("/orders", status_code=202)
async def create_order(order: OrderRequest, request: Request, response: Response):
    order_id = str(uuid.uuid4())
    payload = {"job_id": order_id, "item": order.item, "quantity": order.quantity,
               "request_id": request.state.request_id}
    try:
        result = await request.app.state.http.post(f"{WORKER_URL}/jobs", json=payload)
        result.raise_for_status()
    except (httpx.HTTPError, httpx.TimeoutException) as exc:
        emit("error", "job_handoff_failed", order_id=order_id, error_type=type(exc).__name__)
        raise HTTPException(status_code=503, detail="Worker is unavailable; order was not accepted") from exc

    response.headers["X-Job-ID"] = order_id
    emit("info", "order_accepted", order_id=order_id, item=order.item, quantity=order.quantity,
         worker_queue_depth=result.json().get("queue_depth"))
    return {"order_id": order_id, "status": "accepted", "message": "Job accepted for background processing"}


@app.get("/simulate/error")
async def simulate_error():
    emit("error", "simulated_application_error", error_type="DemoError")
    raise HTTPException(status_code=500, detail="Intentional demo error")


@app.get("/simulate/slow")
async def simulate_slow():
    import asyncio
    await asyncio.sleep(0.75)
    return {"status": "completed", "simulated_delay_ms": 750}
