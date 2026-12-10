vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.opt.termguicolors = true
vim.opt.swapfile = false

local sent = {}
vim.api.nvim_ui_send = function(sequence)
	sent[#sent + 1] = sequence
end

local esc = string.char(27)
local image = require("iron.image")

local function png(width, height, extra)
	local function u32(value)
		return string.char(
			math.floor(value / 16777216) % 256,
			math.floor(value / 65536) % 256,
			math.floor(value / 256) % 256,
			value % 256
		)
	end
	return "\137PNG\r\n\26\n" .. u32(13) .. "IHDR" .. u32(width) .. u32(height) .. string.rep("\0", extra or 0)
end

local function session(settings)
	local buf = vim.api.nvim_create_buf(false, true)
	local opts = {}
	image.prepare("python", { "python" }, opts, buf, settings or {})
	return buf, opts, tonumber(opts.env.IRON_IMAGE_NAMESPACE) * 65536
end

local function emit(buf, body, cursor)
	vim.api.nvim_exec_autocmds("TermRequest", {
		buffer = buf,
		data = { sequence = esc .. "]51;iron-image;" .. body, cursor = cursor or { 1, 0 } },
	})
end

local function transfer(buf, id, data, cols, rows)
	local payload = vim.base64.encode(data)
	for part, offset in ipairs(vim.fn.range(1, #payload, 4096)) do
		local chunk = payload:sub(offset, offset + 4095)
		local more = offset + #chunk <= #payload and 1 or 0
		emit(buf, ("%d;%d;%d;%d;%d;%s"):format(id, cols or 2, rows or 2, part - 1, more, chunk))
	end
end

local first, first_opts, first_base = session({ max_images = 1 })
local second, second_opts = session()
assert(first_opts.env.IRON_IMAGE_NAMESPACE ~= second_opts.env.IRON_IMAGE_NAMESPACE, "sessions reused a namespace")

local ok = pcall(image.prepare, "python", { "python" }, { env = "invalid" }, first, {})
assert(not ok, "invalid environment unexpectedly initialized")
assert(
	#vim.api.nvim_get_autocmds({ group = "IronImages", buffer = first }) == 2,
	"failed reinitialization discarded the live session"
)

sent = {}
transfer(first, first_base + 1, png(2, 3), 2, 3)
assert(table.concat(sent):find("a=p,U=1", 1, true), "valid PNG was not placed")
assert(table.concat(sent):find("i=" .. (first_base + 1), 1, true), "wrong Kitty image ID")
local kitty_before_clear = #sent
image.clear(first)
assert(#sent == kitty_before_clear, "IronClear affected Kitty images")
assert(not package.loaded["iron.image.sixel"], "Kitty loaded the SIXEL renderer")

-- The header regression used to bind pcall's boolean result as the header and
-- fail with "attempt to get length of local 'header' (a boolean value)".
sent = {}
local large = png(100, 50, 4096 * 20)
transfer(first, first_base + 2, large, 10, 5)
assert(#sent == 3, "Kitty chunks were not batched into two uploads plus eviction")
assert(table.concat(sent):find("a=d,d=I,i=" .. (first_base + 1), 1, true), "count eviction failed")

local before = #sent
emit(first, ("%d;2;2;1;0;AAAA"):format(first_base + 3)) -- missing part zero
emit(first, ("%d;2;2;0;0;===="):format(first_base + 4)) -- invalid base64 padding
emit(first, ("%d;2;2;0;0;%s"):format(first_base + 5, string.rep("A", 4100)))
assert(#sent == before, "malformed transfer reached Kitty")

local bad_header = png(2, 2):sub(1, 8) .. "\0\0\0\12" .. png(2, 2):sub(13)
transfer(first, first_base + 6, bad_header, 2, 2)
assert(#sent == before, "malformed IHDR reached Kitty")

local payload = vim.base64.encode(png(2, 2, 4096))
local chunk = payload:sub(1, 4096)
emit(first, ("%d;2;2;0;1;%s"):format(first_base + 7, chunk))
emit(first, ("%d;2;2;0;1;%s"):format(first_base + 7, chunk)) -- duplicate
emit(first, ("%d;2;2;1;0;%s"):format(first_base + 7, payload:sub(4097)))
assert(#sent == before, "duplicated transfer was accepted")

emit(first, ("%d;2;2;0;1;%s"):format(first_base + 8, chunk))
emit(first, ("%d;2;2;2;0;%s"):format(first_base + 8, payload:sub(4097)))
assert(#sent == before, "reordered transfer was accepted")

local cleanup_before = #sent
image.detach(first)
assert(#sent == cleanup_before + 1 and sent[#sent]:find("a=d,d=I", 1, true), "detach did not release Kitty image")
image.detach(first) -- idempotent
assert(#sent == cleanup_before + 1, "second detach repeated cleanup")

local kitty = require("iron.image.kitty").new({ max_images = 1 })
assert(kitty.receive({ id = first_base + 100, cols = 1, rows = 1, chunks = { vim.base64.encode(png(1, 1)) } }))
kitty.detach()
local detached = #sent
assert(not kitty.receive({ id = first_base + 101, cols = 1, rows = 1, chunks = { vim.base64.encode(png(1, 1)) } }))
kitty.detach()
assert(#sent == detached, "detached Kitty backend accepted work or repeated cleanup")
vim.api.nvim_buf_delete(first, { force = true })
vim.api.nvim_buf_delete(second, { force = true })

local repeated = vim.api.nvim_create_buf(false, true)
image.prepare("python", { "python" }, {}, repeated, {})
image.prepare("python", { "python" }, {}, repeated, {})
assert(
	#vim.api.nvim_get_autocmds({ group = "IronImages", buffer = repeated }) == 2,
	"repeated initialization leaked handlers"
)
image.detach(repeated)
vim.api.nvim_buf_delete(repeated, { force = true })

-- Process exit owns image cleanup even when the terminal buffer is retained.
sent = {}
require("iron.config").close_window_on_exit = false
local lowlevel = require("iron.lowlevel")
local repl_buf = vim.api.nvim_create_buf(false, true)
local encoded = vim.base64.encode(png(2, 2))
local code = "import base64; from image import display; display(base64.b64decode('" .. encoded .. "'))"
local meta = lowlevel.create_repl_on_current_window("python", {
	command = { "python", "-c", code },
	image = true,
}, repl_buf, repl_buf)
assert(vim.fn.jobwait({ meta.job }, 10000)[1] == 0, "image REPL did not exit")
assert(vim.wait(1000, function()
	local output = table.concat(sent)
	return output:find("a=p,U=1", 1, true) and output:find("a=d,d=I", 1, true)
end), "process exit did not upload and release its image")
assert(vim.api.nvim_buf_is_valid(repl_buf), "close_window_on_exit=false deleted the buffer")
vim.api.nvim_buf_delete(repl_buf, { force = true })

local failed = vim.api.nvim_create_buf(false, true)
local ok = pcall(lowlevel.create_repl_on_current_window, "python", {
	command = { "/nonexistent/iron-python" },
	image = true,
}, failed, failed)
assert(not ok, "invalid executable unexpectedly started")
assert(
	#vim.api.nvim_get_autocmds({ group = "IronImages", buffer = failed }) == 0,
	"failed REPL startup leaked image handlers"
)
vim.api.nvim_buf_delete(failed, { force = true })

print("PASS: image transport validation, batching, namespaces, eviction, process/buffer/failure cleanup")
