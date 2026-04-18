# SharpMemory

> Turn any photo into an immersive 3D experience on Apple Vision Pro

SharpMemory transforms ordinary 2D photographs into photorealistic 3D Gaussian Splats using Apple's [SHARP](https://machinelearning.apple.com/research/ml-sharp) model, then renders them in real time on Vision Pro with natural hand-gesture interaction.

## Architecture

```mermaid
graph LR
    A["Vision Pro<br/>(Photos)"] -->|Upload Image| B["FastAPI Server"]
    B -->|SHARP Inference| C["3D Gaussians<br/>(.ply)"]
    C -->|Download| D["SharpMemory App"]
    D -->|MetalSplatter| E["Immersive 3D View"]
    E -->|Hand Tracking| F["Rotate / Scale / Move"]
```

**Client** — visionOS app built with Swift, Metal, and ARKit. Renders 1M+ Gaussian splats at 60fps using [MetalSplatter](https://github.com/scier/MetalSplatter) with custom performance optimizations (radix sort, smart throttling, pre-allocated GPU buffers).

**Server** — FastAPI backend that runs Apple's SHARP model to convert a single image into ~1.2M 3D Gaussians in under a second (A100 GPU). Non-blocking async pipeline with real-time progress tracking via SSE.

## Tech Stack

| Layer | Technologies |
|-------|-------------|
| **Client** | Swift 6, visionOS 2+, Metal, MetalSplatter, ARKit, CompositorServices, SwiftUI |
| **Server** | Python, FastAPI, PyTorch, CUDA |
| **ML Model** | [SHARP](https://arxiv.org/abs/2512.10685) (Apple Research) — single-image to 3D Gaussian Splatting |

## Project Structure

```
├── client/                         # visionOS app
│   ├── SharpMemory.xcodeproj/
│   ├── SharpMemory/                #   App source
│   │   ├── Models/                 #     Data models (AppState, GestureState)
│   │   ├── ViewModels/             #     Gallery & photo processing logic
│   │   ├── Views/                  #     SwiftUI views (Gallery, Grid)
│   │   ├── Services/               #     Network client, local cache
│   │   └── Rendering/              #     Metal splat renderer, ARKit integration
│   └── Packages/
│       ├── MetalSplatter/          #     3D Gaussian Splatting renderer (Metal)
│       └── RealityKitContent/      #     visionOS Reality Composer Pro content
└── server/                         # Python inference server
    ├── main.py                     #   FastAPI endpoints
    ├── predictor.py                #   SHARP model wrapper
    └── requirements.txt
```

## Getting Started

### Prerequisites

- **Client**: Xcode 16+, visionOS 2+ SDK, Apple Vision Pro (or Simulator)
- **Server**: Python 3.11+, CUDA GPU recommended (CPU/MPS also supported)
- **ML Model**: [ml-sharp](https://github.com/apple/ml-sharp) cloned locally

### Server Setup

```bash
cd server

# Create virtual environment
python3 -m venv venv
source venv/bin/activate

# Install dependencies
pip install -r requirements.txt

# Set path to ml-sharp source (required)
export ML_SHARP_PATH=/path/to/ml-sharp/src

# Start server
uvicorn main:app --host 0.0.0.0 --port 8000
```

The model checkpoint (~700MB) downloads automatically on first run.

### Client Setup

1. Open `client/SharpMemory.xcodeproj` in Xcode
2. Select your development team in Signing & Capabilities
3. **Simulator**: Server URL defaults to `http://localhost:8000`
4. **Device**: Create `client/SharpMemory/DevConfig.swift` (gitignored) to point at your server:
   ```swift
   enum DevConfig {
       static let serverBaseURL: String? = "http://<YOUR_MAC_IP>:8000"
   }
   ```
   Find your Mac's IP via **System Settings → Wi-Fi → Details → IP Address**.
5. Build and run (use **Release** mode for optimal rendering performance)

## API Reference

| Method | Endpoint | Description |
|--------|----------|-------------|
| `POST` | `/api/predict` | Upload image, returns `job_id` |
| `GET` | `/api/status/{job_id}` | Poll processing status (0.0–1.0 progress) |
| `GET` | `/api/stream/{job_id}` | Server-Sent Events for real-time progress |
| `GET` | `/api/download/{job_id}` | Download generated PLY file |
| `GET` | `/health` | Health check |

## Key Features

### Hand Gesture Controls (ARKit)
- **Two-hand pinch** — Scale (0.1x – 5x)
- **One-hand pinch + wrist rotation** — Y-axis rotation
- **One-hand pinch + drag** — 3D translation (2cm threshold for mode switch)

### Rendering Optimizations
- **Radix sort** — O(n) depth sorting replacing stdlib O(n log n), reducing sort time from ~100ms to ~17-25ms for 1.15M splats
- **Smart throttling** — Position/angle thresholds + cooldown to prevent unnecessary re-sorts
- **Pre-allocated GPU buffers** — Index and vertex buffers sized once at load to avoid runtime reallocations
- **World-locked transform** — Initial device anchor capture keeps the model stationary in world space

## References

- [SHARP: Sharp Monocular View Synthesis in Less Than a Second](https://arxiv.org/abs/2512.10685) — Apple Research
- [MetalSplatter](https://github.com/scier/MetalSplatter) — 3D Gaussian Splatting renderer for Apple platforms
- [3D Gaussian Splatting for Real-Time Radiance Field Rendering](https://repo-sam.inria.fr/fungraph/3d-gaussian-splatting/) — Original paper (INRIA)

## License

This project is licensed under the MIT License — see [LICENSE](LICENSE) for details.

The SHARP model and ml-sharp code are subject to [Apple's license](https://github.com/apple/ml-sharp/blob/main/LICENSE).
MetalSplatter is used under its [original license](https://github.com/scier/MetalSplatter/blob/main/LICENSE).
