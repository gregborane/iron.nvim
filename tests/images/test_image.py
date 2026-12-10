import base64
from contextlib import redirect_stdout
import io
import importlib
import itertools
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import unittest
from unittest.mock import patch
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import image as iron_image


def png_bytes(width=2, height=2):
    def chunk(kind, data):
        return (
            struct.pack(">I", len(data))
            + kind
            + data
            + struct.pack(">I", zlib.crc32(kind + data))
        )

    pixels = (b"\0" + b"\xff\0\0" * width) * height
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(pixels))
        + chunk(b"IEND", b"")
    )


class Images(unittest.TestCase):
    def setUp(self):
        self.env = patch.dict(
            os.environ,
            {
                "IRON_IMAGE_NAMESPACE": "128",
                "IRON_IMAGE_PROTOCOL": "kitty",
                "IRON_IMAGE_CELL_WIDTH": "8",
                "IRON_IMAGE_CELL_HEIGHT": "16",
            },
        )
        self.env.start()
        self.addCleanup(self.env.stop)
        iron_image._transport_config = None
        iron_image._ids = itertools.count(1)

    def capture(self, action):
        output = io.StringIO()
        with redirect_stdout(output):
            action()
        return output.getvalue()

    def chunks(self, text):
        return re.findall(
            r"\x1b\]51;iron-image;(\d+);(\d+);(\d+);(\d+);([01]);([^\x07]+)\x07",
            text,
        )

    def test_transport_chunks_ids_and_placeholders(self):
        png = png_bytes() + b"\0" * 10000
        text = self.capture(lambda: iron_image.display(png))
        chunks = self.chunks(text)
        self.assertGreater(len(chunks), 1)
        self.assertEqual(base64.b64decode("".join(chunk[5] for chunk in chunks)), png)
        self.assertEqual([int(chunk[3]) for chunk in chunks], list(range(len(chunks))))
        self.assertEqual([chunk[4] for chunk in chunks], ["1"] * (len(chunks) - 1) + ["0"])
        image_id, cols, rows = map(int, chunks[0][:3])
        self.assertEqual(image_id, 128 * 65536 + 1)
        self.assertEqual(text.count(iron_image.PLACEHOLDER), cols * rows)

    def test_geometry_preserves_aspect_ratio(self):
        with patch.object(
            iron_image.shutil, "get_terminal_size", return_value=os.terminal_size((100, 40))
        ):
            text = self.capture(lambda: iron_image.display(png_bytes(640, 480)))
        _, cols, rows = map(int, self.chunks(text)[0][:3])
        self.assertEqual((cols, rows), (54, 20))
        self.assertNotEqual((cols, rows), (80, 20))

    def test_small_image_is_not_upscaled(self):
        text = self.capture(lambda: iron_image.display(png_bytes(2, 2)))
        _, cols, rows = map(int, self.chunks(text)[0][:3])
        self.assertEqual((cols, rows), (1, 1))

    def test_invalid_and_oversized_dimensions_emit_nothing(self):
        output = io.StringIO()
        with redirect_stdout(output), self.assertRaises(ValueError):
            iron_image.display(b"not a png")
        malformed = bytearray(png_bytes())
        malformed[11] = 12
        with redirect_stdout(output), self.assertRaises(ValueError):
            iron_image.display(bytes(malformed))
        huge = bytearray(png_bytes())
        huge[16:20] = (100_001).to_bytes(4, "big")
        with redirect_stdout(output), self.assertRaisesRegex(ValueError, "too large"):
            iron_image.display(bytes(huge))
        self.assertEqual(output.getvalue(), "")

    def test_stdout_writes_are_batched(self):
        class Writes(io.StringIO):
            def __init__(self):
                super().__init__()
                self.calls = 0
                self.max_write = 0

            def write(self, text):
                self.calls += 1
                self.max_write = max(self.max_write, len(text))
                return super().write(text)

        output = Writes()
        with redirect_stdout(output):
            iron_image.display(png_bytes() + b"\0" * 100_000)
        self.assertEqual(len(self.chunks(output.getvalue())), 33)
        self.assertEqual(output.calls, 3)
        self.assertLess(output.max_write, 70_000)

    def test_environment_is_parsed_once_per_session(self):
        first = self.capture(lambda: iron_image.display(png_bytes()))
        os.environ["IRON_IMAGE_NAMESPACE"] = "129"
        second = self.capture(lambda: iron_image.display(png_bytes()))
        self.assertEqual(int(self.chunks(first)[0][0]) >> 16, 128)
        self.assertEqual(int(self.chunks(second)[0][0]) >> 16, 128)

    def test_compatibility_modules_alias_the_package(self):
        self.assertIs(importlib.import_module("iron_image").display, iron_image.display)
        self.assertIs(
            importlib.import_module("iron_image_backend").FigureCanvas,
            importlib.import_module("image.backend").FigureCanvas,
        )
        self.assertIs(
            importlib.import_module("iron_sixel").encode,
            importlib.import_module("image.sixel").encode,
        )

    def test_startup_script_runs_directly(self):
        startup = Path(__file__).resolve().parents[2] / "python/image/startup.py"
        result = subprocess.run([sys.executable, startup], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_sixel_pillow_and_matplotlib_avoid_png_round_trip(self):
        from PIL import Image

        os.environ["IRON_IMAGE_PROTOCOL"] = "sixel"
        iron_image._transport_config = None
        with patch("image.sixel.encode", side_effect=AssertionError("PNG decoder used")):
            text = self.capture(lambda: iron_image._display_pillow(Image.new("RGBA", (20, 10))))
        chunks = self.chunks(text)
        data = base64.b64decode("".join(chunk[5] for chunk in chunks))
        self.assertTrue(data.startswith(b"\x1bP0;1;0q"))
        self.assertNotIn(iron_image.PLACEHOLDER, text)
        self.assertEqual(text.count("\r\n"), int(chunks[0][2]))

        import matplotlib

        matplotlib.use("module://image.backend", force=True)
        import matplotlib.pyplot as plt

        plt.plot([1, 2], [1, 2])
        try:
            with patch("image.sixel.encode", side_effect=AssertionError("PNG decoder used")):
                text = self.capture(plt.show)
            self.assertIn("iron-image;", text)
            self.assertNotIn(iron_image.PLACEHOLDER, text)
        finally:
            plt.close("all")

    def test_ipython_hook_is_idempotent_and_restored(self):
        from IPython.terminal.interactiveshell import TerminalInteractiveShell

        shell = TerminalInteractiveShell.instance()
        original_publish = shell.display_pub.publish
        original_hook = shell.displayhook.write_format_data
        original_types = list(shell.display_formatter.active_types)
        iron_image.load_ipython_extension(shell)
        wrapped_publish = shell.display_pub.publish
        iron_image.load_ipython_extension(shell)
        self.assertIs(shell.display_pub.publish, wrapped_publish)
        try:
            output = self.capture(
                lambda: shell.display_pub.publish(
                    {"image/png": base64.b64encode(png_bytes()).decode("ascii")}
                )
            )
            self.assertIn("iron-image;", output)
        finally:
            iron_image.unload_ipython_extension(shell)
        self.assertEqual(shell.display_pub.publish, original_publish)
        self.assertEqual(shell.displayhook.write_format_data, original_hook)
        self.assertEqual(shell.display_formatter.active_types, original_types)

    def test_jupyter_invalid_image_falls_back(self):
        errors = io.StringIO()
        with patch("sys.stderr", errors):
            self.assertFalse(iron_image.display_jupyter({"text/plain": "text"}))
            self.assertFalse(iron_image.display_jupyter({"image/png": "invalid!"}))
        self.assertTrue(errors.getvalue())


if __name__ == "__main__":
    unittest.main()
