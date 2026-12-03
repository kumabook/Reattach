#!/usr/bin/env python3
"""Render the App Store "Header and Search Results" universal asset (5244 x 2950, 16:9).

The same permission request in the Mac's tmux, on iPhone and on Apple Watch, under
the headline, in the dark style of the store screenshots. The App Store crops this
image differently per device; only a box about 1402 x 962 a little above the centre
is always shown (the iPhone Duo search results show little more), so the headline
stays inside it and the devices around it may be cut. Upload and place the PNGs from
../app_store_assets with ../upload_creative_assets.rb.

    python3 fastlane/screenshot_sources/render_header.py
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from render_store import FONTS, PAGE, claude_window, framed, place, scaled, store

root = Path(__file__).resolve().parents[1]
out = root / "app_store_assets"
SIZE = (5244, 2950)
SAFE = (1402, 962)
SAFE_TOP = 683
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

    top = SAFE_TOP + 20 + round(len(lines) * size * 1.25) + 90
    mac = scaled(claude_window(1220, 700), 1.6)
    place(image, mac, (center - 560 - mac.width, top + 120), alpha=140, blur=80)

    phone = framed(Image.open(store / "iphone" / f"4-permissions-{lang}.png"), 640, 24, 84)
    place(image, phone, (center - phone.width // 2, top))

    watch = Image.open(store / "watch" / f"2-detail-{lang}.png")
    watch = framed(watch, round(watch.width * 1.6), 42, 133)
    place(image, watch, (center + phone.width // 2 + 140, top + 260))
    return image.convert("RGB")


def main():
    out.mkdir(exist_ok=True)
    for locale in LOCALES:
        target = out / f"header-{locale}.png"
        render(locale).save(target)
        print(target.relative_to(root))


if __name__ == "__main__":
    main()
