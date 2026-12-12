#!/usr/bin/env python3
"""Regenerate the Mac bundle and Google Play icons from the Android launcher art."""

from pathlib import Path
from xml.etree import ElementTree

from PIL import Image, ImageCms, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
RES = ROOT / "android/app/src/main/res"
ROBOT = RES / "drawable-nodpi/hall_e_launcher_full.webp"
PLAY = ROOT / "docs/store/android/imba-context-play-icon-512.png"
MAC = ROOT / "BundleResources/AppIcon.icns"
SIZES = (32, 64, 128, 256, 512, 1024)


def compose(robot, color, side, *, mac=False):
    canvas = Image.new("RGBA", (side, side), color if not mac else (0, 0, 0, 0))
    tile = side if not mac else side * 7 // 8
    if mac:
        inset = (side - tile) // 2
        ImageDraw.Draw(canvas).rounded_rectangle(
            (inset, inset, side - inset - 1, side - inset - 1),
            radius=round(tile * 0.23),
            fill=color,
        )
    # Match the Android launcher: 50.25dp of the 72dp visible safe area.
    height = round(tile * 50.25 / 72)
    width = round(height * robot.width / robot.height)
    foreground = robot.resize((width, height), Image.Resampling.LANCZOS)
    canvas.alpha_composite(foreground, ((side - width) // 2, (side - height) // 2))
    return canvas


def main():
    color = ElementTree.parse(RES / "values/ic_launcher_background.xml").findtext(
        ".//color[@name='ic_launcher_background']"
    )
    robot = Image.open(ROBOT).convert("RGBA")
    srgb = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    compose(robot, color, 512).save(PLAY, optimize=True, icc_profile=srgb)
    assert PLAY.stat().st_size <= 1024 * 1024
    layers = [compose(robot, color, size, mac=True) for size in SIZES]
    for layer in layers:
        layer.info["icc_profile"] = srgb
    layers[-1].save(MAC, format="ICNS", append_images=layers)


if __name__ == "__main__":
    main()
