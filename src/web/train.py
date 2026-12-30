# /// script
# requires-python = ">=3.11"
# dependencies = ["torch>=2.6", "numpy"]
# ///
"""Distill a 4x RGB subpixel CNN. Run teacher.py first; no training at play time."""
import argparse
from copy import deepcopy
import json
from pathlib import Path
import time

import numpy as np
import torch
from torch import nn
import torch.nn.functional as F

BUILD = Path(__file__).resolve().parents[2] / 'build'
CACHE = BUILD / 'sr-pairs'
HALO = 8
SCALE = 8.0


class Student(nn.Module):
    """All convolutions run at source resolution. See reconstruct.wgsl."""
    def __init__(self):
        super().__init__()
        self.stem = nn.Conv2d(3, 64, 3)
        self.layers = nn.ModuleList(nn.Conv2d(64, 64, 3) for _ in range(6))
        self.head = nn.Conv2d(64, 48, 3)
        for layer in self.layers:
            nn.init.dirac_(layer.weight)
            with torch.no_grad():
                layer.weight.add_(torch.randn_like(layer.weight) * .012)

    def stem_kernel(self):
        # Remove the DC response per channel, equivalent to learning on RGB
        # differences. Fold this into the exported weights, not the inner loop.
        w = self.stem.weight
        return w - w.mean((2, 3), keepdim=True)

    def forward(self, image):
        z = F.conv2d(image*SCALE, self.stem_kernel(), self.stem.bias)
        for layer in self.layers:
            z = layer(F.leaky_relu(z, .1))
        delta = self.head(F.leaky_relu(z, .1))
        center = image[:, :, HALO:-HALO, HALO:-HALO]
        base = center.repeat_interleave(4, 2).repeat_interleave(4, 3)
        return base + F.pixel_shuffle(delta, 4)/SCALE


@torch.no_grad()
def export(model, path):
    # Fold out even tiny phase-dependent biases on constant-colour input.
    side = 2*HALO+1
    blank = model(torch.zeros(1, 3, side, side, device=model.head.bias.device))
    bias = model.head.bias - F.pixel_unshuffle(blank, 4).flatten()*SCALE
    arrays = []
    for layer in (model.stem, *model.layers, model.head):
        w = model.stem_kernel() if layer is model.stem else layer.weight
        # Input-major: each scalar sample feeds contiguous vec4 output groups.
        arrays.extend([w.permute(2, 3, 1, 0).flatten(), bias if layer is model.head else layer.bias])
    weights = torch.cat(arrays).cpu().numpy().astype('<f2')
    if not np.isfinite(weights).all():
        raise ValueError('Non-finite model')
    # Little-endian binary16, loaded as packed pairs on all WebGPU adapters.
    path.write_bytes(weights.tobytes())


def load_pairs(device, validation=32):
    records = json.loads((CACHE / 'index.json').read_text())
    if len(records) <= validation or len({r['rgb'] for r in records}) != len(records):
        raise ValueError('Need distinct training and validation images')
    data = []
    for record in records:
        with np.load(CACHE / record['path']) as pair:
            x, y = pair['lr'], pair['hr']
            n = x.shape[0]
            # Keep all 16 target subpixels beside their source texel for gathering.
            y = y.reshape(n, 4, n, 4, 3).transpose(0, 2, 1, 3, 4).reshape(n, n, 48)
            data.append(np.concatenate([x, y], axis=-1))
    packed = torch.from_numpy(np.stack(data)).to(device).view(-1, 51)
    count = len(data)-validation
    print(f'{count} training, {validation} validation, {n}x{n} source, {device}', flush=True)

    def batch(indices, y, x, side):
        length = side+HALO*2
        p = torch.arange(length, device=device)
        base = (indices*n+y)*n+x
        idx = base[:, None, None]+p[None, :, None]*n+p[None, None, :]
        block = packed.index_select(0, idx.flatten()).view(-1, length, length, 51).float()/255
        target = block[:, HALO:-HALO, HALO:-HALO, 3:].reshape(-1, side, side, 4, 4, 3)
        return (block[:, :, :, :3].permute(0, 3, 1, 2).contiguous(),
                target.permute(0, 5, 1, 3, 2, 4).reshape(-1, 3, side*4, side*4))

    def sample(b=16, side=16):
        y, x = torch.randint(n-side-2*HALO+1, (2, b), device=device)
        return batch(torch.randint(count, (b,), device=device), y, x, side)

    return sample, batch(torch.arange(count, len(data), device=device), 20, 20, 40)


def detail_loss(pred, target):
    # Match the positions of edges AND the amount of fine texture in a small
    # neighborhood. A pixel objective alone tends to average away the grain.
    luma = torch.cat([pred, target], 0).mean(1, keepdim=True)
    dx = luma[:, :, :-1, 1:] - luma[:, :, :-1, :-1]
    dy = luma[:, :, 1:, :-1] - luma[:, :, :-1, :-1]
    gradient = torch.cat([dx, dy], 1)
    a, b = gradient.chunk(2)
    energy = F.avg_pool2d(gradient.abs(), 8, 8, ceil_mode=True)
    c, d = energy.chunk(2)
    return F.l1_loss(pred, target) + .55*F.l1_loss(a, b) + 1.15*F.l1_loss(c, d)


class Critic(nn.Module):
    """Training-only patch discriminator. It sees luminance detail, not colour."""
    def __init__(self):
        super().__init__()
        self.layers = nn.Sequential(
            nn.Conv2d(1, 24, 4, 2, 1), nn.LeakyReLU(.2),
            nn.Conv2d(24, 32, 4, 2, 1), nn.LeakyReLU(.2),
            nn.Conv2d(32, 64, 3), nn.LeakyReLU(.2),
            nn.Conv2d(64, 64, 3), nn.LeakyReLU(.2),
            nn.Conv2d(64, 1, 1))

    def forward(self, image):
        y = image.mean(1, keepdim=True)
        high = y - F.avg_pool2d(y, 5, 1, 2, count_include_pad=False)
        return self.layers(high*8)


def texture_pass(model, sample, validation, steps, output):
    """Learn texture statistics the pixel objective tends to smooth away."""
    avg = deepcopy(model).requires_grad_(False)
    vx, vy = validation
    critic = Critic().to(vx.device)
    opt = torch.optim.AdamW(model.parameters(), lr=.0001, betas=(.9, .99))
    rate = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=.000025)
    judge = torch.optim.AdamW(critic.parameters(), lr=.00015, betas=(.9, .99))
    start = time.monotonic()
    for i in range(1, steps+1):
        x, y = sample()
        pred = model(x)
        critic.requires_grad_(True)
        real, fake = critic(torch.cat([y, pred.detach()])).chunk(2)
        discrimination = F.relu(1-real).mean() + F.relu(1+fake).mean()
        judge.zero_grad(set_to_none=True)
        discrimination.backward()
        judge.step()
        critic.requires_grad_(False)
        loss = detail_loss(pred, y) - .005*critic(pred).mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        opt.step()
        rate.step()
        with torch.no_grad():
            for a, b in zip(avg.parameters(), model.parameters()):
                a.lerp_(b, .005)
        if i in (1, 100, steps) or i % 1000 == 0:
            with torch.no_grad():
                pred = avg(vx)
                score = detail_loss(pred, vy).item()
                mae = F.l1_loss(pred, vy).item()*255
                export(avg, output)
                print(f'texture {i:5} D {discrimination.item():.4f} valid {score:.5f} RGB MAE {mae:.3f} '
                      f'{time.monotonic()-start:.1f}s', flush=True)


def train(steps, texture_steps, output):
    if steps < 1 or texture_steps < 0:
        raise ValueError('Need positive training steps and nonnegative texture steps')
    torch.manual_seed(2026)
    torch.set_num_threads(4)
    device = 'mps' if torch.backends.mps.is_available() else 'cuda' if torch.cuda.is_available() else 'cpu'
    sample, (vx, vy) = load_pairs(device)
    model = Student().to(device)
    print(sum(p.numel() for p in model.parameters()), 'parameters', flush=True)
    opt = torch.optim.AdamW(model.parameters(), lr=.0008, weight_decay=.0001)
    rate = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=.00008)
    best = float('inf')
    start = time.monotonic()
    for i in range(1, steps+1):
        x, y = sample()
        loss = detail_loss(model(x), y)
        opt.zero_grad(set_to_none=True)
        loss.backward()
        opt.step()
        rate.step()
        if i in (1, 100, steps) or i % 500 == 0:
            with torch.no_grad():
                pred = model(vx)
                score = detail_loss(pred, vy).item()
                mae = F.l1_loss(pred, vy).item()*255
                if score < best:
                    best = score
                    checkpoint = deepcopy(model.state_dict())
                    export(model, output)
                print(f'{i:5} train {loss.item():.5f} valid {score:.5f} RGB MAE {mae:.3f} '
                      f'{time.monotonic()-start:.1f}s', flush=True)

    if texture_steps:
        model.load_state_dict(checkpoint)
        texture_pass(model, sample, (vx, vy), texture_steps, output)


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--steps', type=int, default=16000)
    p.add_argument('--texture-steps', type=int, default=16000)
    p.add_argument('--output', type=Path, default=BUILD / 'sr-student.bin')
    args = p.parse_args()
    train(args.steps, args.texture_steps, args.output)
