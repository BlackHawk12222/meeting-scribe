"""Build Scribe.ico from the Mac app icon PNG (build time only; Pillow is not bundled)."""
from pathlib import Path

from PIL import Image, ImageDraw

here = Path(__file__).resolve().parent
src = here.parents[1] / "Resources" / "Assets.xcassets" / "AppIcon.appiconset" / "icon_256x256.png"
out = here / "Scribe.ico"
if src.exists():
    img = Image.open(src).convert("RGBA")
else:
    img = Image.new("RGBA", (256, 256), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle((8, 8, 248, 248), radius=56, fill=(20, 20, 22, 255))
    for i, h in enumerate((60, 110, 150, 110, 60)):
        x = 68 + i * 26
        d.rounded_rectangle((x, 128 - h / 2, x + 14, 128 + h / 2), radius=7, fill=(255, 255, 255, 255))
img.save(out, sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
print("wrote", out)
