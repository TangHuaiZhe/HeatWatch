#!/usr/bin/env python3
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter


ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "Assets.xcassets" / "AppIcon.appiconset"
SIZES = [16, 32, 64, 128, 256, 512, 1024]


def lerp(a, b, t):
    return int(a + (b - a) * t)


def rounded_rect_mask(size, radius):
    mask = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(mask)
    draw.rounded_rectangle([0, 0, size, size], radius=radius, fill=255)
    return mask


def draw_icon(size=1024):
    scale = size / 1024.0
    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))

    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    shadow_draw = ImageDraw.Draw(shadow)
    shadow_pad = int(46 * scale)
    shadow_draw.rounded_rectangle(
        [shadow_pad, shadow_pad + int(22 * scale), size - shadow_pad, size - shadow_pad + int(22 * scale)],
        radius=int(220 * scale),
        fill=(0, 0, 0, 90),
    )
    shadow = shadow.filter(ImageFilter.GaussianBlur(int(26 * scale)))
    image.alpha_composite(shadow)

    card = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    card_mask = rounded_rect_mask(size - int(96 * scale), int(200 * scale))
    card_layer = Image.new("RGBA", card_mask.size, (0, 0, 0, 0))
    card_pixels = card_layer.load()
    w, h = card_layer.size
    for y in range(h):
        ty = y / max(h - 1, 1)
        for x in range(w):
            tx = x / max(w - 1, 1)
            r = lerp(14, 30, ty)
            g = lerp(28, 42, ty)
            b = lerp(44, 58, ty)
            if tx > 0.55 and ty < 0.35:
                r += int(12 * (tx - 0.55))
                g += int(10 * (0.35 - ty))
            card_pixels[x, y] = (r, g, b, 255)
    card_layer.putalpha(card_mask)
    card.alpha_composite(card_layer, (int(48 * scale), int(48 * scale)))
    image.alpha_composite(card)

    draw = ImageDraw.Draw(image)
    inset = int(118 * scale)
    chip = [inset, inset, size - inset, size - inset]
    draw.rounded_rectangle(chip, radius=int(128 * scale), fill=(24, 42, 54, 235), outline=(76, 106, 122, 140), width=max(1, int(4 * scale)))

    pin_color = (87, 121, 135, 165)
    pin_w = int(22 * scale)
    pin_gap = int(74 * scale)
    for i in range(7):
        x = int((240 + i * pin_gap) * scale)
        draw.rounded_rectangle([x, int(76 * scale), x + pin_w, int(126 * scale)], radius=int(8 * scale), fill=pin_color)
        draw.rounded_rectangle([x, int(898 * scale), x + pin_w, int(948 * scale)], radius=int(8 * scale), fill=pin_color)
        y = int((240 + i * pin_gap) * scale)
        draw.rounded_rectangle([int(76 * scale), y, int(126 * scale), y + pin_w], radius=int(8 * scale), fill=pin_color)
        draw.rounded_rectangle([int(898 * scale), y, int(948 * scale), y + pin_w], radius=int(8 * scale), fill=pin_color)

    for i in range(5):
        p = int((264 + i * 98) * scale)
        draw.line([(p, int(226 * scale)), (p, int(798 * scale))], fill=(68, 94, 106, 80), width=max(1, int(3 * scale)))
        draw.line([(int(226 * scale), p), (int(798 * scale), p)], fill=(68, 94, 106, 80), width=max(1, int(3 * scale)))

    glow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    glow_draw = ImageDraw.Draw(glow)
    glow_draw.ellipse([int(270 * scale), int(238 * scale), int(754 * scale), int(786 * scale)], fill=(255, 95, 34, 95))
    glow = glow.filter(ImageFilter.GaussianBlur(int(44 * scale)))
    image.alpha_composite(glow)

    draw = ImageDraw.Draw(image)
    outer_flame = [
        (512, 770), (374, 704), (310, 574), (330, 442), (408, 350),
        (438, 276), (426, 210), (500, 260), (562, 342), (602, 270),
        (680, 372), (716, 486), (700, 612), (638, 714),
    ]
    outer_flame = [(int(x * scale), int(y * scale)) for x, y in outer_flame]
    draw.polygon(outer_flame, fill=(255, 92, 35, 255))
    draw.polygon(outer_flame, outline=(255, 176, 66, 235))

    mid_flame = [
        (514, 724), (420, 666), (382, 574), (402, 486), (462, 416),
        (488, 338), (548, 432), (604, 500), (620, 596), (584, 680),
    ]
    mid_flame = [(int(x * scale), int(y * scale)) for x, y in mid_flame]
    draw.polygon(mid_flame, fill=(255, 186, 64, 255))

    core = [
        (514, 682), (462, 632), (448, 570), (474, 510),
        (524, 438), (558, 536), (568, 604), (546, 656),
    ]
    core = [(int(x * scale), int(y * scale)) for x, y in core]
    draw.polygon(core, fill=(255, 244, 139, 255))

    needle_color = (131, 232, 210, 245)
    draw.arc([int(304 * scale), int(672 * scale), int(720 * scale), int(1088 * scale)], 205, 335, fill=needle_color, width=max(3, int(22 * scale)))
    draw.line([(int(512 * scale), int(784 * scale)), (int(650 * scale), int(680 * scale))], fill=needle_color, width=max(3, int(24 * scale)))
    draw.ellipse([int(482 * scale), int(754 * scale), int(542 * scale), int(814 * scale)], fill=(18, 42, 52, 255), outline=needle_color, width=max(2, int(10 * scale)))

    highlight = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    hi_draw = ImageDraw.Draw(highlight)
    hi_draw.rounded_rectangle([int(86 * scale), int(70 * scale), int(938 * scale), int(438 * scale)], radius=int(164 * scale), fill=(255, 255, 255, 22))
    highlight = highlight.filter(ImageFilter.GaussianBlur(int(14 * scale)))
    image.alpha_composite(highlight)

    return image


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    master = draw_icon(1024)
    master.save(OUT / "AppIcon-1024.png")
    for size in SIZES:
        target = OUT / f"AppIcon-{size}.png"
        if size == 1024:
            continue
        master.resize((size, size), Image.Resampling.LANCZOS).save(target)


if __name__ == "__main__":
    main()
