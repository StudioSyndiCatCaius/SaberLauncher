# Builds res/burner.ico from res/saber.ico: same tile and saber, amber blade, plus a
# flame badge. Run: python res/make_burner_icon.py
import colorsys, os
from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
src = Image.open(os.path.join(HERE, "saber.ico"))
src.size = (256, 256)
src.load()
base = src.convert("RGBA")

# recolour the cyan blade/glow to amber; leave the dark tile and grey hilt alone
px = base.load()
for y in range(base.height):
    for x in range(base.width):
        r, g, b, a = px[x, y]
        if a == 0:
            continue
        h, s, v = colorsys.rgb_to_hsv(r / 255, g / 255, b / 255)
        if s > 0.25 and v > 0.35 and 0.45 < h < 0.62:
            h2 = 0.085  # amber
            nr, ng, nb = colorsys.hsv_to_rgb(h2, min(1, s * 1.05), v)
            px[x, y] = (int(nr * 255), int(ng * 255), int(nb * 255), a)

# badge, drawn 4x and downsampled for smooth edges
S = 4
badge = Image.new("RGBA", (256 * S, 256 * S), (0, 0, 0, 0))
d = ImageDraw.Draw(badge)
cx, cy, rad = 188 * S, 188 * S, 54 * S
d.ellipse([cx - rad - 6 * S, cy - rad - 6 * S, cx + rad + 6 * S, cy + rad + 6 * S], fill=(8, 10, 20, 255))  # cut-out ring
d.ellipse([cx - rad, cy - rad, cx + rad, cy + rad], fill=(24, 26, 38, 255))


def curve(points, n=24):
    """Closed Catmull-Rom loop through the points."""
    out = []
    k = len(points)
    for i in range(k):
        p0, p1, p2, p3 = (points[(i + j - 1) % k] for j in range(4))
        for t in (j / n for j in range(n)):
            out.append(tuple(
                0.5 * (2 * p1[a] + (p2[a] - p0[a]) * t + (2 * p0[a] - 5 * p1[a] + 4 * p2[a] - p3[a]) * t * t
                       + (3 * p1[a] - p0[a] - 3 * p2[a] + p3[a]) * t ** 3) for a in (0, 1)))
    return out


def flame(scale, dy, col):
    pts = [(2, -44), (14, -24), (27, -4), (29, 16), (18, 34), (0, 40), (-18, 34), (-28, 17), (-25, -2), (-15, -12), (-10, -4), (-6, -24)]
    d.polygon([(cx + x * scale * S, cy + (y * scale + dy) * S) for x, y in curve(pts)], fill=col)


flame(1.0, 0, (255, 122, 46, 255))
flame(0.56, 15, (255, 214, 102, 255))
badge = badge.resize((256, 256), Image.LANCZOS)

icon = Image.alpha_composite(base, badge)
icon.save(os.path.join(HERE, "burner.png"))
icon.save(os.path.join(HERE, "burner.ico"), sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
print("wrote burner.ico")
