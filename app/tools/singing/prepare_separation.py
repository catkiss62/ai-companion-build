"""Set the public Voc_FT model's time window for mobile inference (weights unchanged)."""

import argparse
import hashlib
from pathlib import Path

import onnx


# k2-fsa/sherpa-onnx release source-separation-models / UVR-MDX-NET-Voc_FT.onnx
SHERPA_SHA256 = "e411182ce2c53541fefdcc99a8f46f2fe03978eb22038b9497c1d9d95a00fad4"


def prepare(source: Path, output: Path) -> None:
    if hashlib.sha256(source.read_bytes()).hexdigest() != SHERPA_SHA256:
        raise ValueError("Expected sherpa-onnx's UVR-MDX-NET-Voc_FT.onnx with metadata")
    model = onnx.load(source)
    # The fully convolutional time axis accepts multiples of the 32-frame stride.
    # Halving it cuts the largest intermediate tensors on the phone. All the
    # learned tensors, physical FFT parameters, and graph nodes stay unchanged.
    for value in [*model.graph.input, *model.graph.output]:
        value.type.tensor_type.shape.dim[3].dim_value = 128
    for field in model.metadata_props:
        if field.key == "dim_t":
            field.value = "128"
    onnx.checker.check_model(model)
    onnx.save(model, output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    prepare(args.source, args.output)
