#!/usr/bin/env python3
"""Render the App Store screenshots for iPhone, iPhone Duo, iPad and Apple Watch.

Each iPhone, iPhone Duo and iPad image is a dark page with a headline over app
captures from screenshot_sources/store, framed and set against a drawn Mac
terminal where the scene needs one. Watch captures are copied unchanged.
Requires Pillow, SF Pro Display and Hiragino Sans.

    python3 fastlane/screenshot_sources/render_store.py
"""
import shutil
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

root = Path(__file__).resolve().parents[1]
store = root / "screenshot_sources" / "store"
out = root / "screenshots"
app_icon = root.parent / "ios" / "Reattach" / "Assets.xcassets" / "AppIcon.appiconset" / "Frame 225-4.png"
LOCALES = {"en-US": "en", "ja": "ja"}
SCALE = 3
PAGE = (30, 30, 31)
BODY = (58, 58, 60)

FONTS = {
    "ja": {"head": "/System/Library/Fonts/ヒラギノ角ゴシック W7.ttc", "kicker": "/System/Library/Fonts/ヒラギノ角ゴシック W5.ttc",
           "sub": "/System/Library/Fonts/ヒラギノ角ゴシック W4.ttc"},
    "en": {"head": "/Library/Fonts/SF-Pro-Display-Bold.otf", "kicker": "/Library/Fonts/SF-Pro-Display-Medium.otf",
           "sub": "/Library/Fonts/SF-Pro-Display-Regular.otf"},
}
MONO = "/System/Library/Fonts/SFNSMono.ttf"

TEXT = {
    "permissions": {
        "ja": ("Claude Code・Codex", ["許可待ちに、", "その場で答える"], "Mac の tmux で止まったエージェントに、iPhone から。"),
        "en": ("Claude Code · Codex", ["Answer your agents", "on the spot"], "When an agent stops in tmux, reply from your iPhone."),
    },
    "glance": {
        "ja": ("ウィジェット・Apple Watch", ["ホーム画面でも、", "手首でも"], "許可待ちを見逃さず、Watch からも答えられる。"),
        "en": ("Widgets · Apple Watch", ["On your Home Screen,", "and on your wrist"], "Never miss a request. Answer from your watch."),
    },
    "tmux": {
        "ja": ("tmux", ["いつもの tmux を、", "そのまま"], "ペインの配置も、プレフィックスも、キー操作も。"),
        "en": ("tmux", ["Your tmux,", "just as it is"], "Same panes, same prefix, same key bindings."),
    },
    "setup": {
        "ja": ("セットアップ", ["QR を読むだけ。", "外出先からも"], "Anywhere なら VPN 不要。同じ Wi-Fi なら無料。"),
        "en": ("Setup", ["Scan a QR code.", "Reach it on the go"], "Reattach Anywhere needs no VPN. Same Wi-Fi is free."),
    },
    "sessions": {
        "ja": ("セッション", ["セッションを、", "ひと目で"], "どのペインでエージェントが動いているかもわかる。"),
        "en": ("Sessions", ["Every session,", "at a glance"], "See which panes have an agent at work."),
    },
}
SCENES = ["permissions", "glance", "tmux", "setup", "sessions"]

# k scales the header and the drawn chrome; bezel and radius frame the app captures.
DEVICES = {
    "iphone": dict(size=(1320, 2868), k=1.0, top=230, bezel=28, radius=120, prefix="APP_IPHONE_69"),
    "ipad": dict(size=(2064, 2752), k=1.45, top=300, bezel=34, radius=60, prefix="APP_IPAD_PRO_13"),
    "duo": dict(size=(1398, 2034), k=0.95, top=150, bezel=24, radius=70, prefix="APP_IPHONE_DUO"),
}


def font(lang, kind, size):
    return ImageFont.truetype(FONTS[lang][kind], size)


def mask(size, radius):
    m = Image.new("L", (size[0] * SCALE, size[1] * SCALE), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, m.width - 1, m.height - 1], radius * SCALE, fill=255)
    return m.resize(size, Image.LANCZOS)


def outline(layer, radius, width=2, color=(255, 255, 255, 46)):
    o = Image.new("RGBA", (layer.width * SCALE, layer.height * SCALE), (0, 0, 0, 0))
    ImageDraw.Draw(o).rounded_rectangle([0, 0, o.width - 1, o.height - 1], radius * SCALE, outline=color, width=width * SCALE)
    layer.alpha_composite(o.resize(layer.size, Image.LANCZOS))


def scaled(layer, k):
    return layer.resize((round(layer.width * k), round(layer.height * k)), Image.LANCZOS)


def framed(shot, width, bezel, radius):
    shot = shot.convert("RGB").resize((width, round(shot.height * width / shot.width)), Image.LANCZOS)
    frame = Image.new("RGBA", (shot.width + bezel * 2, shot.height + bezel * 2), (0, 0, 0, 0))
    frame.paste(Image.new("RGBA", frame.size, BODY + (255,)), (0, 0), mask(frame.size, radius + bezel))
    frame.paste(shot, (bezel, bezel), mask(shot.size, radius))
    return frame


def place(page, layer, pos, alpha=170, blur=80, offset=30):
    s = Image.new("RGBA", page.size, (0, 0, 0, 0))
    s.paste((0, 0, 0, 255), (pos[0], pos[1] + offset), layer.split()[3].point(lambda v: alpha if v else 0))
    page.alpha_composite(s.filter(ImageFilter.GaussianBlur(blur)))
    page.alpha_composite(layer, pos)


def header(scene, lang, device, spec):
    width, k = spec["size"][0], spec["k"]
    img = Image.new("RGBA", spec["size"], PAGE + (255,))
    d = ImageDraw.Draw(img)
    kicker, lines, sub = TEXT[scene][lang]
    if device == "ipad":
        sub = sub.replace("iPhone", "iPad")
    x, y = round(110 * k), spec["top"]
    d.text((x, y), kicker, font=font(lang, "kicker", round(50 * k)), fill=(150, 150, 150))
    size = round((124 if lang == "ja" else 120) * k)
    while max(d.textlength(line, font=font(lang, "head", size)) for line in lines) > width - 2 * x:
        size -= 2
    y += round(90 * k)
    for i, line in enumerate(lines):
        d.text((x - 6, y + i * size * 1.3), line, font=font(lang, "head", size), fill=(245, 245, 245))
    y += round(size * 1.3 * len(lines) + 40 * k)
    sub_size = round(42 * k)
    while d.textlength(sub, font=font(lang, "sub", sub_size)) > width - 2 * x:
        sub_size -= 1
    d.text((x, y), sub, font=font(lang, "sub", sub_size), fill=(160, 160, 160))
    return img, y + round(110 * k)


def window(width, height, title):
    win = Image.new("RGBA", (width, height + 56), (24, 24, 25, 255))
    d = ImageDraw.Draw(win)
    d.rectangle([0, 0, width, 56], fill=BODY)
    for i, c in enumerate([(255, 95, 87), (254, 188, 46), (40, 200, 64)]):
        d.ellipse([26 + i * 40, 18, 46 + i * 40, 38], fill=c)
    d.text((width // 2, 28), title, font=ImageFont.truetype(FONTS["en"]["kicker"], 26), fill=(190, 190, 190), anchor="mm")
    return win, d


def finish(win):
    win.putalpha(mask(win.size, 26))
    outline(win, 26)
    return win


def status_line(win, d, size, text):
    bar = size * 1.6
    d.rectangle([0, win.height - bar, win.width, win.height], fill=(46, 140, 87))
    d.text((24, win.height - size * 1.45), text, font=ImageFont.truetype(MONO, size * 0.9), fill=(15, 15, 15))


CLAUDE = [
    ("╭─ Claude Code ─────────────────────────────", (215, 119, 87)),
    ("", None),
    ("> fix the failing auth tests", (220, 220, 220)),
    ("", None),
    ("● Update(src/auth/session.rs)", (140, 200, 140)),
    ("  ⎿ Updated with 4 additions", (140, 140, 140)),
    ("", None),
    ("● Bash(npm test)", (140, 200, 140)),
    ("", None),
    ("  Would you like to run the following command?", (230, 230, 230)),
    ("  $ npm test", (230, 230, 230)),
    ("  ❯ 1. Yes, proceed (y)", (120, 170, 255)),
    ("    2. Yes, allow npm test (p)", (200, 200, 200)),
    ("    3. No, go back (esc)", (200, 200, 200)),
]


def claude_window(width=1220, height=640, size=27):
    win, d = window(width, height, "MacBook Pro — tmux")
    y = 96
    for text, color in CLAUDE:
        if text:
            d.text((40, y), text, font=ImageFont.truetype(MONO, size), fill=color)
        y += size * 1.55
    status_line(win, d, size, "[webapp] 0:claude*  1:server  2:zsh")
    return finish(win)


TEXT_COLOR, GREEN, BLUE = (220, 220, 220), (140, 200, 140), (110, 160, 230)
LEFT_PANE = [("$ ls -la", TEXT_COLOR), ("total 24", TEXT_COLOR), ("drwxr-xr-x  8 demo staff", TEXT_COLOR),
             ("drwxr-xr-x 12 demo staff", TEXT_COLOR), ("-rw-r--r--  1 demo staff", TEXT_COLOR),
             ("drwxr-xr-x  4 demo staff", TEXT_COLOR), ("-rw-r--r--  1 demo staff", TEXT_COLOR), ("", None), ("$ _", TEXT_COLOR)]
TOP_PANE = [("$ cargo test", TEXT_COLOR), ("  Finished test profile", GREEN), ("running 5 tests", TEXT_COLOR),
            ("test session::create ... ok", TEXT_COLOR), ("test pane::split ... ok", TEXT_COLOR),
            ("test result: ok. 5 passed", GREEN), ("$ _", TEXT_COLOR)]
BOTTOM_PANE = [("$ tail -f server.log", TEXT_COLOR), ("13:42:01 INFO Listening", BLUE), ("13:42:03 INFO Device connected", BLUE),
               ("13:42:04 INFO Session: myproject", BLUE), ("● All systems operational", GREEN)]


def panes_window(width=1180, height=640, size=26):
    """The same three-pane layout as the app's 2-layout capture."""
    win, d = window(width, height, "MacBook Pro — tmux")
    mono = ImageFont.truetype(MONO, size)
    top, bottom = 56, win.height - size * 1.6
    mid_x, mid_y = width // 2, top + (bottom - top) * 0.55
    d.line([mid_x, top, mid_x, bottom], fill=(46, 140, 87), width=3)
    d.line([mid_x, mid_y, width, mid_y], fill=(46, 140, 87), width=3)
    for lines, x, y in [(LEFT_PANE, 28, top + 24), (TOP_PANE, mid_x + 24, top + 24), (BOTTOM_PANE, mid_x + 24, mid_y + 20)]:
        for text, color in lines:
            if text:
                d.text((x, y), text, font=mono, fill=color)
            y += size * 1.5
    status_line(win, d, size, "[myproject] 0:dev*  1:claude  2:zsh")
    return finish(win)


def init_window(width=1180, size=26):
    """`reattachd init --anywhere` showing a QR code that encodes a placeholder URL."""
    qr = Image.open(store / "qr-example.png").convert("RGBA")
    height = 40 + size * 1.6 * 3 + qr.height + 40 + size * 1.6 * 2 + 30
    win, d = window(width, round(height), "MacBook Pro — zsh")
    mono = ImageFont.truetype(MONO, size)
    y = 92
    d.text((40, y), "$ reattachd init --anywhere", font=mono, fill=(235, 235, 235))
    y += size * 1.6 * 1.5
    d.text((40, y), "  Scan this QR code with the Reattach iOS app:", font=mono, fill=(200, 200, 200))
    y += size * 1.6 * 1.5
    win.alpha_composite(qr, (40 + size * 2, round(y)))
    y += qr.height + 30
    d.text((40, y), "  Token: expires in 1h", font=mono, fill=(150, 150, 150))
    y += size * 1.6
    d.text((40, y), "$ _", font=mono, fill=(235, 235, 235))
    return finish(win)


def status_bar(lang):
    """The 9:41 status bar from a light iPhone capture, turned white for a dark wallpaper."""
    band = Image.open(store / "iphone" / f"1-sessions-{lang}.png").convert("L").crop((0, 0, 1320, 170))
    white = Image.new("RGBA", band.size, (255, 255, 255, 255))
    white.putalpha(band.point(lambda v: max(0, 255 - v) * 2 if v < 200 else 0))
    return white


def home_screen(device, lang, k):
    """A Home Screen with the Reattach widgets, sized like the device's display."""
    sw, sh = DEVICES[device]["size"]
    screen = Image.new("RGBA", (sw, sh))
    d = ImageDraw.Draw(screen)
    top, bottom = (40, 44, 66), (14, 14, 22)
    for y in range(sh):
        t = y / sh
        d.line([(0, y), (sw, y)], fill=tuple(round(a + (b - a) * t) for a, b in zip(top, bottom)) + (255,))
    glow = Image.new("RGBA", screen.size, (0, 0, 0, 0))
    ImageDraw.Draw(glow).ellipse([-sw * 0.2, sh * 0.4, sw * 0.8, sh * 0.9], fill=(90, 70, 150, 90))
    screen.alpha_composite(glow.filter(ImageFilter.GaussianBlur(220)))
    if device == "iphone":
        screen.alpha_composite(status_bar(lang))
    else:
        d.text((round(60 * k), round(40 * k)), "9:41", font=ImageFont.truetype(FONTS["en"]["kicker"], round(44 * k)), fill=(255, 255, 255))
    radius = round(72 * k)
    medium, small = (scaled(Image.open(store / "widgets" / f"{n}-{lang}.png").convert("RGBA"), k) for n in ["medium", "small"])
    medium.putalpha(mask(medium.size, radius))
    small.putalpha(mask(small.size, radius))
    x, y = round(114 * k), round(250 * k)
    screen.alpha_composite(medium, (x, y))
    y += medium.height + round(100 * k)
    screen.alpha_composite(small, (x, y))
    icon = Image.open(app_icon).convert("RGBA").resize((round(192 * k), round(192 * k)), Image.LANCZOS)
    icon.putalpha(mask(icon.size, round(44 * k)))
    ix, iy = x + small.width + round(120 * k), y + round(10 * k)
    screen.alpha_composite(icon, (ix, iy))
    d.text((ix + icon.width // 2, iy + icon.height + round(28 * k)), "Reattach",
           font=ImageFont.truetype(FONTS["en"]["sub"], round(36 * k)), fill=(255, 255, 255), anchor="mm")
    return screen


def capture(device, name, lang):
    return Image.open(store / device / f"{name}-{lang}.png")


def render(device, scene, lang):
    spec = DEVICES[device]
    width, height = spec["size"]
    img, top = header(scene, lang, device, spec)

    def app(shot, w):
        return framed(shot, w, spec["bezel"], spec["radius"])

    if scene == "permissions":
        shot = capture(device, "4-permissions", lang)
        if device == "iphone":
            place(img, claude_window(1140, 700), (70, top + 28), alpha=140, blur=60)
            place(img, framed(shot, 980, 28, 120), (290, top + 388))
        elif device == "ipad":
            place(img, scaled(claude_window(), 1.5), (110, top), alpha=140, blur=60)
            place(img, app(shot, 1420), (width - 1420 - 68 - 110, top + 520))
        else:
            place(img, claude_window(1260, 520), (70, top), alpha=140, blur=60)
            place(img, app(shot, 860), (width - 860 - 48 - 70, top + 400))
    elif scene == "glance":
        watch = Image.open(store / "watch" / f"2-detail-{lang}.png")
        if device == "iphone":
            place(img, framed(home_screen(device, lang, 1.0), 1060, 28, 120), (70, top + 88))
            w = framed(watch, 560, 50, 122)
            place(img, w, (width - w.width - 40, height - w.height - 60))
        elif device == "ipad":
            place(img, app(home_screen(device, lang, 1.3), 1500), (110, top), alpha=140, blur=60)
            w = framed(watch, 640, 56, 140)
            place(img, w, (width - w.width - 90, height - w.height - 140))
        else:
            place(img, app(home_screen(device, lang, 1.0), 900), (70, top))
            w = framed(watch, 480, 44, 106)
            place(img, w, (width - w.width - 50, height - w.height - 60))
    elif scene == "tmux":
        shot = capture(device, "2-layout", lang)
        if device == "iphone":
            place(img, panes_window(), (70, top + 38), alpha=140, blur=60)
            p = framed(shot, 640, 22, 80)
            place(img, p, (width - p.width - 90, top + 678))
        elif device == "ipad":
            place(img, scaled(panes_window(1180, 480, 22), 1.55), (110, top), alpha=140, blur=60)
            place(img, app(shot, 1000), (110, top + 700))
        else:
            place(img, panes_window(1260, 470, 22), (70, top), alpha=140, blur=60)
            p = app(shot, 640)
            place(img, p, (width - p.width - 70, top + 500))
    elif scene == "setup":
        shot = capture(device, "7-scan", lang)
        if device == "iphone":
            place(img, scaled(init_window(), 0.9), (70, top + 38), alpha=140, blur=60)
            p = framed(shot, 820, 26, 100)
            place(img, p, (width - p.width - 70, top + 538))
        elif device == "ipad":
            place(img, scaled(init_window(), 1.25), (110, top), alpha=140, blur=60)
            p = app(shot, 1300)
            place(img, p, (width - p.width - 110, top + 760))
        else:
            place(img, scaled(init_window(), 0.85), (70, top), alpha=140, blur=60)
            p = app(shot, 760)
            place(img, p, (width - p.width - 70, top + 470))
    else:
        if device == "iphone":
            p = framed(capture(device, "1-sessions", lang), 1120, 28, 125)
            place(img, p, ((width - p.width) // 2, top + 108))
        elif device == "ipad":
            p = app(capture(device, "0-pane", lang), 1780)
            place(img, p, ((width - p.width) // 2, top))
        else:
            p = app(capture(device, "1-sessions", lang), 1140)
            place(img, p, ((width - p.width) // 2, top))
    return img.convert("RGB")


def main():
    for locale, lang in LOCALES.items():
        folder = out / locale
        for old in folder.glob("*.png"):
            old.unlink()
        for device, spec in DEVICES.items():
            for i, scene in enumerate(SCENES, 1):
                target = folder / f"{i}_{spec['prefix']}_{scene}.png"
                render(device, scene, lang).save(target)
                print(target.relative_to(root))
        for i, name in enumerate(["1-list", "2-detail"], 1):
            target = folder / f"{i}_APP_WATCH_46_{name[2:]}.png"
            shutil.copy(store / "watch" / f"{name}-{lang}.png", target)
            print(target.relative_to(root))


if __name__ == "__main__":
    main()
