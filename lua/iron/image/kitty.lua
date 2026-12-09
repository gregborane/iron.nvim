local M = {}

local esc = string.char(27)
local png_signature = "\137PNG\r\n\26\n"
local batch_size = 16
local max_png_dimension = 100000
local max_png_pixels = 100000000

local function png_header(chunk)
	local ok, header = pcall(vim.base64.decode, chunk:sub(1, 32))
	if
		not ok
		or #header < 24
		or header:sub(1, 8) ~= png_signature
		or header:sub(9, 12) ~= "\0\0\0\13"
		or header:sub(13, 16) ~= "IHDR"
	then
		return false
	end
	local a, b, c, d = header:byte(17, 20)
	local width = ((a * 256 + b) * 256 + c) * 256 + d
	a, b, c, d = header:byte(21, 24)
	local height = ((a * 256 + b) * 256 + c) * 256 + d
	return width > 0
		and height > 0
		and width <= max_png_dimension
		and height <= max_png_dimension
		and width * height <= max_png_pixels
end

local function resolve_writer()
	local ui_send = vim.api.nvim_ui_send
	local write = type(ui_send) == "function" and ui_send or function(sequence)
		vim.api.nvim_chan_send(vim.v.stderr, sequence)
	end
	local tmux = (vim.env.TMUX and vim.env.TMUX ~= "") or (vim.env.TERM or ""):match("^tmux") ~= nil

	return function(body)
		local sequence = esc .. "_G" .. body .. esc .. "\\"
		if tmux then
			sequence = esc .. "Ptmux;" .. sequence:gsub(esc, esc .. esc) .. esc .. "\\"
		end
		return sequence
	end, write
end

function M.new(config)
	local frame, write = resolve_writer()
	local ids = {}
	local first, last = 1, 0
	local active = true

	local function send(body)
		write(frame(body))
	end

	local function delete(id)
		send(("a=d,d=I,i=%d,q=2"):format(id))
	end

	local backend = {}

	function backend.receive(pending)
		if not active or not png_header(pending.chunks[1]) then
			return false
		end

		local output = {}
		for index, data in ipairs(pending.chunks) do
			local command = index == 1 and ("a=t,f=100,t=d,i=%d,q=2,"):format(pending.id) or ""
			local more = index < #pending.chunks and 1 or 0
			output[#output + 1] = frame(command .. ("m=%d;%s"):format(more, data))
			if #output == batch_size then
				write(table.concat(output))
				output = {}
			end
		end
		output[#output + 1] = frame(
			("a=p,U=1,i=%d,c=%d,r=%d,C=1,q=2"):format(pending.id, pending.cols, pending.rows)
		)
		if #output > 0 then
			write(table.concat(output))
		end

		last = last + 1
		ids[last] = pending.id
		if last - first + 1 > config.max_images then
			delete(ids[first])
			ids[first] = nil
			first = first + 1
		end
		return true
	end

	function backend.detach()
		if not active then
			return
		end
		active = false
		for index = first, last do
			local id = ids[index]
			if id then
				pcall(delete, id)
			end
		end
		ids = {}
	end

	return backend
end

return M
