local M = {}

local esc = string.char(27)
local prefix = esc .. "]51;iron-image;"
local chunk_size = 4096
local max_chunks = 4096 -- 16 MiB base64, or 12 MiB of binary data.
local transfer_timeout = 10000

M.prefix = prefix

local function valid_base64_chunk(chunk, more)
	if #chunk == 0 or #chunk > chunk_size or #chunk % 4 ~= 0 then
		return false
	end
	if more == 1 then
		return #chunk == chunk_size and not chunk:find("=", 1, true)
	end
	local padding = chunk:match("=*$")
	if #padding > 2 then
		return false
	end
	local body_length = #chunk - #padding
	return body_length == #chunk or not chunk:sub(1, body_length):find("=", 1, true)
end

local function reject(session)
	session.pending = nil
end

function M.receive(session, sequence, cursor)
	if not session.active then
		return
	end
	if sequence:sub(1, #prefix) ~= prefix then
		return
	end
	if sequence:sub(-1) == "\7" then
		sequence = sequence:sub(1, -2)
	elseif sequence:sub(-2) == esc .. "\\" then
		sequence = sequence:sub(1, -3)
	end

	local id, cols, rows, part, more, chunk = sequence
		:sub(#prefix + 1)
		:match("^(%d+);(%d+);(%d+);(%d+);([01]);([A-Za-z0-9+/=]+)$")
	if not id then
		return
	end
	id, cols, rows = tonumber(id), tonumber(cols), tonumber(rows)
	part, more = tonumber(part), tonumber(more)
	local base = session.namespace * 65536
	if
		id <= base
		or id >= base + 65536
		or cols < 1
		or cols > 256
		or rows < 1
		or rows > 64
		or part >= max_chunks
		or not valid_base64_chunk(chunk, more)
	then
		reject(session)
		return
	end

	if part == 0 then
		if id <= session.last_id then
			return
		end
		if session.pending and session.pending.id == id then
			reject(session)
			return
		end
		session.transfer_generation = (session.transfer_generation or 0) + 1
		local generation = session.transfer_generation
		local pending = {
			id = id,
			cols = cols,
			rows = rows,
			chunks = {},
			cursor = cursor,
			generation = generation,
		}
		session.pending = pending
		vim.defer_fn(function()
			if session.active and session.pending and session.pending.generation == generation then
				session.pending = nil
			end
		end, transfer_timeout)
	end

	local pending = session.pending
	if
		not pending
		or pending.id ~= id
		or pending.cols ~= cols
		or pending.rows ~= rows
		or part ~= #pending.chunks
	then
		reject(session)
		return
	end
	pending.chunks[part + 1] = chunk
	if more == 1 then
		return
	end

	session.pending = nil
	if session.backend.receive(pending) then
		session.last_id = id
	end
end

return M
