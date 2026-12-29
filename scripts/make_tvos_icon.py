#!/usr/bin/env python3
"""Generate the tvOS layered app icon (AppIcon-tvOS.brandassets).

Three flat layers, no baked shadow/glow: tvOS adds parallax, specular and the
focus shadow itself. Back = night violet and glow, Middle = iridescent rim,
Front = lavender face. Re-run to regenerate the catalog.
"""
import json
import shutil
from pathlib import Path

import numpy as np
from PIL import Image

from make_app_icon import layers

ROOT = Path(__file__).resolve().parent.parent
BRAND = ROOT / "NuviOS/Assets.xcassets/AppIcon-tvOS.brandassets"
INFO = {"author": "xcode", "version": 1}

W, H = 2560, 1536  # largest @2x; everything else is downscaled from this


def build_layers():
    # The same mark as the Mac and iPhone icon, on the splash's night violet.
    R = 620
    art = layers(W, H, R, W / 2 - R * 0.145 + 10, H / 2)
    y = np.linspace(0, 1, H)[:, None, None]
    night = np.array([23, 10, 53]) * (1 - y) + np.array([5, 2, 14]) * y
    back = Image.fromarray(np.broadcast_to(night, (H, W, 3)).round().astype(np.uint8)).convert("RGBA")
    return {"Back": Image.alpha_composite(back, art["glow"]), "Middle": art["rim"], "Front": art["face"]}


def write_stack(name, size, layers):
    sw, sh = size
    stack = BRAND / f"{name}.imagestack"
    order = ["Front", "Middle", "Back"]
    (stack).mkdir(parents=True)
    (stack / "Contents.json").write_text(json.dumps(
        {"layers": [{"filename": f"{n}.imagestacklayer"} for n in order], "info": INFO}, indent=2))
    for n in order:
        layer_dir = stack / f"{n}.imagestacklayer"
        imgset = layer_dir / "Content.imageset"
        imgset.mkdir(parents=True)
        (layer_dir / "Contents.json").write_text(json.dumps({"info": INFO}, indent=2))
        images = []
        for scale in (1, 2):
            fn = f"{n.lower()}{'' if scale == 1 else '@2x'}.png"
            img = layers[n].resize((sw * scale, sh * scale), Image.LANCZOS)
            if n == "Back":
                img = img.convert("RGB")  # bottom layer must be opaque
            img.save(imgset / fn)
            images.append({"idiom": "tv", "filename": fn, "scale": f"{scale}x"})
        (imgset / "Contents.json").write_text(json.dumps({"images": images, "info": INFO}, indent=2))


def main():
    if BRAND.exists():
        shutil.rmtree(BRAND)
    BRAND.mkdir(parents=True)
    stack = build_layers()
    write_stack("App Icon - Large", (1280, 768), stack)
    small = {k: v.resize((800, 480), Image.LANCZOS) for k, v in stack.items()}
    write_stack("App Icon - Small", (400, 240), small)
    (BRAND / "Contents.json").write_text(json.dumps({
        "assets": [
            {"filename": "App Icon - Large.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"},
            {"filename": "App Icon - Small.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
        ],
        "info": INFO,
    }, indent=2))
    # Flat preview for eyeballing
    prev = stack["Back"].copy()
    for n in ("Middle", "Front"):
        prev = Image.alpha_composite(prev, stack[n])
    prev.convert("RGB").resize((1280, 768), Image.LANCZOS).save(Path(__file__).parent / "tvos_icon_preview.png")
    print("wrote", BRAND)


if __name__ == "__main__":
    main()
