"""Bounded Pillow-based SIXEL encoder, imported only for SIXEL sessions."""

import io
import re


_SIXEL_CHARS = bytes.maketrans(bytes(range(64)), bytes(range(63, 127)))
_RUNS = re.compile(r"(.)\1{3,}")


def _repeat(match):
    return f"!{len(match[0])}{match[1]}"


def encode_image(source, width, height):
    """Encode a Pillow image directly, preserving the caller's image object."""
    from PIL import Image

    if source.width * source.height > 16_000_000:
        raise ValueError("iron: SIXEL source exceeds 16 million pixels")
    if source.width > width or source.height > height:
        image = source.copy()
        image.thumbnail((width, height))
    else:
        image = source
    rgba = None
    if "A" in image.getbands() or "transparency" in image.info:
        rgba = image if image.mode == "RGBA" else image.convert("RGBA")
    alpha = rgba.getchannel("A") if rgba is not None else None
    if alpha is not None and alpha.getextrema()[0] < 255:
        rgb = Image.new("RGB", rgba.size, "white")
        rgb.paste(rgba, mask=alpha)
    else:
        rgb = image if image.mode == "RGB" else image.convert("RGB")
    quantized = rgb.quantize(colors=256)
    width, height = quantized.size
    palette = quantized.getpalette()
    pixels = quantized.tobytes()
    output = [f'\x1bP0;1;0q"1;1;{width};{height}']
    for color in sorted(set(pixels)):
        rgb = palette[color * 3 : color * 3 + 3]
        output.append(f"#{color};2;" + ";".join(str(round(v * 100 / 255)) for v in rgb))
    for top in range(0, height, 6):
        # Allocate planes only for colors present in this six-row band.
        bands = [None] * 256
        used = []
        for y in range(top, min(top + 6, height)):
            bit = 1 << (y - top)
            offset = y * width
            for x, color in enumerate(pixels[offset : offset + width]):
                band = bands[color]
                if band is None:
                    band = bands[color] = bytearray(width)
                    used.append(color)
                band[x] |= bit
        for color in sorted(used):
            output.append(f"#{color}")
            # Translate and find compressible runs in C rather than per pixel.
            chars = bands[color].rstrip(b"\0").translate(_SIXEL_CHARS).decode("ascii")
            output.append(_RUNS.sub(_repeat, chars))
            output.append("$")
        if top + 6 < height:
            output.append("-")
    output.append("\x1b\\")
    return "".join(output).encode("ascii")


def encode(png, width, height):
    """Backward-compatible PNG entry point."""
    try:
        from PIL import Image
    except ImportError as error:
        raise RuntimeError("iron: SIXEL requires Pillow (python -m pip install Pillow)") from error
    with Image.open(io.BytesIO(png)) as source:
        return encode_image(source, width, height)
