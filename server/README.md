# SHARP Inference Server

FastAPI server for running ml-sharp inference on uploaded images.

## Setup

### 1. Install Dependencies

```bash
# Create virtual environment (recommended)
python3 -m venv venv
source venv/bin/activate  # On Windows: venv\Scripts\activate

# Install requirements
pip install -r requirements.txt
```

### 2. Start Server

```bash
# Development mode (with auto-reload)
uvicorn main:app --reload --host 0.0.0.0 --port 8000

# Production mode
uvicorn main:app --host 0.0.0.0 --port 8000 --workers 4
```

Server will be available at `http://localhost:8000`

## API Endpoints

### 1. Upload Image

```bash
POST /api/predict
Content-Type: multipart/form-data

# Example
curl -X POST http://localhost:8000/api/predict \
  -F "image=@photo.jpg"

# Response
{
  "job_id": "123e4567-e89b-12d3-a456-426614174000"
}
```

### 2. Check Status

```bash
GET /api/status/{job_id}

# Example
curl http://localhost:8000/api/status/123e4567-e89b-12d3-a456-426614174000

# Response
{
  "job_id": "123e4567-e89b-12d3-a456-426614174000",
  "status": "completed",  # or "queued", "processing", "failed"
  "progress": 1.0,  # optional, during processing
  "created_at": "2025-01-13T12:00:00",
  "updated_at": "2025-01-13T12:00:03"
}
```

### 3. Download PLY

```bash
GET /api/download/{job_id}

# Example
curl -O http://localhost:8000/api/download/123e4567-e89b-12d3-a456-426614174000
```

### 4. Health Check

```bash
GET /health

# Response
{
  "status": "healthy",
  "jobs_count": 5
}
```

## Testing

```bash
# Test with sample image from ml-sharp
curl -X POST http://localhost:8000/api/predict \
  -F "image=@../ml-sharp/input/IMG_7941.JPG"

# Get job ID from response, then check status
curl http://localhost:8000/api/status/{job_id}

# Download when completed
curl -O http://localhost:8000/api/download/{job_id}
```

## Configuration

Edit `main.py` to configure:

- `MAX_UPLOAD_SIZE`: Maximum image file size (default: 50MB)
- `UPLOAD_DIR`: Directory for uploaded images (default: ./uploads)
- `OUTPUT_DIR`: Directory for generated PLY files (default: ./outputs)

Set environment variable for ml-sharp location:

- `ML_SHARP_PATH`: Path to ml-sharp `src/` directory (default: `../ml-sharp/src`)

Edit `predictor.py` to configure:

- Device: `cuda`, `mps`, or `cpu` (auto-detected)

## Performance

- **GPU (A100)**: < 1 second inference
- **GPU (consumer)**: 2-5 seconds
- **CPU**: 10-30 seconds

For production, use a GPU instance (AWS p4d, GCP A100, etc.)

## Notes

- Model checkpoint auto-downloads on first use (~700MB)
- PLY files are ~40-50MB each
- Jobs are stored in memory (use Redis for production)
- Files older than 24 hours should be cleaned up (implement cleanup task)
