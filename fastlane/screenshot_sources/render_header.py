#!/usr/bin/env python3
"""Render the App Store "Header and Search Results" universal asset (5244 x 2950, 16:9).

The same permission request in the Mac's tmux, on iPhone and on Apple Watch, under
the headline, in the dark style of the store screenshots. Everything stays inside
the area both crops keep: 21:9 for the header and 3:2 for search results. Upload
and place the PNGs from ../app_store_assets with ../upload_creative_assets.rb.

    python3 fastlane/screenshot_sources/render_header.py
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from render_store import FONTS, PAGE, claude_window, framed, place, scaled, store

root = Path(__file__).resolve().parents[1]
out = root / "app_store_assets"
SIZE = (5244, 2950)
SAFE = (round(SIZE[1] * 3 / 2), round(SIZE[0] * 9 / 21))
LOCALES = {"en-US": "en", "ja": "ja"}
HEADLINES = {"en-US": "Your tmux, on the go.", "ja": "いつもの tmux を、外出先から。"}


def render(locale):
    lang = LOCALES[locale]
    image = Image.new("RGBA", SIZE, PAGE + (255,))
    left = (SIZE[0] - SAFE[0]) // 2
    top = (SIZE[1] - SAFE[1]) // 2
    ImageDraw.Draw(image).text((SIZE[0] / 2, top + 90), HEADLINES[locale],
                               font=ImageFont.truetype(FONTS[lang]["head"], 190 if lang == "en" else 170),
                               fill=(245, 245, 245), anchor="mt")

    bottom = top + 2060
    mac = scaled(claude_window(1220, 700), 2.0)
    place(image, mac, (left + 80, bottom - mac.height - 160), alpha=140, blur=80)

    phone = framed(Image.open(store / "iphone" / f"4-permissions-{lang}.png"), 720, 24, 84)
    place(image, phone, (left + 2330, bottom - phone.height))

    watch = Image.open(store / "watch" / f"2-detail-{lang}.png")
    watch = framed(watch, round(watch.width * 1.9), 42, 133)
    place(image, watch, (left + 3250, bottom - watch.height))
    return image.convert("RGB")


def main():
    out.mkdir(exist_ok=True)
    for locale in LOCALES:
        target = out / f"header-{locale}.png"
        render(locale).save(target)
        print(target.relative_to(root))


if __name__ == "__main__":
    main()
