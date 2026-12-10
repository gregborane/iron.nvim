"""Inline images for Iron Python REPLs; Kitty transport uses only the stdlib."""

import base64
import io
import itertools
import math
import os
import shutil
import sys
import threading


PLACEHOLDER = "\U0010eeee"
DIACRITICS = (
    "\u0305\u030d\u030e\u0310\u0312\u033d\u033e\u033f\u0346\u034a"
    "\u034b\u034c\u0350\u0351\u0352\u0357\u035b\u0363\u0364\u0365"
)
MAX_IMAGE_BYTES = 12 * 1024 * 1024
MAX_PNG_BYTES = MAX_IMAGE_BYTES  # Backward-compatible module constant.
MAX_PNG_DIMENSION = 100_000
MAX_PNG_PIXELS = 100_000_000
_RAW_CHUNK_SIZE = 3072  # Encodes to Kitty's required 4096-byte chunks.
_WRITE_BATCH = 16
_ids = itertools.count(1)
_lock = threading.Lock()
_extensions = {}
_pillow_viewer = None
_startup_installed = False
_transport_config = None
_kernel = False


def _environment_int(name, default, minimum, maximum):
    try:
        value = int(os.environ.get(name, default))
    except ValueError as error:
        raise RuntimeError(f"iron: invalid {name}") from error
    if not minimum <= value <= maximum:
        raise RuntimeError(f"iron: invalid {name}")
    return value


def _config():
    global _transport_config
    if _transport_config is not None:
        return _transport_config
    namespace = _environment_int("IRON_IMAGE_NAMESPACE", 0, 128, 255)
    protocol = os.environ.get("IRON_IMAGE_PROTOCOL", "kitty")
    if protocol not in ("kitty", "sixel"):
        raise RuntimeError("iron: unknown image protocol")
    cell_width = _environment_int("IRON_IMAGE_CELL_WIDTH", 8, 1, 64)
    cell_height = _environment_int("IRON_IMAGE_CELL_HEIGHT", 16, 1, 64)
    _transport_config = (namespace, protocol, cell_width, cell_height)
    return _transport_config


def _png_dimensions(png):
    if len(png) > MAX_IMAGE_BYTES:
        raise ValueError("iron: PNG exceeds the 12 MiB image limit")
    if (
        len(png) < 24
        or png[:8] != b"\x89PNG\r\n\x1a\n"
        or png[8:12] != b"\x00\x00\x00\x0d"
        or png[12:16] != b"IHDR"
    ):
        raise ValueError("iron: expected PNG data")
    width = int.from_bytes(png[16:20], "big")
    height = int.from_bytes(png[20:24], "big")
    if not width or not height:
        raise ValueError("iron: PNG dimensions must be positive")
    if (
        width > MAX_PNG_DIMENSION
        or height > MAX_PNG_DIMENSION
        or width * height > MAX_PNG_PIXELS
    ):
        raise ValueError("iron: PNG dimensions are too large")
    return width, height


def _read_png(image):
    if isinstance(image, (str, os.PathLike)):
        with open(image, "rb") as source:
            png = source.read(MAX_IMAGE_BYTES + 1)
    elif isinstance(image, bytes):
        png = image
    elif isinstance(image, bytearray):
        png = bytes(image)
    elif hasattr(image, "_repr_png_"):
        png = image._repr_png_()
        if isinstance(png, tuple):
            png = png[0]
        if isinstance(png, str):
            png = base64.b64decode(png, validate=True)
    else:
        raise TypeError("iron: display expects PNG bytes, a PNG path, or _repr_png_")
    if not isinstance(png, bytes):
        raise ValueError("iron: object did not provide PNG data")
    return png


def _kernel_shell():
    global _kernel
    if _kernel is False:
        shell = getattr(sys.modules.get("IPython"), "get_ipython", lambda: None)()
        _kernel = (
            shell
            if shell is not None and shell.__class__.__name__ == "ZMQInteractiveShell"
            else None
        )
    return _kernel


def _geometry(width, height, config):
    _, _, cell_width, cell_height = config
    terminal = shutil.get_terminal_size((80, 24))
    max_cols = max(1, min(terminal.columns - 3, 80))
    max_rows = max(1, min(terminal.lines // 2, len(DIACRITICS)))
    scale = min(
        1.0,
        max_cols * cell_width / width,
        max_rows * cell_height / height,
    )
    cols = max(1, math.ceil(width * scale / cell_width))
    rows = max(1, math.ceil(height * scale / cell_height))
    return cols, rows, terminal.columns


def _emit(data, cols, rows, terminal_columns, config):
    if len(data) > MAX_IMAGE_BYTES:
        raise ValueError("iron: encoded image exceeds the 12 MiB image limit")
    namespace, protocol, _, _ = config
    with _lock:
        serial = next(_ids)
        if serial >= 65536:
            raise RuntimeError("iron: image ID space exhausted; restart the REPL")
        image_id = namespace * 65536 + serial
        out = sys.stdout
        messages = []
        offsets = range(0, len(data), _RAW_CHUNK_SIZE)
        for part, offset in enumerate(offsets):
            chunk = base64.b64encode(data[offset : offset + _RAW_CHUNK_SIZE]).decode("ascii")
            more = int(offset + _RAW_CHUNK_SIZE < len(data))
            messages.append(
                f"\x1b]51;iron-image;{image_id};{cols};{rows};{part};{more};{chunk}\x07"
            )
            if len(messages) == _WRITE_BATCH:
                out.write("".join(messages))
                messages.clear()

        if protocol == "sixel":
            messages.append(("\r" + " " * cols + "\r\n") * rows)
        else:
            color = (
                f"\x1b[38;2;{image_id >> 16};{(image_id >> 8) & 255};{image_id & 255}m"
            )
            padding = " " * max(0, (terminal_columns - cols) // 2)
            for row in range(rows):
                cells = PLACEHOLDER + DIACRITICS[row] + DIACRITICS[0]
                cells += PLACEHOLDER * (cols - 1)
                messages.append("\r" + padding + color + cells + "\x1b[39m\r\n")
        if messages:
            out.write("".join(messages))
        out.flush()


def display(image):
    """Display a PNG path, PNG bytes, or an object implementing _repr_png_."""
    png = _read_png(image)
    width, height = _png_dimensions(png)
    shell = _kernel_shell()
    if shell is not None:
        shell.display_pub.publish({"image/png": base64.b64encode(png).decode("ascii")})
        return
    config = _config()
    cols, rows, terminal_columns = _geometry(width, height, config)
    data = png
    if config[1] == "sixel":
        from .sixel import encode

        data = encode(png, cols * config[2], rows * config[3])
    _emit(data, cols, rows, terminal_columns, config)


def _mime_png(png):
    if isinstance(png, str):
        if len(png) > 4 * ((MAX_IMAGE_BYTES + 2) // 3):
            raise ValueError("iron: PNG exceeds the 12 MiB image limit")
        return base64.b64decode(png, validate=True)
    return png


def _display_pillow(image):
    """Display a Pillow image without a PNG round trip in SIXEL mode."""
    width, height = image.size
    if (
        not width
        or not height
        or width > MAX_PNG_DIMENSION
        or height > MAX_PNG_DIMENSION
        or width * height > MAX_PNG_PIXELS
    ):
        raise ValueError("iron: image dimensions are too large")
    shell = _kernel_shell()
    config = None if shell is not None else _config()
    if config is not None and config[1] == "sixel":
        from .sixel import encode_image

        cols, rows, terminal_columns = _geometry(width, height, config)
        data = encode_image(image, cols * config[2], rows * config[3])
        _emit(data, cols, rows, terminal_columns, config)
        return
    output = io.BytesIO()
    png_image = (
        image
        if image.mode in ("1", "L", "LA", "P", "RGB", "RGBA", "I", "I;16")
        else image.convert("RGBA")
    )
    png_image.save(output, format="PNG")
    png = output.getvalue()
    if shell is not None:
        shell.display_pub.publish({"image/png": base64.b64encode(png).decode("ascii")})
        return
    cols, rows, terminal_columns = _geometry(width, height, config)
    _emit(png, cols, rows, terminal_columns, config)


def display_matplotlib(canvas):
    """Render an Agg canvas, bypassing PNG compression for SIXEL sessions."""
    config = _config()
    if config[1] != "sixel":
        output = io.BytesIO()
        canvas.print_png(output)
        display(output.getvalue())
        return
    from PIL import Image

    canvas.draw()
    size = canvas.get_width_height()
    image = Image.frombuffer("RGBA", size, canvas.buffer_rgba(), "raw", "RGBA", 0, 1)
    _display_pillow(image)


def display_jupyter(data):
    """Jupyter-console callable image handler; False preserves text fallback."""
    png = data.get("image/png")
    if png is None:
        return False
    try:
        display(_mime_png(png))
    except (ValueError, TypeError, RuntimeError, OSError) as error:
        print(str(error), file=sys.stderr)
        return False
    return True


def install_pillow():
    """Prefer inline output for Image.show(), without requiring Pillow."""
    global _pillow_viewer
    if _pillow_viewer is not None:
        return
    try:
        from PIL import ImageShow
    except ModuleNotFoundError as error:
        if error.name == "PIL":
            return
        raise

    class InlineViewer(ImageShow.Viewer):
        def show(self, image, **options):
            _display_pillow(image)
            return True

    _pillow_viewer = InlineViewer()
    ImageShow.register(_pillow_viewer, order=0)


def configure_browser():
    """Select Plotly's configured browser renderer without importing Plotly."""
    renderer = os.environ.setdefault("PLOTLY_RENDERER", "browser")
    loaded = sys.modules.get("plotly.io")
    if loaded is not None:
        loaded.renderers.default = renderer


def run_startup(namespace):
    """Install hooks, then execute the user's original Python startup file."""
    global _startup_installed
    install_pillow()
    configure_browser()
    _startup_installed = True
    startup = os.environ.get("IRON_IMAGE_PYTHONSTARTUP")
    if startup:
        try:
            with open(startup, "rb") as source:
                code = compile(source.read(), startup, "exec")
            exec(code, namespace)
        except Exception:
            import traceback

            traceback.print_exc()


def load_ipython_extension(shell):
    """Render IPython PNG display data while preserving normal text output."""
    if id(shell) in _extensions:
        return
    install_pillow()
    configure_browser()
    original = shell.display_pub.publish
    active_types = list(shell.display_formatter.active_types)
    shell.display_formatter.active_types = list(dict.fromkeys(active_types + ["image/png"]))

    def publish(data, metadata=None, **kwargs):
        if "image/png" in data:
            try:
                display(_mime_png(data["image/png"]))
                return
            except (ValueError, TypeError, RuntimeError) as error:
                print(str(error), file=sys.stderr)
        return original(data, metadata=metadata, **kwargs)

    original_hook = None
    if shell.__class__.__name__ != "ZMQInteractiveShell":
        shell.display_pub.publish = publish
        original_hook = shell.displayhook.write_format_data

        def write_format_data(data, md_dict=None):
            if not display_jupyter(data):
                return original_hook(data, md_dict)

        shell.displayhook.write_format_data = write_format_data
    _extensions[id(shell)] = (original, active_types, original_hook)


def unload_ipython_extension(shell):
    global _pillow_viewer
    previous = _extensions.pop(id(shell), None)
    if previous:
        shell.display_pub.publish, shell.display_formatter.active_types = previous[:2]
        if previous[2] is not None:
            shell.displayhook.write_format_data = previous[2]
    if not _extensions and not _startup_installed and _pillow_viewer is not None:
        from PIL import ImageShow

        if _pillow_viewer in ImageShow._viewers:
            ImageShow._viewers.remove(_pillow_viewer)
        _pillow_viewer = None
