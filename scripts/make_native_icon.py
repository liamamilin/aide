#!/usr/bin/env python3
"""Generate the native app icon from the vendored Tabler message-2 glyph.

Usage: make_native_icon.py OUT.icns
"""
import subprocess
import sys
import tempfile
from pathlib import Path

from AppKit import (
    NSBezierPath,
    NSBitmapImageRep,
    NSColor,
    NSCompositingOperationSourceOver,
    NSGradient,
    NSImage,
    NSMakeRect,
    NSPNGFileType,
)

GLYPH = Path(__file__).resolve().parents[1] / "ai_desktop/assets/tabler/message-2.svg"


def render(size: int, glyph: NSImage) -> bytes:
    image = NSImage.alloc().initWithSize_((size, size))
    image.lockFocus()
    inset = size * 100 / 1024
    body = NSMakeRect(inset, inset, size - 2 * inset, size - 2 * inset)
    path = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(body, size * 0.185, size * 0.185)
    gradient = NSGradient.alloc().initWithStartingColor_endingColor_(
        NSColor.colorWithSRGBRed_green_blue_alpha_(33 / 255, 86 / 255, 78 / 255, 1),
        NSColor.colorWithSRGBRed_green_blue_alpha_(17 / 255, 54 / 255, 49 / 255, 1),
    )
    gradient.drawInBezierPath_angle_(path, -90)
    glyph_side = size * 0.59
    glyph_inset = (size - glyph_side) / 2
    glyph.drawInRect_fromRect_operation_fraction_(
        NSMakeRect(glyph_inset, glyph_inset, glyph_side, glyph_side),
        NSMakeRect(0, 0, 0, 0),
        NSCompositingOperationSourceOver,
        1.0,
    )
    image.unlockFocus()
    rep = NSBitmapImageRep.alloc().initWithData_(image.TIFFRepresentation())
    return bytes(rep.representationUsingType_properties_(NSPNGFileType, None))


def main(out: Path) -> None:
    glyph = NSImage.alloc().initWithData_(GLYPH.read_bytes().replace(b"currentColor", b"#edf9ee"))
    if glyph is None or not glyph.isValid():
        raise ValueError(f"Invalid SVG icon: {GLYPH}")
    with tempfile.TemporaryDirectory(prefix="aide-icon.") as work:
        iconset = Path(work) / "AppIcon.iconset"
        iconset.mkdir()
        for base in (16, 32, 128, 256, 512):
            (iconset / f"icon_{base}x{base}.png").write_bytes(render(base, glyph))
            (iconset / f"icon_{base}x{base}@2x.png").write_bytes(render(base * 2, glyph))
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(out)], check=True)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
