"""Pack the exported v6, base and two-stem ONNX graphs as one local import.

Keep only one stored copy of each weight. Large float32 constants can live in
the file at float16 precision; their ONNX Cast nodes preserve float32 CPU
inference. The original ContentVec and RMVPE checkpoints use float16 weights.
"""

import argparse
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile

import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper

STAGES = ("pitch", "content", "condition", "flow", "vocoder")
UVR_DIGEST = "d31a52aa7e15f3a82d3f6a3ed6089a69c45a4fa909cbcf160c1c40976e1953e2"

ATTRIBUTION = """大肥鱼 v6 手机歌声包 / 仅供非商业使用
本包的声线来自 wu-hupy 训练的大肥鱼 v6。含一次完整的换声与分轨运行所需的推理图，不含歌曲、试听或训练素材。

dafeiyu-svc v6 weights, CC BY-NC 4.0.
Trained by the dafeiyu-svc project on Opencpop (non-commercial research license).
Architecture: DDSP-SVC 6.2 (MIT). Sources:
https://github.com/wu-hupy/dafeiyu-svc
https://modelscope.cn/models/wuhupy/dafeiyu-svc-v6
https://github.com/yxlllc/DDSP-SVC
https://creativecommons.org/licenses/by-nc/4.0/
Modifications: ONNX export for 44.1 kHz inference with a 647168-sample content window and 131072-sample synthesis window, deterministic DDSP excitation, compact weight storage and volume gating. Artist and license details are in LICENSE-WEIGHTS.md.

ContentVec (contentvec-500 HF adaptation) — https://huggingface.co/TechInterMezzo/contentvec-500
Original ContentVec authors — https://github.com/auspicious3000/contentvec
RMVPE — https://github.com/Dream-High/RMVPE and https://huggingface.co/lj1995/VoiceConversionWebUI
NSF-HiFiGAN — DiffSinger Community Vocoder Project / OpenVPI Team, 2024.02.
This adapted vocoder graph is distributed under the same CC BY-NC-SA 4.0 terms. See the two verbatim NSF NOTICE files.
https://github.com/openvpi/vocoders/releases/tag/nsf-hifigan-44.1k-hop512-128bin-2024.02
https://creativecommons.org/licenses/by-nc-sa/4.0/
UVR-MDX-NET-Voc_FT by Ultimate Vocal Remover (Anjok07 and Aufr33), based on MDX-Net by Kuielab and Woosung Choi. The UVR weights are preserved. The mobile graph uses a 128-frame time dimension. See UVR-LICENSE.txt and the upstream model attribution request:
https://github.com/Anjok07/ultimatevocalremovergui#license
https://github.com/Anjok07/ultimatevocalremovergui/blob/ca61edf1/LICENSE
Model repository:
https://github.com/TRvlvr/model_repo/releases
Sherpa-ONNX source-separation model release:
https://github.com/k2-fsa/sherpa-onnx/releases/download/source-separation-models/UVR-MDX-NET-Voc_FT.onnx
"""


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def compact(src, dst):
    model = onnx.load(src)
    casts = []
    for tensor in model.graph.initializer:
        if tensor.data_type != TensorProto.FLOAT or np.prod(tensor.dims) < 8192:
            continue
        original = numpy_helper.to_array(tensor)
        if float(np.abs(original).max()) > np.finfo(np.float16).max:
            continue
        name = tensor.name
        stored = name + ".storage_fp16"
        half = original.astype(np.float16)
        casts.append(helper.make_node("Cast", [stored], [name], to=TensorProto.FLOAT))
        tensor.CopyFrom(numpy_helper.from_array(half, name=stored))
    for cast in reversed(casts):
        model.graph.node.insert(0, cast)
    onnx.checker.check_model(model)
    onnx.save(model, dst)


def build(args):
    if digest(args.separator) != UVR_DIGEST:
        raise ValueError("Wrong separator checkpoint for the v1 runner.")
    with TemporaryDirectory(dir=args.graphs.parent) as scratch:
        temp = Path(scratch)
        content = onnx.load(args.graphs / "content.onnx", load_external_data=False)
        if content.graph.input[0].type.tensor_type.shape.dim[-1].dim_value != 647168:
            raise ValueError("Use the phrase-context ContentVec graph for revision 2.")
        del content
        for stage in STAGES:
            filename = stage + ".onnx"
            compact(args.graphs / filename, temp / filename)
        (temp / "ATTRIBUTION.txt").write_text(ATTRIBUTION, encoding="utf-8")
        docs = {"ATTRIBUTION.txt": temp / "ATTRIBUTION.txt"}
        for filename in (
            "UVR-LICENSE.txt",
            "contentvec-LICENSE.txt",
            "RMVPE-LICENSE.txt",
            "sherpa-onnx-LICENSE.txt",
        ):
            docs[filename] = args.notices / filename
        for name in ("LICENSE-WEIGHTS.md", "LICENSE", "MODEL_CARD.md"):
            docs[("DAFEIYU-" if name == "LICENSE" else "") + name] = args.author / name
        docs["DDSP-LICENSE.txt"] = args.ddsp / "LICENSE"
        with ZipFile(args.nsf_release) as sources:
            for suffix in ("NOTICE.txt", "NOTICE.zh-CN.txt"):
                (filename,) = [
                    name for name in sources.namelist() if name.endswith("/" + suffix)
                ]
                path = temp / ("NSF-" + suffix)
                path.write_bytes(sources.read(filename))
                docs[path.name] = path
        files = {stage + ".onnx": temp / (stage + ".onnx") for stage in STAGES}
        files["separation.onnx"] = args.separator
        files.update(docs)
        manifest = {
            "format": "little-whale-singing",
            "version": 1,
            "revision": 2,
            "contentWindowSamples": 647168,
            "name": "大肥鱼 v6",
            "files": [
                {"path": name, "bytes": path.stat().st_size, "sha256": digest(path)}
                for name, path in files.items()
            ],
        }
        with ZipFile(
            args.output, "w", compression=ZIP_DEFLATED, compresslevel=5, allowZip64=True
        ) as out:
            out.writestr(
                "manifest.json", json.dumps(manifest, ensure_ascii=False, indent=2)
            )
            for name, path in files.items():
                out.write(path, name)
        with ZipFile(args.output) as check:
            for entry in manifest["files"]:
                with check.open(entry["path"]) as stream:
                    if (
                        hashlib.file_digest(stream, "sha256").hexdigest()
                        != entry["sha256"]
                    ):
                        raise ValueError("Pack failed readback: " + entry["path"])
        print(args.output, args.output.stat().st_size, digest(args.output), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in (
        "graphs",
        "separator",
        "nsf-release",
        "ddsp",
        "author",
        "notices",
        "output",
    ):
        parser.add_argument("--" + arg, type=Path, required=True)
    build(parser.parse_args())
