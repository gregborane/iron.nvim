vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.opt.termguicolors = true
vim.opt.swapfile = false
vim.opt.laststatus = 0

local sent = {}
vim.api.nvim_ui_send = function(sequence)
	sent[#sent + 1] = sequence
end

local esc = string.char(27)
local image = require("iron.image")
local sixel = esc .. 'P0;1;0q"1;1;1;1#0;2;100;0;0@' .. esc .. "\\"

local function emit(buf, base, id, data, cursor, cols, rows)
	local payload = vim.base64.encode(data)
	vim.api.nvim_exec_autocmds("TermRequest", {
		buffer = buf,
		data = {
			sequence = esc
				.. "]51;iron-image;"
				.. ("%d;%d;%d;0;0;%s"):format(base + id, cols or 2, rows or 2, payload),
			cursor = cursor,
		},
	})
end

local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ "    " }, 80))
local opts = {}
image.prepare("python", { "python" }, opts, buf, {
	protocol = "sixel",
	max_images = 3,
	max_bytes = #sixel * 2,
})
local base = tonumber(opts.env.IRON_IMAGE_NAMESPACE) * 65536

emit(buf, base, 1, sixel, { 1, 0 }, 2, 2)
emit(buf, base, 2, sixel, { 10, 0 }, 2, 2)
vim.cmd("normal! ggzt")
vim.cmd("redraw!")
assert(vim.wait(500, function()
	return table.concat(sent):find(esc .. "P0;1;0q", 1, true) ~= nil
end), "visible SIXEL was not painted")
assert(not table.concat(sent):find(esc .. "_G", 1, true), "Kitty command leaked into SIXEL backend")

local ns = vim.api.nvim_get_namespaces().IronSixel
assert(#vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) == 2, "SIXEL anchors missing")
emit(buf, base, 3, sixel, { 20, 0 }, 2, 2)
assert(#vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) == 2, "byte-budget eviction failed")

-- Replacing a reserved line invalidates and releases the payload/anchor.
vim.api.nvim_buf_set_lines(buf, 9, 10, false, { "terminal output" })
assert(vim.wait(500, function()
	return #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) == 1
end), "invalid reservation was retained")

local floating = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
	relative = "editor",
	row = 20,
	col = 40,
	width = 10,
	height = 3,
})
sent = {}
vim.cmd("normal! 20Gzt")
vim.cmd("redraw!")
assert(vim.wait(500, function()
	return #sent > 0
end), "non-overlapping float disabled all SIXEL rendering")
vim.api.nvim_win_close(floating, true)

image.detach(buf)
local before = #sent
vim.cmd("redraw!")
vim.wait(50)
assert(#vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) == 0, "detach retained SIXEL anchors")
assert(#sent >= before, "detach scheduling failed")
vim.api.nvim_buf_delete(buf, { force = true })

print("PASS: SIXEL isolation, visible anchors, eviction, invalidation, non-overlapping floats, cleanup")
