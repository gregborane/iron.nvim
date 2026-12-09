.PHONY: test test-images

test: test-images

# Python coverage requires matplotlib, Pillow, IPython, jupyter-console, and
# ipykernel. The real-TUI check uses pyte when available to verify screen text.
test-images:
	python -m unittest discover -s tests/images -p 'test_*.py'
	nvim --headless -u NONE -l tests/images/transport.lua
	nvim --headless -u NONE -l tests/images/sixel.lua
	nvim --headless -u NONE -l tests/images/sixel_repl.lua python
	nvim --headless -u NONE -l tests/images/sixel_repl.lua ipython
	nvim --headless -u NONE -l tests/images/sixel_repl.lua jupyter
