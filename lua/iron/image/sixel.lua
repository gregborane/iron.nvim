-- SIXEL payloads are retained at buffer anchors and repainted when visible.
local M = {}

local api = vim.api
local esc = string.char(27)
local ns = api.nvim_create_namespace("IronSixel")
local states, attached = {}, {}
local queued, painting, dirty, painted = false, false, false, false
local painted_windows = {}
local retries = 0
local schedule
local tmux = (vim.env.TMUX and vim.env.TMUX ~= "") or (vim.env.TERM or ""):match("^tmux") ~= nil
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
	while state.first <= state.last and not state.order[state.first] do
		state.first = state.first + 1
	end
end

local function reservation_valid(state, row, item)
	local lines = api.nvim_buf_get_lines(state.bufnr, row, row + item.rows, false)
	if #lines ~= item.rows then
		return false
	end
	for _, line in ipairs(lines) do
		if line:find("%S") then
			return false
		end
	end
	return true
end

local function valid_sixel(data, max_width, max_height)
	local _, pos, width, height = data:find('^' .. esc .. 'P0;1;0q"1;1;(%d+);(%d+)')
	width, height = tonumber(width), tonumber(height)
	if not width or width < 1 or height < 1
		or width > max_width or height > max_height or width * height > 16000000
		or data:sub(-2) ~= esc .. "\\"
	then
		return false
	end
	pos = pos + 1
	local column, row, last = 0, 0, #data - 2
	while pos <= last do
		local byte = data:byte(pos)
		if byte >= 63 and byte <= 126 then
			column, pos = column + 1, pos + 1
		elseif byte == 33 then
			local first, finish, count = data:find("!(%d+)[?-~]", pos)
			if first ~= pos then
				return false
			end
			column, pos = column + tonumber(count), finish + 1
		elseif byte == 35 then
			local first, finish = data:find("#%d+[%d;]*", pos)
			if first ~= pos then
				return false
			end
			pos = finish + 1
		elseif byte == 36 then
			column, pos = 0, pos + 1
		elseif byte == 45 then
			column, row, pos = 0, row + 6, pos + 1
			if row >= height then
				return false
			end
		else
			return false
		end
		if column > width then
			return false
		end
	end
	return true
end

local function validate_changes(state)
	state.validation_queued = false
	if states[state.bufnr] ~= state or not api.nvim_buf_is_valid(state.bufnr) then
		return
	end
	local changed_first, changed_last = state.changed_first, state.changed_last
	state.changed_first, state.changed_last = nil, nil
	local first = math.max(0, changed_first - 63)
	local last = math.min(api.nvim_buf_line_count(state.bufnr) - 1, changed_last + 63)
	if last < first then
		return
	end
	local marks = api.nvim_buf_get_extmarks(
		state.bufnr, ns, { first, 0 }, { last, -1 }, { details = true }
	)
	for _, mark in ipairs(marks) do
		local item = state.by_mark[mark[1]]
		if item and item.data and (mark[4].invalid
			or (item.reserved and mark[2] < changed_last and mark[2] + item.rows > changed_first
				and not reservation_valid(state, mark[2], item)))
		then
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

local function placements()
	local result, pending, image_windows, float_windows = {}, false, {}, {}
	if vim.fn.pumvisible() == 1 then
		return result, pending
	end
	for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
		if api.nvim_win_get_config(win).relative == "" then
			local state = states[api.nvim_win_get_buf(win)]
			if state and state.count > 0 then
				local info = vim.fn.getwininfo(win)[1]
				if info then
					image_windows[#image_windows + 1] = { win = win, state = state, info = info }
				end
			end
		else
			float_windows[#float_windows + 1] = win
		end
	end
	local floats = {}
	if #image_windows > 0 then
		for _, win in ipairs(float_windows) do
			local info = vim.fn.getwininfo(win)[1]
			if info then
				floats[#floats + 1] = {
					row = info.winrow, bottom = info.winrow + info.height - 1,
					col = info.wincol, right = info.wincol + info.width - 1,
				}
			end
		end
	end
	for _, window in ipairs(image_windows) do
		local win, state, info = window.win, window.state, window.info
		local marks = api.nvim_buf_get_extmarks(
			state.bufnr, ns, { info.topline - 1, 0 }, { info.botline - 1, -1 }, { details = true }
		)
		for _, mark in ipairs(marks) do
			local item = state.by_mark[mark[1]]
			if item and item.data then
				if mark[4].invalid then
					release(state, item)
				elseif not item.reserved and not reservation_valid(state, mark[2], item) then
					pending = true
				else
					item.reserved = true
					local first = vim.fn.screenpos(win, mark[2] + 1, 1)
					local last = vim.fn.screenpos(win, mark[2] + item.rows, 1)
					if first.row > 0 and last.row == first.row + item.rows - 1
						and first.col + item.cols <= info.wincol + info.width
						and last.row < info.winrow + info.height
					then
						local covered = false
						for _, float in ipairs(floats) do
							if first.row <= float.bottom and last.row >= float.row
								and first.col <= float.right and first.col + item.cols - 1 >= float.col
							then
								covered = true
								break
							end
						end
						if not covered then
							result[#result + 1] = { row = first.row, col = first.col, item = item, win = win }
						end
					end
				end
			end
		end
	end
	return result, pending
end

local function send(placement)
	local sequence = prefix .. (esc .. "[%d;%dH"):format(placement.row, placement.col)
		.. placement.item.data .. suffix
	if tmux then
		sequence = esc .. "Ptmux;" .. sequence:gsub(esc, esc .. esc) .. esc .. "\\"
	end
	api.nvim_ui_send(sequence)
end

local function paint()
	local visible, pending = placements()
	if painted or #visible > 0 then
		-- Raw SIXEL is outside Neovim's grid cache; UPD_CLEAR synchronizes it.
		vim.cmd("mode")
		visible, pending = placements()
	end
	painted = #visible > 0
	painted_windows = {}
	for _, placement in ipairs(visible) do
		painted_windows[placement.win] = true
		send(placement)
	end
	return pending
end

schedule = function(new_pending)
	dirty = true
	if new_pending then
		retries = 100
	end
	if queued or painting then
		return
	end
	queued = true
	vim.defer_fn(function()
		queued = false
		if not dirty then
			return
		end
		dirty, painting = false, true
		local ok, pending = pcall(paint)
		painting = false
		if not ok then
			vim.notify("iron: SIXEL redraw failed: " .. tostring(pending), vim.log.levels.WARN)
		elseif pending and retries > 0 then
			retries, dirty = retries - 1, true
		end
		if dirty then
			schedule()
		end
	end, 20)
end

api.nvim_set_decoration_provider(ns, {
	on_win = function(_, win, bufnr)
		local state = states[bufnr]
		if not painting and ((state and state.count > 0) or painted_windows[win]
			or (painted and api.nvim_win_get_config(win).relative ~= ""))
		then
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

local function clear(state)
	local populated = state.count > 0
	state.order, state.by_mark = {}, {}
	state.bytes, state.count, state.first, state.last = 0, 0, 1, 0
	if api.nvim_buf_is_valid(state.bufnr) then
		api.nvim_buf_clear_namespace(state.bufnr, ns, 0, -1)
	end
	if populated then
		schedule()
	end
end

local function attach(bufnr)
	if attached[bufnr] then
		return
	end
	attached[bufnr] = true
	api.nvim_buf_attach(bufnr, false, {
		on_lines = function(_, _, _, first, old_last, new_last)
			local state = states[bufnr]
			if state and state.count > 0 then
				changed(state, first, math.max(old_last, new_last))
			end
		end,
		on_detach = function()
			attached[bufnr] = nil
			local state = states[bufnr]
			if state then
				states[bufnr] = nil
				clear(state)
			end
		end,
	})
end

function M.new(config, bufnr)
	local previous = states[bufnr]
	if previous then
		states[bufnr] = nil
		clear(previous)
	end
	local state = {
		bufnr = bufnr,
		max_images = config.max_images,
		max_bytes = config.max_bytes,
		max_width = config.cell_width,
		max_height = config.cell_height,
		bytes = 0,
		count = 0,
		first = 1,
		last = 0,
		order = {},
		by_mark = {},
	}
	states[bufnr] = state
	attach(bufnr)

	local backend = {}
	function backend.receive(pending)
		if states[bufnr] ~= state or not pending.cursor then
			return false
		end
		local row = pending.cursor[1]
		if row < 1 then
			return false
		end
		row = math.min(row, api.nvim_buf_line_count(bufnr))
		local encoded = table.concat(pending.chunks)
		pending.chunks = nil
		if #encoded > 4 * math.ceil(state.max_bytes / 3) then
			return false
		end
		local ok, data = pcall(vim.base64.decode, encoded)
		if not ok or #data > state.max_bytes
			or not valid_sixel(data, pending.cols * state.max_width, pending.rows * state.max_height)
		then
			return false
		end
		while state.count >= state.max_images or state.bytes + #data > state.max_bytes do
			release(state, state.order[state.first])
		end
		local mark = api.nvim_buf_set_extmark(bufnr, ns, row - 1, 0, {
			right_gravity = false, invalidate = true, undo_restore = false,
		})
		state.last = state.last + 1
		local item = {
			mark = mark, data = data, bytes = #data,
			cols = pending.cols, rows = pending.rows, index = state.last,
		}
		state.order[state.last] = item
		state.by_mark[mark] = item
		state.bytes = state.bytes + item.bytes
		state.count = state.count + 1
		schedule(true)
		return true
	end

	function backend.clear()
		if states[bufnr] == state then
			clear(state)
		end
	end

	function backend.detach()
		if states[bufnr] ~= state then
			return
		end
		states[bufnr] = nil
		clear(state)
	end

	return backend
end

return M
