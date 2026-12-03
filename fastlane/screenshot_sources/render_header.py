#!/usr/bin/env python3
"""Render the App Store "Header and Search Results" universal asset (5244 x 2950, 16:9).

The same permission request in the Mac's tmux, on iPhone and on Apple Watch, under the
headline, in the dark style of the store screenshots. The App Store crops this image
differently per device; only the art safe area, 1402 x 962 at (1921, 660) in Apple's
creative asset specifications, is always shown, so the headline stays inside it. The
iPhone product page shows only the top of the image, so the devices start right under
the headline and are meant to be cut. Upload and place the PNGs from ../app_store_assets
with ../upload_creative_assets.rb.

    python3 fastlane/screenshot_sources/render_header.py
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from render_store import FONTS, PAGE, claude_window, framed, place, scaled, store

root = Path(__file__).resolve().parents[1]
out = root / "app_store_assets"
SIZE = (5244, 2950)
SAFE = (1402, 962)
SAFE_TOP = 660
LOCALES = {"en-US": "en", "ja": "ja"}
HEADLINES = {"en-US": ["Your tmux,", "on the go."], "ja": ["いつもの tmux を、", "外出先から。"]}


def render(locale):
    lang = LOCALES[locale]
    image = Image.new("RGBA", SIZE, PAGE + (255,))
    center = SIZE[0] // 2
    draw = ImageDraw.Draw(image)
    lines = HEADLINES[locale]
    size = 200
    font = ImageFont.truetype(FONTS[lang]["head"], size)
    while max(draw.textlength(line, font=font) for line in lines) > SAFE[0] - 80:
        size -= 4
        font = ImageFont.truetype(FONTS[lang]["head"], size)
    for i, line in enumerate(lines):
        draw.text((center, SAFE_TOP + 20 + i * size * 1.25), line, font=font, fill=(245, 245, 245), anchor="mt")

    top = SAFE_TOP + 20 + round(len(lines) * size * 1.25) + 60
    phone = framed(Image.open(store / "iphone" / f"4-permissions-{lang}.png"), 980, 30, 110)
    mac = scaled(claude_window(1220, 700), 1.55)
    place(image, mac, (center - phone.width // 2 - 200 - mac.width, top + 80), alpha=140, blur=80)
    place(image, phone, (center - phone.width // 2, top))

    watch = Image.open(store / "watch" / f"2-detail-{lang}.png")
    watch = framed(watch, round(watch.width * 2.1), 48, 150)
    place(image, watch, (center + phone.width // 2 + 160, top + 80))
    return image.convert("RGB")


def main():
    out.mkdir(exist_ok=True)
    for locale in LOCALES:
        target = out / f"header-{locale}.png"
        render(locale).save(target)
        print(target.relative_to(root))


if __name__ == "__main__":
    main()
