"""PYTHONSTARTUP entry point; leave the interactive namespace untouched."""
try:
    from image import run_startup
except ModuleNotFoundError as error:
    if error.name != "image":
        raise
    import sys
    from pathlib import Path

    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from image import run_startup

run_startup(globals())
