"""Page pictures for the sample PDFs of signature_test: usage pages.py folder.
Seven spreads, each a wash of its own with a line drawn right across the
fold and its half's page number in the book, on squared paper; and that
paper alone, carried on past every edge."""
import os, sys
from PIL import Image, ImageDraw, ImageFont

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
W, H = 450, 750
BEYOND = 60


def paper(beyond):
    """The open spread's paper and `beyond` more pixels on every side."""
    im = Image.new("RGB", (2 * W + 2 * beyond, H + 2 * beyond), (246, 243, 232))
    d = ImageDraw.Draw(im)
    for n in range(-10, 60):
        at = 20 + 37 * n + beyond
        d.line([(at, 0), (at, im.height)], fill=(170, 200, 226), width=3)
        d.line([(0, at), (im.width, at)], fill=(170, 200, 226), width=3)
    return im


font = ImageFont.load_default(200)
small = ImageFont.load_default(36)
for k in range(7):
    im = paper(0)
    d = ImageDraw.Draw(im)
    tint = [(196, 84, 60), (60, 120, 180), (90, 150, 80), (200, 150, 40), (130, 90, 160), (60, 150, 150), (150, 90, 90)][k]
    d.line([(60, 120 + 70 * k), (2 * W - 60, 640 - 70 * k)], fill=tint, width=14)
    d.rectangle([12, 12, 2 * W - 13, H - 13], outline=tint, width=6)
    for right in (0, 1):
        n = str(2 * k + 2 + right)
        d.text((W * right + W / 2, H / 2), n, font=font, fill=(40, 40, 40), anchor="mm")
        d.text((W * right + W / 2, H - 70), f"spread {k + 1} " + ("right" if right else "left"), font=small, fill=(90, 90, 90), anchor="mm")
    im.crop((0, 0, W, H)).save(f"{out}/{k}L.jpg", quality=92)
    im.crop((W, 0, 2 * W, H)).save(f"{out}/{k}R.jpg", quality=92)
paper(BEYOND).save(f"{out}/paper.jpg", quality=92)
