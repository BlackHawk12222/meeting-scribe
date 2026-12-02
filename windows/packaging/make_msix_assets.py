"""MSIX logos at the Microsoft Store sizes, from the app icon (build time only; Pillow is not bundled).

    python packaging/make_msix_assets.py OUT_DIR

Writes (plain names = scale-100 sizes, the ones AppxManifest.xml names):
    StoreLogo.png 50x50 (+ scale-200 100x100)
    Square44x44Logo.png 44x44 (+ scale-200, targetsize-16/24/32/48/256 and their altform-unplated)
    Square71x71Logo.png, Square150x150Logo.png, Wide310x150Logo.png, Square310x310Logo.png (+ scale-200)
    StoreListing-300x300.png (for Partner Center, not packaged)
"""
import sys
from pathlib import Path

from PIL import Image

here = Path(__file__).resolve().parent
ICONSET = here.parents[1] / "Resources" / "Assets.xcassets" / "AppIcon.appiconset"


def source() -> Image.Image:
    for n in ("icon_512x512@2x.png", "icon_512x512.png", "icon_256x256@2x.png", "icon_256x256.png"):
        p = ICONSET / n
        if p.exists():
            return Image.open(p).convert("RGBA")
    raise SystemExit("app icon not found in " + str(ICONSET))


def trimmed(img: Image.Image) -> Image.Image:
    box = img.getbbox()
    return img.crop(box) if box else img


def fit(img: Image.Image, w: int, h: int, fill: float) -> Image.Image:
    """The icon centred on a transparent w x h canvas, its height (or width) = fill of the shorter side."""
    side = max(1, round(min(w, h) * fill))
    icon = img.resize((side, side), Image.LANCZOS)
    canvas = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    canvas.paste(icon, ((w - side) // 2, (h - side) // 2), icon)
    return canvas


def main() -> int:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "Assets")
    out.mkdir(parents=True, exist_ok=True)
    img = trimmed(source())
    specs = {  # name: (w, h, fill)
        "StoreLogo": (50, 50, 1.0),
        "Square44x44Logo": (44, 44, 1.0),
        "Square71x71Logo": (71, 71, 0.8),
        "Square150x150Logo": (150, 150, 0.66),
        "Wide310x150Logo": (310, 150, 0.66),
        "Square310x310Logo": (310, 310, 0.66),
    }
    for name, (w, h, f) in specs.items():
        fit(img, w, h, f).save(out / f"{name}.png")
        fit(img, w * 2, h * 2, f).save(out / f"{name}.scale-200.png")
    for t in (16, 24, 32, 48, 256):
        fit(img, t, t, 1.0).save(out / f"Square44x44Logo.targetsize-{t}.png")
        fit(img, t, t, 1.0).save(out / f"Square44x44Logo.targetsize-{t}_altform-unplated.png")
    listing = out.parent / "StoreListing-300x300.png"
    fit(img, 300, 300, 1.0).save(listing)
    for p in sorted(out.iterdir()):
        print(p.name, Image.open(p).size)
    return 0


if __name__ == "__main__":
    sys.exit(main())
