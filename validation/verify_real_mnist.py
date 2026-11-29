"""Exercise the MNIST CLI and restore the resulting checkpoint into a new model."""

import argparse
import importlib.util
import json
import math
from pathlib import Path
import subprocess
import sys
from unittest.mock import patch

import kaiwu as kw
import torch
from torchvision.datasets import MNIST


def baseline_loader(path):
    spec = importlib.util.spec_from_file_location("main_model_tuner", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.ModelTuner


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("scratch", type=Path)
    args = parser.parse_args()
    example = args.source / "example" / "qvae_mnist"
    sys.path.insert(0, str(example))
    import run_pipeline
    from model import MnistQVAE
    from trainer.model_tuner import ModelTuner

    assert not torch.cuda.is_available(), "This verification must run without CUDA"
    torch.set_num_threads(2)
    torch.manual_seed(42)
    data = args.scratch / "data"
    output = args.scratch / "results"
    cli = [
        str(example / "run_pipeline.py"),
        "--data-path", str(data),
        "--output-dir", str(output),
    ]
    for kind in ("train", "test"):
        flag = f"--num-{kind}-samples"
        invalid = subprocess.run(
            [sys.executable, *cli, flag, "0"], capture_output=True, text=True,
            check=False, timeout=45,
        )
        assert invalid.returncode == 2, invalid.stderr
        assert f"{flag}: must be a positive integer" in invalid.stderr, invalid.stderr
        assert not data.exists() and not output.exists()
    print("CLI rejected zero train/test samples before creating data or outputs", flush=True)

    # TorchVision downloads from its official MNIST mirror and verifies its
    # published checksums. The CLI then uses those same local MNIST files.
    train_data = MNIST(data, train=True, download=True)
    test_data = MNIST(data, train=False, download=False)
    assert (len(train_data), len(test_data)) == (60_000, 10_000)
    print("TorchVision loaded 60,000 training and 10,000 test images", flush=True)

    pipeline_factory = run_pipeline.get_full_pipeline
    pipelines = []

    def build_pipeline(config):
        pipeline = pipeline_factory(config)
        pipelines.append(pipeline)
        return pipeline

    # Test fixture uses the SDK's real CPU brute-force solver on a tiny RBM.
    # The example's SA and CIM backends are outside this test.
    solver = kw.classical.BruteForceOptimizer()
    cli += [
        "--num-train-samples", "200",
        "--num-test-samples", "80",
        "--batch-size", "32",
        "--epochs", "10",
        "--num-latent-units", "6",
        "--mlp-hidden-dims", "16",
        "--mlp-epochs", "1",
    ]
    with (
        patch.object(sys, "argv", cli),
        patch.object(run_pipeline, "get_full_pipeline", side_effect=build_pipeline),
        patch.object(MnistQVAE, "_create_sampler", return_value=solver),
        patch.object(solver, "solve", wraps=solver.solve) as solve,
    ):
        run_pipeline.main()
        solve_count = solve.call_count
    assert solve_count > 0
    trainer = pipelines[0].named_steps["qvae"].trainer
    assert len(trainer.train_losses) == len(trainer.test_losses) == 10
    assert all(math.isfinite(loss) for loss in trainer.train_losses + trainer.test_losses)
    accuracy = json.loads((output / "results.json").read_text())["test_accuracy"]
    assert math.isfinite(accuracy) and 0.0 <= accuracy <= 1.0
    print(f"Trained ten epochs, solved {solve_count} CPU samples and scored 80 images", flush=True)

    checkpoint = output / "model_final_QVAE.pt"
    saved = torch.load(checkpoint, weights_only=True)
    # Keep the CLI-trained weights, changing only the serializer's storage tag.
    cuda_labeled = output / "model_final_QVAE_cuda_labeled.pt"
    with patch("torch.serialization.location_tag", return_value="cuda:0"):
        torch.save(saved, cuda_labeled)

    source = trainer.model.eval()
    fresh = MnistQVAE(784, trainer.config.activation_fct, trainer.config)
    with patch.object(MnistQVAE, "_create_sampler", return_value=solver):
        fresh.create_networks()
    fresh.cpu()
    old = baseline_loader(args.baseline)(trainer.config)
    old.register_model(fresh)
    old.infile = str(cuda_labeled)
    try:
        old.load_model()
    except RuntimeError as error:
        assert "CUDA" in str(error), error
        print("Main-branch loader rejected the CUDA-tagged checkpoint on CPU", flush=True)
    else:
        raise AssertionError("The main-branch loader unexpectedly succeeded")

    tuner = ModelTuner(trainer.config)
    tuner.register_model(fresh)
    for candidate in (checkpoint, cuda_labeled):
        fresh.train()
        tuner.infile = str(candidate)
        tuner.load_model()
        assert not fresh.training
        state = fresh.state_dict()
        assert set(state) == set(saved)
        for name, value in state.items():
            assert value.device.type == "cpu", name
            torch.testing.assert_close(value, saved[name], rtol=0, atol=0, msg=name)
        print(f"Restored {len(state)} exact CPU tensors from {candidate.name}", flush=True)

    images = next(iter(trainer.test_loader))[0][:8].cpu()
    with torch.no_grad():
        torch.manual_seed(73)
        original_features = source(images)[2]
        torch.manual_seed(73)
        restored_features = fresh(images)[2]
    torch.testing.assert_close(restored_features, original_features, rtol=0, atol=0)
    print("Fresh CPU model reproduced the original latent features on eight images", flush=True)


if __name__ == "__main__":
    main()
