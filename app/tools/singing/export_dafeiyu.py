"""Export one mobile graph from the dafeiyu-svc v0.1.0 inference asset layout.

Run individually for content, pitch, condition, flow, and vocoder. See
dafeiyu-svc's assets bootstrap for its patched DDSP-SVC checkout. A raw RMVPE
state dict is accepted as well as the upstream {'model': state_dict} format.
Uses torch 2.6 CPU, torchaudio 2.6, ONNX 1.18 and the author's dependencies.
"""

import argparse
import sys
from pathlib import Path

import numpy as np
import torch
from torch import nn
from torch.nn import functional as fn
from torchaudio.transforms import Resample

# Keep the spectral synthesizer at ~3 s, but give linguistic features
# enough of the surrounding line to retain initial consonants and syllables.
CONTENT_SAMPLES = 647168
N = 131072
HOP = 512
FRAMES = N // HOP + 1
RATE = 44100


class Fourier(torch.autograd.Function):
    """Map torch's complex FFT onto ONNX opset 17's real/imaginary DFT."""

    @staticmethod
    def forward(ctx, frames, inverse):
        if inverse:
            return torch.view_as_real(
                torch.fft.ifft(torch.view_as_complex(frames.contiguous()))
            )
        return torch.view_as_real(torch.fft.rfft(frames.squeeze(-1)))

    @staticmethod
    def symbolic(g, frames, inverse):
        return g.op(
            "DFT", frames, axis_i=2, inverse_i=int(inverse), onesided_i=int(not inverse)
        )


class Spectrum(nn.Module):
    def __init__(self, size, step, input_samples, pad):
        super().__init__()
        self.size = size
        self.step = step
        self.pad = pad
        count = 1 + (input_samples + 2 * pad - size) // step
        starts = np.arange(count)[:, None] * step
        indices = starts + np.arange(size)[None, :]
        self.register_buffer("indices", torch.tensor(indices, dtype=torch.int64))
        self.register_buffer("window", torch.hann_window(size))

    def forward(self, wave):
        padded = fn.pad(wave, (self.pad, self.pad), mode="reflect")
        frames = padded[:, self.indices] * self.window
        return Fourier.apply(frames.unsqueeze(-1), False)


def amplitude(spectrum, eps=0.0):
    return torch.sqrt((spectrum * spectrum).sum(-1) + eps).transpose(1, 2)


class Content(nn.Module):
    def __init__(self, directory):
        super().__init__()
        from transformers import HubertModel

        self.model = HubertModel.from_pretrained(
            directory, attn_implementation="eager"
        ).eval()
        self.resample = Resample(RATE, 16000, lowpass_filter_width=128)
        ratio = (HOP / RATE) / (320 / 16000)
        self.register_buffer(
            "indices", (torch.arange(CONTENT_SAMPLES // HOP + 1) * ratio).round().long()
        )

    def forward(self, wave):
        signal = fn.pad(self.resample(wave), (160, 160))
        features = self.model(signal).last_hidden_state
        return features[:, self.indices.clamp(max=features.shape[1] - 1)]


def gap_interpolate(values, valid):
    """Interpolation with edge extension, like np.interp on voiced positions."""
    axis = torch.arange(values.shape[1])
    before = (axis[None, :] <= axis[:, None]) & valid
    after = (axis[None, :] >= axis[:, None]) & valid
    left = torch.where(before, axis, -1).amax(-1)
    right = torch.where(after, axis, axis.shape[0]).amin(-1)
    left = torch.where(left < 0, right, left).clamp(0, axis.shape[0] - 1)
    right = torch.where(right >= axis.shape[0], left, right)
    delta = (axis - left).float() / (right - left).clamp(min=1).float()
    return values[:, left] + delta * (values[:, right] - values[:, left])


class Pitch(nn.Module):
    def __init__(self, checkpoint):
        super().__init__()
        from encoder.rmvpe.model import E2E0
        from librosa.filters import mel

        self.model = E2E0(4, 1, (2, 2))
        weights = torch.load(checkpoint, map_location="cpu", weights_only=True)
        # Upstream E2E0 declares an unused timbre filter; the published
        # RMVPE checkpoint omits it. Every parameter on the forward path
        # must load strictly.
        del self.model.unet.tf
        state = {
            k: v
            for k, v in weights.get("model", weights).items()
            if not k.startswith("unet.tf.")
        }
        self.model.load_state_dict(state)
        self.resample = Resample(RATE, 16000, lowpass_filter_width=128)
        samples16 = (N * 16000 + RATE - 1) // RATE
        self.spectrum = Spectrum(1024, 160, samples16, 512)
        bank = mel(sr=16000, n_fft=1024, n_mels=128, fmin=30, fmax=8000, htk=True)
        self.register_buffer("bank", torch.from_numpy(bank))
        self.register_buffer(
            "target", torch.arange(FRAMES, dtype=torch.float64) * (100 * HOP / RATE)
        )

    def forward(self, wave):
        spec = self.spectrum(self.resample(wave))
        mel = (self.bank @ amplitude(spec)).clamp(min=1e-5).log()
        frames = mel.shape[-1]
        padded = fn.pad(mel, (0, (32 - frames % 32) % 32))
        hidden = self.model(padded)[:, :frames]
        center = hidden.argmax(-1, keepdim=True)
        bins = torch.arange(360)
        weights = hidden * ((bins - center).abs() <= 4)
        cents = (weights * (bins * 20 + 1997.3794084376191)).sum(-1) / weights.sum(
            -1
        ).clamp(min=1e-12)
        valid = hidden.amax(-1) >= 0.03
        pitch = torch.where(valid, 10 * 2 ** (cents / 1200), 0.0)
        pitch = gap_interpolate(pitch, valid)
        index = self.target.floor().long().clamp(max=frames - 1)
        next_index = (index + 1).clamp(max=frames - 1)
        t = (self.target - index).float().clamp(0, 1)
        aligned = pitch[:, index] + (pitch[:, next_index] - pitch[:, index]) * t
        uv = (~valid).float()
        unvoiced = uv[:, index] + (uv[:, next_index] - uv[:, index]) * t > 0.5
        aligned = gap_interpolate(torch.where(unvoiced, 0.0, aligned), ~unvoiced)
        return aligned.clamp(min=60.0).unsqueeze(-1)


def volume(wave):
    # The source extractor pads the squared signal with a reflected half-hop.
    padded = fn.pad(wave.square(), (HOP // 2, HOP // 2), mode="reflect")
    return padded.reshape(1, FRAMES, HOP).mean(-1, keepdim=True).sqrt()


def filtered_spectrum(spectrum, gain, direction, scale):
    magnitude = gain.exp() * scale
    angle = direction * torch.pi
    real, imag = magnitude * angle.cos(), magnitude * angle.sin()
    real = torch.cat((real, real[:, -1:]), dim=1)
    imag = torch.cat((imag, imag[:, -1:]), dim=1)
    a, b = spectrum[..., 0], spectrum[..., 1]
    return torch.stack((a * real - b * imag, a * imag + b * real), dim=-1)


class Condition(nn.Module):
    def __init__(self, model):
        super().__init__()
        from librosa.filters import mel

        self.controls = model.ddsp_model.unit2ctrl
        self.src = Spectrum(2048, HOP, FRAMES * HOP, 1024)
        self.mel_spec = Spectrum(2048, HOP, FRAMES * HOP, 768)
        self.register_buffer(
            "bank",
            torch.from_numpy(mel(sr=RATE, n_fft=2048, n_mels=128, fmin=40, fmax=16000)),
        )
        # Fixed excitation makes overlap/restart deterministic and facilitates regression testing.
        rng = torch.Generator().manual_seed(0)
        self.register_buffer(
            "excitation", torch.randn((1, FRAMES * HOP), generator=rng)
        )
        self.register_buffer(
            "flow_noise", torch.randn((1, 1, 128, FRAMES), generator=rng)
        )
        # Synthesis window overlap denominator for a center-padded, four-way overlap.
        window = self.src.window
        denominator = np.zeros((FRAMES + 4) * HOP, np.float32)
        for i in range(FRAMES + 1):
            denominator[i * HOP : i * HOP + 2048] += window.numpy() ** 2
        self.register_buffer(
            "denominator", torch.from_numpy(denominator[1024:-1024].copy())
        )

    def forward(self, units, f0, wave):
        n = torch.arange(HOP)
        f = f0 / RATE
        difference = fn.pad(f[:, 1:] - f[:, :-1], (0, 0, 0, 1))
        cycles = (n + 1) * f + difference * n * (n + 1) / (2 * HOP)
        offset = (cycles[..., -1:] + 0.5).fmod(1) - 0.5
        cycles = cycles + fn.pad(offset.cumsum(dim=1).fmod(1)[:, :-1], (0, 0, 1, 0))
        cycles = cycles - cycles.round()
        argument = cycles * torch.pi / (f + difference * n / HOP + 1e-5)
        source = torch.where(argument == 0, 1.0, argument.sin() / argument).reshape(
            1, -1
        )
        ctrls, _ = self.controls(
            units, f0, 2 * torch.pi * cycles[:, :, :1], volume(wave)
        )
        signal = filtered_spectrum(
            self.src(source), ctrls["harmonic_magnitude"], ctrls["harmonic_phase"], 1
        )
        signal = signal + filtered_spectrum(
            self.src(self.excitation),
            ctrls["noise_magnitude"],
            ctrls["noise_phase"],
            1 / 128,
        )
        mirrored = signal[:, :, 1:-1].flip((2,)) * torch.tensor([1.0, -1.0])
        frames = (
            Fourier.apply(torch.cat((signal, mirrored), dim=2), True)[..., 0]
            * self.src.window
        )
        # Merge the four hop-sized parts of each inverse FFT frame.
        tiles = frames.reshape(1, FRAMES + 1, 4, HOP)
        ola = sum(fn.pad(tiles[:, :, i], (0, 0, i, 3 - i)) for i in range(4)).reshape(
            1, -1
        )
        ddsp = ola[:, 1024:-1024] / self.denominator
        cond = (self.bank @ amplitude(self.mel_spec(ddsp), 1e-9)).clamp(min=1e-5).log()
        state = 0.7 * ((cond + 12.0) / 7.0 - 1.0).unsqueeze(1) + 0.3 * self.flow_noise
        return cond, state


class Flow(nn.Module):
    def __init__(self, model):
        super().__init__()
        self.velocity = model.reflow_model.velocity_fn

    def forward(self, state, time, cond):
        return state + 0.015 * self.velocity(state, 1000 * time, cond)


class Vocoder(nn.Module):
    def __init__(self, checkpoint):
        super().__init__()
        from nsf_hifigan.models import load_model

        self.net, _ = load_model(str(checkpoint), device="cpu")

    def forward(self, state, f0, wave):
        mel = (state.squeeze(1) + 1.0) * 7.0 - 12.0
        output = self.net(mel, f0[:, :, 0])
        mask = (volume(wave) > 0.001).float().transpose(1, 2)
        mask = fn.max_pool1d(fn.pad(mask, (4, 4), mode="replicate"), 9, stride=1)
        mask = fn.interpolate(
            fn.pad(mask, (0, 1), mode="replicate"),
            size=FRAMES * HOP + 1,
            mode="linear",
            align_corners=True,
        )
        return (output * mask[:, :, :-1]).reshape(1, -1)[:, :N]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "stage", choices=["content", "pitch", "condition", "flow", "vocoder"]
    )
    parser.add_argument("--ddsp", type=Path, required=True)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--weights", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    sys.path.insert(0, str(args.ddsp.resolve()))
    base = args.assets / "pretrain"
    torch.set_num_threads(2)
    torch.manual_seed(0)
    wave = torch.randn(1, CONTENT_SAMPLES if args.stage == "content" else N) * 0.05
    inputs, names = (wave,), ["wave"]
    if args.stage == "content":
        model, outputs = Content(base / "contentvec_hf"), ["units"]
    elif args.stage == "pitch":
        model, outputs = Pitch(base / "rmvpe/model.pt"), ["f0"]
    elif args.stage == "vocoder":
        model, outputs = Vocoder(base / "nsf_hifigan/model.ckpt"), ["audio"]
        inputs = (
            torch.randn(1, 1, 128, FRAMES),
            torch.full((1, FRAMES, 1), 180.0),
            wave,
        )
        names = ["state", "f0", "wave"]
    else:
        from reflow.vocoder import Unit2Wav

        svc = Unit2Wav(RATE, HOP, 2048, 768, 1, True, 128, 6, 512)
        svc.load_state_dict(
            torch.load(args.weights, map_location="cpu", weights_only=True)["model"]
        )
        if args.stage == "condition":
            model, outputs = Condition(svc), ["cond", "state"]
            inputs = (
                torch.randn(1, FRAMES, 768),
                torch.full((1, FRAMES, 1), 180.0),
                wave,
            )
            names = ["units", "f0", "wave"]
        else:
            model, outputs = Flow(svc), ["next"]
            inputs = (
                torch.randn(1, 1, 128, FRAMES),
                torch.tensor([0.7]),
                torch.randn(1, 128, FRAMES),
            )
            names = ["state", "time", "cond"]
    model.eval()
    args.output.mkdir(parents=True, exist_ok=True)
    with torch.no_grad():
        torch.onnx.export(
            model,
            inputs,
            args.output / (args.stage + ".onnx"),
            opset_version=17,
            input_names=names,
            output_names=outputs,
            dynamo=False,
        )


if __name__ == "__main__":
    main()
