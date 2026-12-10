-- SIXEL has no persistent terminal image IDs. Retain bounded payloads at
-- buffer anchors and repaint only placements visible in the current tabpage.
local M = {}

local api = vim.api
local esc = string.char(27)
local ns = api.nvim_create_namespace("IronSixel")
local states = {}
local attached = {}
local queued = false
local painting = false
local dirty = false
local painted = false
local painted_windows = {}
local schedule
local tmux = (vim.env.TMUX and vim.env.TMUX ~= "") or (vim.env.TERM or ""):match("^tmux") ~= nil
local reservation_retry_ms = 20
local reservation_retry_limit = 100

local prefix = esc .. "7" .. esc .. "[?80s" .. esc .. "[?80l"
	.. esc .. "[?1070s" .. esc .. "[?1070h"
local suffix = esc .. "[?1070r" .. esc .. "[?80r" .. esc .. "8"

local function release(state, item)
	if not item.data then
		return
	end
	state.bytes = state.bytes - item.bytes
	state.count = state.count - 1
	state.order[item.index] = nil
	state.by_mark[item.mark] = nil
	item.data = nil
	if api.nvim_buf_is_valid(state.bufnr) then
		pcall(api.nvim_buf_del_extmark, state.bufnr, ns, item.mark)
	end
	while state.first <= state.last and state.order[state.first] == nil do
		state.first = state.first + 1
	end
end

local function reservation_valid(state, row, item)
	local lines = api.nvim_buf_get_lines(state.bufnr, row, row + item.rows, false)
	if #lines ~= item.rows then
		return false
	end
	for _, text in ipairs(lines) do
		if text:find("%S") then
			return false
		end
	end
	return true
end

local function retry_reservation(state, item, remaining)
	vim.defer_fn(function()
		if states[state.bufnr] ~= state or not state.active or not item.data or item.reserved then
			return
		end
		local mark = api.nvim_buf_get_extmark_by_id(state.bufnr, ns, item.mark, { details = true })
		if #mark == 0 or mark[3].invalid then
			return
		end
		if reservation_valid(state, mark[1], item) then
			schedule()
		elseif remaining > 1 then
			retry_reservation(state, item, remaining - 1)
		end
	end, reservation_retry_ms)
end

local function validate_changes(state)
	state.validation_queued = false
	if states[state.bufnr] ~= state or not api.nvim_buf_is_valid(state.bufnr) then
		return
	end
	local first = math.max(0, state.changed_first - 63)
	local last = math.min(api.nvim_buf_line_count(state.bufnr) - 1, state.changed_last + 63)
	state.changed_first, state.changed_last = nil, nil
	if last < first then
		return
	end
	local marks = api.nvim_buf_get_extmarks(
		state.bufnr,
		ns,
		{ first, 0 },
		{ last, -1 },
		{ details = true }
	)
	for _, mark in ipairs(marks) do
		local item = state.by_mark[mark[1]]
		local invalid = item
			and item.data
			and (mark[4].invalid or (item.reserved and not reservation_valid(state, mark[2], item)))
		if invalid then
			release(state, item)
		end
	end
end

local function changed(state, first, last)
	state.changed_first = math.min(state.changed_first or first, first)
	state.changed_last = math.max(state.changed_last or last, last)
	if state.validation_queued then
		return
	end
	state.validation_queued = true
	vim.schedule(function()
		validate_changes(state)
		schedule()
	end)
end

local function overlap(a, b)
	return a.row <= b.bottom and a.bottom >= b.row and a.col <= b.right and a.right >= b.col
end

local function float_rectangles(windows)
	local result = {}
	for _, win in ipairs(windows) do
		if api.nvim_win_get_config(win).relative ~= "" then
			local info = vim.fn.getwininfo(win)[1]
			if info then
				result[#result + 1] = {
					row = info.winrow,
					bottom = info.winrow + info.height - 1,
					col = info.wincol,
					right = info.wincol + info.width - 1,
				}
			end
		end
	end
	return result
end

local function covered(placement, floats)
	local rectangle = {
		row = placement.row,
		bottom = placement.row + placement.item.rows - 1,
		col = placement.col,
		right = placement.col + placement.item.cols - 1,
	}
	for _, float in ipairs(floats) do
		if overlap(rectangle, float) then
			return true
		end
	end
	return false
end

local function placements()
	local result = {}
	if vim.fn.pumvisible() == 1 then
		return result
	end
	local windows = api.nvim_tabpage_list_wins(0)
	local floats = float_rectangles(windows)
	for _, win in ipairs(windows) do
		if api.nvim_win_get_config(win).relative == "" then
			local bufnr = api.nvim_win_get_buf(win)
			local state = states[bufnr]
			if state and state.count > 0 then
				local info = vim.fn.getwininfo(win)[1]
				local marks = api.nvim_buf_get_extmarks(
					bufnr,
					ns,
					{ info.topline - 1, 0 },
					{ info.botline - 1, -1 },
					{ details = true }
				)
				for _, mark in ipairs(marks) do
					local item = state.by_mark[mark[1]]
					if item and item.data then
						-- TermRequest can precede the terminal's reserved-line update.
						-- Only a reservation which succeeded before can become invalid.
						local valid = not mark[4].invalid and reservation_valid(state, mark[2], item)
						if mark[4].invalid or (item.reserved and not valid) then
							release(state, item)
						elseif valid then
							item.reserved = true
							local first = vim.fn.screenpos(win, mark[2] + 1, 1)
							local last = vim.fn.screenpos(win, mark[2] + item.rows, 1)
							-- SIXEL cannot be clipped safely at split boundaries. A partially
							-- visible reservation is deliberately omitted until fully visible.
							if first.row > 0
								and last.row == first.row + item.rows - 1
								and first.col + item.cols <= info.wincol + info.width
								and last.row < info.winrow + info.height
							then
								local placement = { row = first.row, col = first.col, item = item, win = win }
								if not covered(placement, floats) then
									result[#result + 1] = placement
								end
							end
						end
					end
				end
			end
		end
	end
	return result
end

local function send(placement)
	local sequence = prefix
		.. (esc .. "[%d;%dH"):format(placement.row, placement.col)
		.. placement.item.data
		.. suffix
	if tmux then
		sequence = esc .. "Ptmux;" .. sequence:gsub(esc, esc .. esc) .. esc .. "\\"
	end
	api.nvim_ui_send(sequence)
end

local function paint()
	local visible = placements()
	if painted or #visible > 0 then
		-- Raw SIXEL is outside Neovim's grid cache. UPD_CLEAR is required to
		-- remove old pixels before Neovim repaints text; :redraw! alone leaves
		-- the TUI cache believing unchanged cells are already on screen.
		vim.cmd("mode")
		visible = placements()
	end
	painted = #visible > 0
	painted_windows = {}
	for _, placement in ipairs(visible) do
		painted_windows[placement.win] = true
		send(placement)
	end
end

schedule = function()
	dirty = true
	if queued or painting then
		return
	end
	queued = true
	vim.defer_fn(function()
		queued = false
		if not dirty then
			return
		end
		dirty = false
		painting = true
		local ok, err = pcall(paint)
		painting = false
		if not ok then
			vim.notify("iron: SIXEL redraw failed: " .. tostring(err), vim.log.levels.WARN)
		end
	end, 10)
end

api.nvim_set_decoration_provider(ns, {
	on_win = function(_, win, bufnr)
		local floating = api.nvim_win_get_config(win).relative ~= ""
		if not painting and (states[bufnr] or painted_windows[win] or (painted and floating)) then
			dirty = true
		end
		return false
	end,
	on_end = function()
		if dirty and not painting then
			schedule()
		end
	end,
})

local function attach(bufnr)
	if attached[bufnr] then
		return
	end
	attached[bufnr] = true
	api.nvim_buf_attach(bufnr, false, {
		on_lines = function(_, _, _, first, old_last, new_last)
			local state = states[bufnr]
			if state then
				changed(state, first, math.max(old_last, new_last))
			end
		end,
		on_detach = function()
			attached[bufnr] = nil
			local state = states[bufnr]
			if state then
				states[bufnr] = nil
				state.active = false
				for _, item in pairs(state.order) do
					item.data = nil
				end
				state.order, state.by_mark = {}, {}
				schedule()
			end
		end,
	})
end

function M.new(config, bufnr)
	local state = {
		bufnr = bufnr,
		max_images = config.max_images,
		max_bytes = config.max_bytes,
		bytes = 0,
		count = 0,
		first = 1,
		last = 0,
		order = {},
		by_mark = {},
		active = true,
	}
	states[bufnr] = state
	attach(bufnr)

	local backend = {}

	function backend.receive(pending)
		if not state.active or not pending.cursor then
			return false
		end
		local row = pending.cursor[1]
		if row < 1 or row > api.nvim_buf_line_count(bufnr) then
			return false
		end
		local encoded = table.concat(pending.chunks)
		pending.chunks = nil
		local ok, data = pcall(vim.base64.decode, encoded)
		if not ok
			or #data < 10
			or data:sub(1, 8) ~= esc .. "P0;1;0q"
			or data:sub(-2) ~= esc .. "\\"
			or data:sub(9, -3):find("[%z\1-\31\127-\255]")
		then
			return false
		end

		local mark = api.nvim_buf_set_extmark(bufnr, ns, row - 1, 0, {
			right_gravity = false,
			invalidate = true,
			undo_restore = false,
		})
		state.last = state.last + 1
		local item = {
			mark = mark,
			data = data,
			bytes = #data,
			cols = pending.cols,
			rows = pending.rows,
			index = state.last,
		}
		state.order[state.last] = item
		state.by_mark[mark] = item
		state.bytes = state.bytes + item.bytes
		state.count = state.count + 1
		while state.count > state.max_images or state.bytes > state.max_bytes do
			local oldest = state.order[state.first]
			if oldest then
				release(state, oldest)
			else
				state.first = state.first + 1
			end
		end
		schedule()
		-- The OSC callback can run before libvterm commits the blank lines that
		-- reserve the image. Terminal-buffer updates do not reliably trigger a
		-- redraw, so retry briefly instead of waiting for cursor or mouse input.
		retry_reservation(state, item, reservation_retry_limit)
		return item.data ~= nil
	end

	local function clear()
		for _, item in pairs(state.order) do
			item.data = nil
		end
		state.order, state.by_mark = {}, {}
		state.bytes, state.count = 0, 0
		state.first, state.last = 1, 0
		if api.nvim_buf_is_valid(bufnr) then
			api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
		end
		schedule()
	end

	function backend.clear()
		if state.active then
			clear()
		end
	end

	function backend.detach()
		if not state.active then
			return
		end
		state.active = false
		if states[bufnr] == state then
			states[bufnr] = nil
		end
		clear()
	end

	return backend
end

return M
