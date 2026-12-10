-- Real PTY transport through termopen. nvim_ui_send is captured because a
-- headless Neovim has no host terminal, but OSC parsing, terminal-buffer
-- updates, extmarks, scheduling, scrolling, resizing, and cleanup are real.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.opt.termguicolors = true
vim.opt.swapfile = false
vim.opt.laststatus = 0
vim.env.TMUX = nil
vim.env.TERM = "xterm"

local esc = string.char(27)
local sent = {}
vim.api.nvim_ui_send = function(sequence)
	sent[#sent + 1] = sequence
end

local lowlevel = require("iron.lowlevel")
require("iron.config").close_window_on_exit = false
local frontend = arg[1] or "python"
local commands = {
	python = { "python", "-q" },
	ipython = { "python", "-m", "IPython", "--simple-prompt", "--no-autoindent" },
	jupyter = { "python", "-m", "jupyter_console", "--no-confirm-exit" },
}
assert(commands[frontend], "unknown frontend: " .. frontend)
local runtime_dir = vim.fn.tempname()
vim.fn.mkdir(runtime_dir, "p")

local function text(bufnr)
	return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function wait_for(test, message, bufnr, timeout)
	assert(vim.wait(timeout or 20000, function()
		vim.cmd("redraw")
		return test()
	end, 10), message .. (bufnr and (": " .. text(bufnr)) or ""))
end

local function send(meta, code)
	-- chansend receives terminal keystrokes; Enter is carriage return. A bare
	-- newline leaves jupyter-console at its continuation prompt.
	vim.fn.chansend(meta.job, code .. "\r")
	if frontend == "jupyter" then
		vim.wait(100)
		if vim.fn.jobwait({ meta.job }, 0)[1] == -1 then
			vim.fn.chansend(meta.job, "\r")
		end
	end
end

local function start()
	local bufnr = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_current_buf(bufnr)
	local meta = lowlevel.create_repl_on_current_window("python", {
		command = commands[frontend],
		image = { protocol = "sixel", max_images = 10, max_bytes = 4 * 1024 * 1024 },
		env = {
			IPYTHONDIR = runtime_dir .. "/ipython",
			JUPYTER_RUNTIME_DIR = runtime_dir .. "/jupyter",
		},
	}, bufnr, bufnr)
	assert(vim.bo[bufnr].buftype == "terminal", "termopen did not create a terminal buffer")
	wait_for(function()
		return text(bufnr):find(frontend == "python" and ">>>" or "In [1]:", 1, true) ~= nil
	end, frontend .. " did not start", bufnr)
	if frontend == "jupyter" then
		-- The first prompt can precede prompt-toolkit's completed terminal setup.
		vim.wait(500)
	end
	return bufnr, meta
end

local function stop(bufnr, meta)
	send(meta, "exit()")
	assert(vim.fn.jobwait({ meta.job }, 20000)[1] == 0, frontend .. " did not exit: " .. text(bufnr))
	local ns = vim.api.nvim_get_namespaces().IronSixel
	wait_for(function()
		return not ns or #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 0
	end, "process exit did not clean up SIXEL anchors", bufnr, 2000)
	vim.api.nvim_buf_delete(bufnr, { force = true })
end

-- Exercise the actual callback/buffer-sync race through a PTY. The OSC is
-- deliberately flushed well before its blank reservation lines, mirroring a
-- Python emitter batching boundary. The first scheduled paint must leave the
-- image pending; the later terminal update must establish and paint it.
local function delayed_reservation()
	local bufnr = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_current_buf(bufnr)
	local code = [[
import base64, os, sys, time
data = b'\x1bP0;1;0q"1;1;1;1#0;2;100;0;0@\x1b\\'
image_id = int(os.environ['IRON_IMAGE_NAMESPACE']) * 65536 + 1
payload = base64.b64encode(data).decode('ascii')
sys.stdout.write('\x1b[999B\r')
sys.stdout.write(f'\x1b]51;iron-image;{image_id};2;2;0;0;{payload}\x07')
sys.stdout.flush()
time.sleep(0.5)
sys.stdout.write(('\r  \r\n') * 2)
sys.stdout.flush()
time.sleep(5)
]]
	local meta = lowlevel.create_repl_on_current_window("python", {
		command = { "python", "-u", "-c", code },
		image = { protocol = "sixel", max_images = 2, max_bytes = 1024 },
	}, bufnr, bufnr)
	assert(vim.bo[bufnr].buftype == "terminal", "delayed fixture did not create a terminal buffer")
	local ns = vim.api.nvim_get_namespaces().IronSixel
	wait_for(function()
		return ns and #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 1
	end, "PTY image was not anchored before its reservation", bufnr, 500)
	local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})[1]
	local initial = vim.api.nvim_buf_get_lines(bufnr, mark[2], mark[2] + 2, false)
	assert(
		#initial < 2,
		"delayed fixture did not expose the pre-reservation state"
	)
	-- Leave the anchor visible in an inactive REPL window before the reservation
	-- arrives. No REPL focus, redraw, cursor movement, or mouse input may be
	-- needed after the terminal update.
	local repl_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_cursor(repl_win, { mark[2] + 1, 0 })
	vim.api.nvim_win_call(repl_win, function()
		vim.cmd("normal! zt")
	end)
	vim.cmd("vnew")
	local source_win = vim.api.nvim_get_current_win()
	vim.wait(100, function()
		vim.cmd("redraw")
		return false
	end, 10)
	assert(
		#vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 1,
		"initial PTY reservation miss permanently released the image"
	)
	sent = {}
	assert(vim.wait(1000, function()
		return #vim.api.nvim_buf_get_lines(bufnr, mark[2], mark[2] + 2, false) == 2
	end, 10), "delayed PTY reservation lines did not arrive")
	assert(vim.wait(2000, function()
		return table.concat(sent):find(esc .. "P0;1;0q", 1, true) ~= nil
	end, 10), "PTY image needed cursor, mouse, or redraw input to paint: " .. text(bufnr))
	assert(vim.api.nvim_get_current_win() == source_win, "SIXEL rendering focused the REPL")
	vim.fn.jobstop(meta.job)
	vim.fn.jobwait({ meta.job }, 2000)
	wait_for(function()
		return #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 0
	end, "delayed fixture did not clean up SIXEL anchors", bufnr, 2000)
	vim.api.nvim_win_close(source_win, true)
	vim.api.nvim_buf_delete(bufnr, { force = true })
end

delayed_reservation()

local bufnr, meta = start()
local ns = vim.api.nvim_get_namespaces().IronSixel
sent = {}
send(meta, table.concat({
	"from PIL import Image",
	"Image.new('RGB', (32, 32), (255, 0, 0)).show()",
}, "; "))
wait_for(function()
	return ns
		and #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 1
		and table.concat(sent):find(esc .. "P0;1;0q", 1, true)
end, "real Python image transport did not produce a SIXEL placement", bufnr)
send(meta, "print('IRON_IMAGE_DONE')")
wait_for(function()
	return text(bufnr):find("IRON_IMAGE_DONE", 1, true) ~= nil
end, "REPL did not resume after rendering an image", bufnr)
assert(not text(bufnr):find("iron-image;", 1, true), "image OSC leaked into terminal text")
assert(not text(bufnr):find(vim.fn.nr2char(0x10eeee), 1, true), "Kitty placeholders leaked into SIXEL mode")

local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})[1]
local reserved = vim.api.nvim_buf_get_lines(bufnr, mark[2], mark[2] + 2, false)
assert(#reserved == 2 and not reserved[1]:find("%S") and not reserved[2]:find("%S"), "PTY reservation lines are invalid")

-- Move the image out of view, then bring it back and resize the real window.
send(meta, "print('\\n'.join('SCROLL_%03d' % i for i in range(100)))")
wait_for(function()
	return text(bufnr):find("SCROLL_099", 1, true) ~= nil
end, "scroll fixture output did not arrive", bufnr)
vim.cmd("normal! Gzt")
vim.cmd("redraw!")
vim.wait(50)
sent = {}
vim.cmd("normal! ggzt")
vim.cmd("redraw!")
wait_for(function()
	return table.concat(sent):find(esc .. "P0;1;0q", 1, true) ~= nil
end, "SIXEL was not restored after scrolling", bufnr, 2000)
sent = {}
vim.o.columns = vim.o.columns + 1
vim.cmd("redraw!")
wait_for(function()
	return table.concat(sent):find(esc .. "P0;1;0q", 1, true) ~= nil
end, "SIXEL was not repainted after resizing", bufnr, 2000)

lowlevel.send_to_repl(meta, string.char(12))
wait_for(function()
	return #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 0
end, "IronClear retained SIXEL anchors", bufnr, 2000)
sent = {}
send(meta, "from PIL import Image; Image.new('RGB', (8, 8)).show()")
wait_for(function()
	return #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 1
end, "SIXEL session did not accept an image after IronClear", bufnr, 2000)
mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})[1]
vim.api.nvim_win_set_cursor(0, { mark[2] + 1, 0 })
vim.cmd("normal! zt")
wait_for(function()
	return table.concat(sent):find(esc .. "P0;1;0q", 1, true)
end, "SIXEL session did not render after IronClear", bufnr, 2000)

stop(bufnr, meta)

-- A fresh terminal session after cleanup must attach a fresh backend and
-- accept another real PTY image transfer.
bufnr, meta = start()
ns = vim.api.nvim_get_namespaces().IronSixel
sent = {}
send(meta, "from PIL import Image; print('RESTART_READY')")
wait_for(function()
	local _, count = text(bufnr):gsub("RESTART_READY", "")
	return count >= 2
end, "restarted REPL did not accept input", bufnr)
send(meta, "Image.new('RGB', (8, 8)).show(); print('RESTART_DONE')")
wait_for(function()
	local _, count = text(bufnr):gsub("RESTART_DONE", "")
	return count >= 2 and #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) == 1
end, "restarted REPL did not retain its image", bufnr)
mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})[1]
vim.api.nvim_win_set_cursor(0, { mark[2] + 1, 0 })
vim.cmd("normal! zt")
wait_for(function()
	return table.concat(sent):find(esc .. "P0;1;0q", 1, true)
end, "restarted REPL did not render", bufnr)
stop(bufnr, meta)
vim.fn.delete(runtime_dir, "rf")

print("PASS: SIXEL " .. frontend .. " PTY timing, terminal attachment, scrolling, resizing, restart, cleanup")
