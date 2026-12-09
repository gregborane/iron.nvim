.PHONY: test test-images

test: test-images

# Python coverage requires matplotlib, Pillow, and IPython.
test-images:
	python -m unittest discover -s tests/images -p 'test_*.py'
	nvim --headless -u NONE -l tests/images/transport.lua
	nvim --headless -u NONE -l tests/images/sixel.lua
