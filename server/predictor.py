"""ML-Sharp predictor wrapper for inference."""

from pathlib import Path
from typing import Optional, Callable
import logging
import os
import sys

import torch
import torch.nn.functional as F
import numpy as np

# Add ml-sharp to path (configure via ML_SHARP_PATH env var)
_default_ml_sharp = str(Path(__file__).parent.parent / "ml-sharp" / "src")
ML_SHARP_PATH = Path(os.environ.get("ML_SHARP_PATH", _default_ml_sharp))
sys.path.insert(0, str(ML_SHARP_PATH))

from sharp.models import create_predictor, PredictorParams
from sharp.utils import io
from sharp.utils.gaussians import save_ply, unproject_gaussians, Gaussians3D

logger = logging.getLogger(__name__)

DEFAULT_MODEL_URL = "https://ml-site.cdn-apple.com/models/sharp/sharp_2572gikvuh.pt"


class ProgressTracker:
    """Tracks inference progress via PyTorch hooks."""

    def __init__(self, callback: Optional[Callable[[float], None]] = None):
        self.callback = callback
        self.current_progress = 0.0
        self.hooks = []

        # Stage progress weights (totals to 1.0)
        self.stages = {
            'image_load': (0.00, 0.02),      # 2%
            'preprocess': (0.02, 0.05),      # 3%
            'monodepth_encoder': (0.05, 0.35),  # 30%
            'monodepth_decoder': (0.35, 0.45),  # 10%
            'depth_alignment': (0.45, 0.50),    # 5%
            'gaussian_init': (0.50, 0.62),      # 12%
            'feature_extraction': (0.62, 0.80), # 18%
            'delta_prediction': (0.80, 0.88),   # 8%
            'gaussian_composition': (0.88, 0.92), # 4%
            'gaussian_filter': (0.92, 0.96),   # 4%
            'ply_save': (0.96, 1.00)           # 4%
        }

    def report_stage(self, stage_name: str):
        """Report entering a new stage."""
        if stage_name in self.stages:
            start, end = self.stages[stage_name]
            self.current_progress = start
            if self.callback:
                logger.info(f"Progress: {stage_name} → {int(start * 100)}%")
                self.callback(start)

    def report_stage_complete(self, stage_name: str):
        """Report stage completion."""
        if stage_name in self.stages:
            _, end = self.stages[stage_name]
            self.current_progress = end
            if self.callback:
                logger.info(f"Progress: {stage_name} complete → {int(end * 100)}%")
                self.callback(end)

    def register_hooks(self, predictor):
        """Register PyTorch forward hooks on model stages."""

        def create_hook(stage_name):
            def hook(module, input, output):
                self.report_stage_complete(stage_name)
            return hook

        # Hook into RGBGaussianPredictor submodules
        if hasattr(predictor, 'monodepth_model'):
            # monodepth_model is MonodepthWithEncodingAdaptor
            # The actual encoder/decoder are in monodepth_predictor
            if hasattr(predictor.monodepth_model, 'monodepth_predictor'):
                monodepth_predictor = predictor.monodepth_model.monodepth_predictor

                if hasattr(monodepth_predictor, 'encoder'):
                    h = monodepth_predictor.encoder.register_forward_hook(
                        create_hook('monodepth_encoder')
                    )
                    self.hooks.append(h)

                if hasattr(monodepth_predictor, 'decoder'):
                    h = monodepth_predictor.decoder.register_forward_hook(
                        create_hook('monodepth_decoder')
                    )
                    self.hooks.append(h)

        # Depth alignment is a separate top-level module
        if hasattr(predictor, 'depth_alignment'):
            h = predictor.depth_alignment.register_forward_hook(
                create_hook('depth_alignment')
            )
            self.hooks.append(h)

        if hasattr(predictor, 'init_model'):
            h = predictor.init_model.register_forward_hook(
                create_hook('gaussian_init')
            )
            self.hooks.append(h)

        if hasattr(predictor, 'feature_model'):
            h = predictor.feature_model.register_forward_hook(
                create_hook('feature_extraction')
            )
            self.hooks.append(h)

        if hasattr(predictor, 'prediction_head'):
            h = predictor.prediction_head.register_forward_hook(
                create_hook('delta_prediction')
            )
            self.hooks.append(h)

        if hasattr(predictor, 'gaussian_composer'):
            h = predictor.gaussian_composer.register_forward_hook(
                create_hook('gaussian_composition')
            )
            self.hooks.append(h)

        logger.info(f"Registered {len(self.hooks)} progress hooks")

    def remove_hooks(self):
        """Clean up all registered hooks."""
        for hook in self.hooks:
            hook.remove()
        self.hooks.clear()


def predict_image_impl(
    predictor,
    image: np.ndarray,
    f_px: float,
    device: torch.device,
    progress_tracker: Optional['ProgressTracker'] = None
):
    """Run inference on image with progress tracking.

    Args:
        predictor: The model predictor
        image: Input image as numpy array
        f_px: Focal length in pixels
        device: Device to run on
        progress_tracker: Optional progress tracker for reporting stages

    Returns:
        Gaussians3D object with the predicted 3D Gaussians
    """
    internal_shape = (1536, 1536)

    # Preprocess image
    if progress_tracker:
        progress_tracker.report_stage('preprocess')

    image_pt = torch.from_numpy(image.copy()).float().to(device).permute(2, 0, 1) / 255.0
    _, height, width = image_pt.shape
    disparity_factor = torch.tensor([f_px / width]).float().to(device)

    image_resized_pt = F.interpolate(
        image_pt[None],
        size=(internal_shape[1], internal_shape[0]),
        mode="bilinear",
        align_corners=True,
    )

    if progress_tracker:
        progress_tracker.report_stage_complete('preprocess')
        progress_tracker.report_stage('monodepth_encoder')

    # Run model inference - predict Gaussians in NDC space
    # Hooks will automatically report progress as stages complete
    gaussians_ndc = predictor(image_resized_pt, disparity_factor)

    # Build camera intrinsics matrix
    intrinsics = (
        torch.tensor(
            [
                [f_px, 0, width / 2, 0],
                [0, f_px, height / 2, 0],
                [0, 0, 1, 0],
                [0, 0, 0, 1],
            ]
        )
        .float()
        .to(device)
    )
    intrinsics_resized = intrinsics.clone()
    intrinsics_resized[0] *= internal_shape[0] / width
    intrinsics_resized[1] *= internal_shape[1] / height

    # Convert Gaussians to metric space
    gaussians = unproject_gaussians(
        gaussians_ndc,
        torch.eye(4).to(device),  # extrinsics (identity matrix)
        intrinsics_resized,
        internal_shape
    )

    return gaussians


def filter_gaussians_by_opacity(
    gaussians: Gaussians3D,
    threshold: float = 0.1
) -> Gaussians3D:
    """Filter Gaussians by opacity threshold.

    Args:
        gaussians: Input Gaussians3D object
        threshold: Minimum opacity to keep (0.0 to 1.0)

    Returns:
        Filtered Gaussians3D with only high-opacity Gaussians
    """
    # opacities shape: (1, N)
    mask = gaussians.opacities.squeeze() > threshold
    
    return Gaussians3D(
        mean_vectors=gaussians.mean_vectors[:, mask],
        singular_values=gaussians.singular_values[:, mask],
        quaternions=gaussians.quaternions[:, mask],
        colors=gaussians.colors[:, mask],
        opacities=gaussians.opacities[:, mask],
    )


class SharpPredictor:
    """Wrapper for ml-sharp model inference."""

    def __init__(self, device: str = "cuda"):
        """Initialize predictor with model.

        Args:
            device: Device to run on ('cuda', 'mps', 'cpu')
        """
        logger.info(f"Initializing SharpPredictor on device: {device}")

        # Set device
        if device == "cuda" and not torch.cuda.is_available():
            logger.warning("CUDA not available, falling back to CPU")
            device = "cpu"
        elif device == "mps" and not torch.backends.mps.is_available():
            logger.warning("MPS not available, falling back to CPU")
            device = "cpu"

        self.device = torch.device(device)
        logger.info(f"Using device: {self.device}")

        # Load model checkpoint
        logger.info("Loading model checkpoint...")
        state_dict = torch.hub.load_state_dict_from_url(
            DEFAULT_MODEL_URL,
            progress=True
        )

        # Create predictor
        self.predictor = create_predictor(PredictorParams())
        self.predictor.load_state_dict(state_dict)
        self.predictor.eval()
        self.predictor.to(self.device)

        logger.info("SharpPredictor initialized successfully")

    def predict(
        self,
        input_path: Path,
        output_dir: Path,
        progress_callback: Optional[Callable[[float], None]] = None,
        opacity_threshold: float = 0.1
    ) -> Path:
        """Run prediction with real-time progress tracking.

        Args:
            input_path: Path to input image
            output_dir: Directory to save output PLY
            progress_callback: Optional callback for progress updates (0.0 to 1.0)
            opacity_threshold: Minimum opacity to keep Gaussians (0.0 to 1.0, default: 0.1)

        Returns:
            Path to output PLY file
        """
        logger.info(f"Starting prediction for {input_path}")

        # Create progress tracker
        tracker = ProgressTracker(progress_callback) if progress_callback else None

        # Progress: Loading image
        if tracker:
            tracker.report_stage('image_load')

        # Load image
        image, _, f_px = io.load_rgb(input_path)
        height, width = image.shape[:2]
        logger.info(f"Loaded image: {width}x{height}, focal length: {f_px:.2f}px")

        if tracker:
            tracker.report_stage_complete('image_load')
            # Register hooks on predictor submodules
            tracker.register_hooks(self.predictor)

        # Run inference (hooks will report progress automatically)
        with torch.no_grad():
            gaussians = predict_image_impl(
                self.predictor,
                image,
                f_px,
                self.device,
                progress_tracker=tracker
            )

        original_count = gaussians.mean_vectors.shape[1]
        logger.info(f"Inference complete. Generated {original_count} Gaussians")

        # Progress: Filtering Gaussians
        if tracker:
            tracker.report_stage('gaussian_filter')

        # Filter by opacity
        gaussians = filter_gaussians_by_opacity(gaussians, threshold=opacity_threshold)
        filtered_count = gaussians.mean_vectors.shape[1]
        reduction = (1 - filtered_count / original_count) * 100
        logger.info(f"Filtered: {original_count} -> {filtered_count} Gaussians ({reduction:.1f}% reduction)")

        if tracker:
            tracker.report_stage_complete('gaussian_filter')

        # Progress: Saving PLY
        if tracker:
            tracker.report_stage('ply_save')

        # Save PLY
        output_ply = output_dir / f"{input_path.stem}.ply"
        save_ply(gaussians, f_px, (height, width), output_ply)

        logger.info(f"Saved PLY to {output_ply}")

        # Progress: Complete
        if tracker:
            tracker.report_stage_complete('ply_save')
            tracker.remove_hooks()

        return output_ply



# Global predictor instance (lazy loaded)
_predictor: Optional[SharpPredictor] = None


def get_predictor(device: str = None) -> SharpPredictor:
    """Get or create global predictor instance.

    Args:
        device: Device to run on ('cuda', 'mps', 'cpu'). If None, auto-detect best available.

    Returns:
        SharpPredictor instance
    """
    global _predictor
    if _predictor is None:
        # Auto-detect best device if not specified
        if device is None:
            if torch.cuda.is_available():
                device = "cuda"
            elif torch.backends.mps.is_available():
                device = "mps"
            else:
                device = "cpu"
        _predictor = SharpPredictor(device=device)
    return _predictor
