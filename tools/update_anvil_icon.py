from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "resources" / "icons"
DEFAULT_SRC = OUT / "logo-source.png"
ANDROID_RES = ROOT / "android" / "app" / "src" / "main" / "res"
ANDROID_DENSITIES = {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}


def trim_alpha(img: Image.Image, threshold: int = 4) -> Image.Image:
    """Crop away fully transparent source padding without eating antialiasing."""
    img = img.convert("RGBA")
    alpha = img.getchannel("A")
    mask = alpha.point(lambda a: 255 if a > threshold else 0)
    bbox = mask.getbbox()
    return img.crop(bbox) if bbox else img


def contain_square(img: Image.Image, size: int) -> Image.Image:
    """Fit cropped artwork to a square without distortion or an added inset."""
    img = trim_alpha(img).convert("RGBA")
    work = img.copy()
    scale = size / max(work.size)
    work = work.resize((round(work.width * scale), round(work.height * scale)), Image.Resampling.LANCZOS)
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out.alpha_composite(work, ((size - work.width) // 2, (size - work.height) // 2))
    return out


def save_icon_inl(img: Image.Image) -> None:
    icon64 = contain_square(img, 64)
    data = icon64.tobytes("raw", "RGBA")
    lines = ["static unsigned char icon_rgba[] = {\n"]
    for i in range(0, len(data), 16):
        chunk = data[i:i + 16]
        lines.append("  " + ", ".join(f"0x{b:02x}" for b in chunk) + ",\n")
    lines.append("};\n")
    lines.append(f"static unsigned int icon_rgba_len = {len(data)};\n")
    (OUT / "icon.inl").write_text("".join(lines), newline="\r\n")


def poly_terms(u: np.ndarray, v: np.ndarray, degree: int = 3) -> np.ndarray:
    return np.stack([u**i * v**j for i in range(degree + 1) for j in range(degree + 1 - i)], -1)


def save_android_icon(logo: Image.Image) -> None:
    """Android adaptive icon. Launchers show the middle 72 dp of the 108 dp layers in a shape of their own, so
    the logo fills those 72 dp. Its rim and corners fade into a background layer, a smooth fit of the logo's own
    background, which goes on to the layer edges. So no shape shows a seam or a corner."""
    n = logo.width
    pixels = np.asarray(logo).astype(float)

    # The foreground is the logo, faded out from inside its rim.
    inset, feather = 85, 30
    fade = Image.new("L", (n, n), 0)
    ImageDraw.Draw(fade).rounded_rectangle((inset, inset, n - inset, n - inset), radius=200, fill=255)
    fade = np.asarray(fade.filter(ImageFilter.GaussianBlur(feather))).astype(float) / 255
    foreground = logo.copy()
    foreground.putalpha(Image.fromarray((fade * pixels[..., 3]).astype("uint8")))

    # Fit the background where the logo fades: inside the tile, away from its rim.
    small = logo.getchannel("A").resize((128, 128)).filter(ImageFilter.MinFilter(9)).resize((n, n))
    samples = (np.asarray(small) > 250) & (fade < 0.98)
    yy, xx = np.mgrid[0:n, 0:n]
    u, v = (xx[samples] - n / 2) / (n / 2), (yy[samples] - n / 2) / (n / 2)
    terms = poly_terms(u, v)
    colors = pixels[..., :3][samples]
    coef = np.linalg.lstsq(terms, colors, rcond=None)[0]
    # Fit again without the artwork that reaches into the fade, such as a bright edge.
    error = np.abs(terms @ coef - colors).mean(-1)
    keep = error < 3 * np.median(error) + 1
    coef = np.linalg.lstsq(terms[keep], colors[keep], rcond=None)[0]

    for name, density in ANDROID_DENSITIES.items():
        layer = round(108 * density)
        shown = round(72 * density)
        scale = shown / n
        ly, lx = np.mgrid[0:layer, 0:layer] + 0.5
        gu = (lx - layer / 2) / scale / (n / 2)
        gv = (ly - layer / 2) / scale / (n / 2)
        background = np.clip(poly_terms(gu, gv) @ coef, 0, 255).astype("uint8")
        front = Image.new("RGBA", (layer, layer), (0, 0, 0, 0))
        front.alpha_composite(foreground.resize((shown, shown), Image.Resampling.LANCZOS), ((layer - shown) // 2,) * 2)
        folder = ANDROID_RES / f"mipmap-{name}"
        folder.mkdir(parents=True, exist_ok=True)
        Image.fromarray(background).save(folder / "ic_launcher_background.png", optimize=True)
        front.save(folder / "ic_launcher_foreground.png", optimize=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="Regenerate Anvil product icon assets from source artwork.")
    parser.add_argument("source", nargs="?", type=Path, default=DEFAULT_SRC)
    args = parser.parse_args()

    with Image.open(args.source) as source:
        img = source.convert("RGBA")
    logo = contain_square(img, 1024)

    OUT.mkdir(parents=True, exist_ok=True)
    logo.save(OUT / "logo.png", optimize=True)

    ico_sizes = [16, 24, 32, 48, 64, 128, 256]
    logo.save(OUT / "icon.ico", sizes=[(s, s) for s in ico_sizes])

    # macOS icon. Pillow writes the standard ICNS representations from the source.
    logo.save(
        OUT / "icon.icns",
        sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)],
    )

    save_icon_inl(img)
    save_android_icon(logo)


if __name__ == "__main__":
    main()
