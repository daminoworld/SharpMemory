"""FastAPI server for ml-sharp inference service.

This server accepts image uploads, runs SHARP model inference,
and returns 3D Gaussian Splat PLY files.
"""

from datetime import datetime
from dataclasses import dataclass
from enum import Enum
from pathlib import Path
from typing import Dict, Optional, Any
import uuid
import logging
import asyncio
import json

from fastapi import FastAPI, UploadFile, File, HTTPException, BackgroundTasks
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.middleware.cors import CORSMiddleware
import uvicorn

from predictor import get_predictor

# Configure logging
logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

app = FastAPI(title="SHARP Prediction Service", version="1.0.0")

# Enable CORS for visionOS client
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],  # Restrict in production
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Configuration
UPLOAD_DIR = Path("./uploads")
OUTPUT_DIR = Path("./outputs")
MAX_UPLOAD_SIZE = 50 * 1024 * 1024  # 50MB

# Create directories
UPLOAD_DIR.mkdir(exist_ok=True)
OUTPUT_DIR.mkdir(exist_ok=True)


class JobStatus(str, Enum):
    QUEUED = "queued"
    PROCESSING = "processing"
    COMPLETED = "completed"
    FAILED = "failed"


@dataclass
class JobInfo:
    job_id: str
    status: JobStatus
    created_at: datetime
    updated_at: datetime
    input_path: Optional[Path] = None
    output_path: Optional[Path] = None
    error_message: Optional[str] = None
    progress: Optional[float] = None
    progress_queue: Optional[asyncio.Queue] = None


# Global job storage (use Redis in production)
jobs: Dict[str, JobInfo] = {}


async def process_job(job_id: str, input_path: Path, output_dir: Path):
    """Background task to process image with ml-sharp."""
    try:
        logger.info(f"Starting job {job_id}")
        jobs[job_id].status = JobStatus.PROCESSING
        jobs[job_id].updated_at = datetime.now()

        loop = asyncio.get_running_loop()

        def push_event(payload: Dict[str, Any]):
            queue = jobs[job_id].progress_queue
            if queue is not None:
                queue.put_nowait(payload)

        def set_progress(progress: float):
            jobs[job_id].progress = progress
            jobs[job_id].updated_at = datetime.now()
            logger.info(f"Job {job_id} progress updated: {progress * 100:.0f}%")
            push_event({
                "job_id": job_id,
                "status": jobs[job_id].status.value,
                "progress": progress
            })

        def update_progress(progress: float):
            loop.call_soon_threadsafe(set_progress, progress)

        # Get predictor (lazy loaded)
        predictor = await asyncio.to_thread(get_predictor)

        # Run prediction
        output_ply = await asyncio.to_thread(
            predictor.predict,
            input_path,
            output_dir,
            progress_callback=update_progress
        )

        # Mark as completed
        jobs[job_id].status = JobStatus.COMPLETED
        jobs[job_id].output_path = output_ply
        jobs[job_id].updated_at = datetime.now()
        logger.info(f"Job {job_id} completed successfully")
        push_event({
            "job_id": job_id,
            "status": jobs[job_id].status.value,
            "progress": 1.0
        })

    except Exception as e:
        logger.error(f"Job {job_id} failed: {e}")
        jobs[job_id].status = JobStatus.FAILED
        jobs[job_id].error_message = str(e)
        jobs[job_id].updated_at = datetime.now()
        push_event({
            "job_id": job_id,
            "status": jobs[job_id].status.value,
            "error_message": jobs[job_id].error_message
        })


@app.post("/api/predict")
async def predict(
    background_tasks: BackgroundTasks,
    image: UploadFile = File(...)
):
    """Upload image and start processing.

    Returns:
        {"job_id": "uuid-string"}
    """
    # Validate content type
    if image.content_type not in ["image/jpeg", "image/png", "image/jpg"]:
        raise HTTPException(400, f"Invalid file format: {image.content_type}. Only JPEG/PNG supported.")

    # Read and validate file size
    contents = await image.read()
    if len(contents) > MAX_UPLOAD_SIZE:
        raise HTTPException(413, f"File too large: {len(contents)} bytes. Max: {MAX_UPLOAD_SIZE} bytes")

    # Generate job ID
    job_id = str(uuid.uuid4())

    # Save uploaded file
    upload_path = UPLOAD_DIR / job_id
    upload_path.mkdir(parents=True, exist_ok=True)

    input_file = upload_path / f"input{Path(image.filename).suffix}"
    with open(input_file, "wb") as f:
        f.write(contents)

    # Create output directory
    output_path = OUTPUT_DIR / job_id
    output_path.mkdir(parents=True, exist_ok=True)

    # Create job record
    jobs[job_id] = JobInfo(
        job_id=job_id,
        status=JobStatus.QUEUED,
        created_at=datetime.now(),
        updated_at=datetime.now(),
        input_path=input_file,
        progress_queue=asyncio.Queue()
    )
    jobs[job_id].progress_queue.put_nowait({
        "job_id": job_id,
        "status": JobStatus.QUEUED.value,
        "progress": 0.0
    })

    # Schedule background task
    background_tasks.add_task(process_job, job_id, input_file, output_path)

    logger.info(f"Created job {job_id}")
    return {"job_id": job_id}


@app.get("/api/stream/{job_id}")
async def stream_status(job_id: str):
    """Stream job status updates via Server-Sent Events."""
    if job_id not in jobs:
        raise HTTPException(404, f"Job not found: {job_id}")

    async def event_stream():
        queue = jobs[job_id].progress_queue
        if queue is None:
            return
        logger.info(f"SSE stream started for job {job_id}")
        while True:
            try:
                payload = await asyncio.wait_for(queue.get(), timeout=5.0)
            except asyncio.TimeoutError:
                yield ": keep-alive\n\n"
                continue

            logger.info(f"SSE emit for job {job_id}: {payload}")
            yield f"data: {json.dumps(payload)}\n\n"

            status = payload.get("status")
            if status in (JobStatus.COMPLETED.value, JobStatus.FAILED.value):
                logger.info(f"SSE stream finished for job {job_id} (status={status})")
                break

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@app.get("/api/status/{job_id}")
async def get_status(job_id: str):
    """Get job status.

    Returns:
        {
            "job_id": "uuid",
            "status": "queued|processing|completed|failed",
            "progress": 0.5,  # optional, for processing
            "error_message": "...",  # optional, for failed
            "created_at": "ISO timestamp",
            "updated_at": "ISO timestamp"
        }
    """
    if job_id not in jobs:
        raise HTTPException(404, f"Job not found: {job_id}")

    job = jobs[job_id]

    response = {
        "job_id": job.job_id,
        "status": job.status.value,
        "created_at": job.created_at.isoformat(),
        "updated_at": job.updated_at.isoformat()
    }

    if job.progress is not None:
        response["progress"] = job.progress

    if job.error_message:
        response["error_message"] = job.error_message

    return response


@app.get("/api/download/{job_id}")
async def download_ply(job_id: str):
    """Download completed PLY file."""
    if job_id not in jobs:
        raise HTTPException(404, f"Job not found: {job_id}")

    job = jobs[job_id]

    if job.status != JobStatus.COMPLETED:
        raise HTTPException(400, f"Job not completed. Status: {job.status.value}")

    if not job.output_path or not job.output_path.exists():
        raise HTTPException(500, "Output file not found")

    return FileResponse(
        job.output_path,
        media_type="application/octet-stream",
        filename=f"{job_id}.ply"
    )


@app.get("/health")
async def health_check():
    """Health check endpoint."""
    return {"status": "healthy", "jobs_count": len(jobs)}


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=8000)
