import asyncio
import json
import logging
import os
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Any

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO, format="%(message)s")
logger = logging.getLogger("worker")
QUEUE_MAX_SIZE = int(os.getenv("QUEUE_MAX_SIZE", "100"))
PROCESSING_DELAY_SECONDS = float(os.getenv("PROCESSING_DELAY_SECONDS", "0.2"))


def emit(level: str, event: str, **fields: object) -> None:
    record = {
        "@timestamp": datetime.now(timezone.utc).isoformat(),
        "service": "worker",
        "level": level,
        "event": event,
        **fields,
    }
    logger.log(logging.ERROR if level == "error" else logging.INFO, json.dumps(record))


class Job(BaseModel):
    job_id: str = Field(min_length=1)
    item: str = Field(min_length=1, max_length=120)
    quantity: int = Field(gt=0, le=100)
    request_id: str


async def process_jobs(app: FastAPI) -> None:
    queue: asyncio.Queue[Job] = app.state.queue
    while True:
        job = await queue.get()
        started = time.perf_counter()
        emit("info", "job_started", job_id=job.job_id, request_id=job.request_id,
             queue_depth=queue.qsize())
        try:
            await asyncio.sleep(PROCESSING_DELAY_SECONDS)
            duration_ms = round((time.perf_counter() - started) * 1000, 2)
            emit("info", "job_processed", job_id=job.job_id, request_id=job.request_id,
                 item=job.item, quantity=job.quantity, status="success",
                 processing_duration_ms=duration_ms, queue_wait_duration_ms=None)
        except Exception as exc:
            emit("error", "job_processing_failed", job_id=job.job_id,
                 error_type=type(exc).__name__)
        finally:
            queue.task_done()


@asynccontextmanager
async def lifespan(app: FastAPI):
    app.state.queue = asyncio.Queue(maxsize=QUEUE_MAX_SIZE)
    app.state.processor = asyncio.create_task(process_jobs(app))
    emit("info", "worker_started", queue_capacity=QUEUE_MAX_SIZE)
    yield
    app.state.processor.cancel()
    try:
        await app.state.processor
    except asyncio.CancelledError:
        pass
    emit("info", "worker_stopped", pending_jobs=app.state.queue.qsize())


app = FastAPI(title="EFK Demo Worker", version="1.0.0", lifespan=lifespan)


@app.get("/health")
async def health():
    return {"status": "ok"}


@app.get("/ready")
async def ready():
    return {"status": "ready", "queue_capacity": QUEUE_MAX_SIZE}


@app.post("/jobs", status_code=202)
async def accept_job(job: Job):
    try:
        app.state.queue.put_nowait(job)
    except asyncio.QueueFull as exc:
        emit("error", "job_rejected_queue_full", job_id=job.job_id,
             queue_capacity=QUEUE_MAX_SIZE)
        raise HTTPException(status_code=503, detail="Worker queue is full") from exc
    depth = app.state.queue.qsize()
    emit("info", "job_accepted", job_id=job.job_id, request_id=job.request_id,
         queue_depth=depth, queue_capacity=QUEUE_MAX_SIZE)
    return {"status": "accepted", "queue_depth": depth}
