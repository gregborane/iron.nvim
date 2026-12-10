-- Inline image sessions for terminal REPLs. Graphics bypass the embedded
-- terminal; the selected backend owns terminal resources and placement state.
local M = {}
local transport = require("iron.image.transport")

local sessions = {}
local next_namespace = 128
local group = vim.api.nvim_create_augroup("IronImages", { clear = false })

local function integer(value, default, minimum, maximum, name)
	value = value == nil and default or value
	if type(value) ~= "number" or value % 1 ~= 0 or value < minimum or value > maximum then
		error(("iron: image.%s must be an integer from %d to %d"):format(name, minimum, maximum))
	end
	return value
end

local function config(settings)
	settings = type(settings) == "table" and settings or {}
	local protocol = settings.protocol or "kitty"
	if protocol ~= "kitty" and protocol ~= "sixel" then
		error("iron: image.protocol must be kitty or sixel")
	end
	if protocol == "sixel" and type(vim.api.nvim_ui_send) ~= "function" then
		error("iron: SIXEL requires Neovim 0.12+ (nvim_ui_send) for ordered terminal redraws")
	end
	return {
		protocol = protocol,
		cell_width = integer(settings.cell_width, 8, 1, 64, "cell_width"),
		cell_height = integer(settings.cell_height, 16, 1, 64, "cell_height"),
		max_images = integer(settings.max_images, 100, 1, 1000, "max_images"),
		-- Only SIXEL retains encoded payloads. The option is accepted for both
		-- backends so changing protocols does not require changing configuration.
		max_bytes = integer(settings.max_bytes, 64 * 1024 * 1024, 1, 256 * 1024 * 1024, "max_bytes"),
	}
end

local function command_kind(command)
	if type(command) ~= "table" or type(command[1]) ~= "string" then
		error("iron: image-enabled REPL command must be an argument list")
	end
	local name = vim.fn.fnamemodify(command[1], ":t"):lower():gsub("%.exe$", "")
	local ipython = name:match("^ipython[%d.]*$") ~= nil
	local python = name:match("^python[%d.]*$") ~= nil
	local jupyter = name == "jupyter-console" or (name == "jupyter" and command[2] == "console")
	if not ipython and not python and not jupyter then
		error("iron: image rendering requires a python, ipython, or jupyter-console executable")
	end
	if python then
		for index = 2, #command do
			local arg = command[index]
			if arg == "-m" then
				ipython = command[index + 1] == "IPython"
				jupyter = command[index + 1] == "jupyter_console"
					or (command[index + 1] == "jupyter" and command[index + 2] == "console")
				break
			end
			if arg == "-I" or arg == "-E" then
				error("iron: image rendering requires Python to read PYTHONPATH (remove -I/-E)")
			end
		end
	end
	return python, ipython, jupyter
end

local function namespace()
	local used = {}
	for _, session in pairs(sessions) do
		used[session.namespace] = true
	end
	for offset = 0, 127 do
		local candidate = 128 + ((next_namespace - 128 + offset) % 128)
		if not used[candidate] then
			next_namespace = 128 + ((candidate - 127) % 128)
			return candidate
		end
	end
	error("iron: too many image-enabled REPLs")
end

local function prepend_path(env, name, path, separator)
	local previous = env[name] or vim.env[name] or ""
	env[name] = path .. (previous ~= "" and separator .. previous or "")
end

local function configure_command(command, ipython, jupyter)
	local cmd = vim.list_extend({}, command)
	if ipython then
		table.insert(cmd, "--ext=image")
	end
	if not jupyter then
		return cmd
	end

	-- CLI values override config files. Keep frontend options ahead of the
	-- kernel separator and kernel extension options after it.
	local index = #cmd + 1
	local existing = false
	for i, arg in ipairs(cmd) do
		if arg == "--" and index == #cmd + 1 then
			index = i
		end
		existing = existing or arg == "--existing" or arg:match("^%-%-existing=") ~= nil
	end
	local has_separator = index <= #cmd
	table.insert(cmd, index, '--ZMQTerminalInteractiveShell.mime_preference=["image/png"]')
	table.insert(cmd, index, "--ZMQTerminalInteractiveShell.image_handler=callable")
	if not existing then
		if not has_separator then
			table.insert(cmd, "--")
		end
		table.insert(cmd, "--IPKernelApp.extensions=image")
	end
	return cmd
end

function M.clear(bufnr)
	local session = sessions[bufnr]
	-- Kitty images are managed by the terminal and do not need IronClear.
	-- Only SIXEL exposes a clear operation for its retained placements.
	if not session or not session.backend.clear then
		return
	end
	transport.cancel(session)
	session.backend.clear()
end

function M.detach(bufnr)
	local session = sessions[bufnr]
	if not session then
		return
	end
	sessions[bufnr] = nil
	transport.cancel(session)
	session.backend.detach()
	vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
end

-- Called before termopen so no startup output can race the TermRequest handler.
function M.prepare(ft, command, opts, bufnr, settings)
	if ft ~= "python" then
		error("iron: image rendering currently supports Python REPLs")
	end
	if vim.fn.has("nvim-0.11") == 0 then
		error("iron: inline images require Neovim 0.11+")
	end
	if not vim.o.termguicolors then
		error("iron: inline images require termguicolors")
	end

	local python, ipython, jupyter = command_kind(command)
	local image_config = config(settings)
	local paths = vim.api.nvim_get_runtime_file("python/image/__init__.py", false)
	if #paths == 0 then
		error("iron: bundled Python image module not found")
	end
	local env = vim.tbl_extend("force", {}, opts.env or {})
	local separator = package.config:sub(1, 1) == "\\" and ";" or ":"
	local module_dir = vim.fn.fnamemodify(paths[1], ":h:h")
	prepend_path(env, "PYTHONPATH", module_dir, separator)
	if jupyter then
		prepend_path(env, "JUPYTER_CONFIG_PATH", module_dir .. "/image/jupyter", separator)
		env.MPLBACKEND = "module://matplotlib_inline.backend_inline"
	else
		env.MPLBACKEND = "module://image.backend"
	end
	local cmd = configure_command(command, ipython, jupyter)
	if python and not ipython and not jupyter then
		local startup = module_dir .. "/image/startup.py"
		local previous = env.PYTHONSTARTUP or vim.env.PYTHONSTARTUP
		if previous ~= startup then
			env.IRON_IMAGE_PYTHONSTARTUP = previous
		end
		env.PYTHONSTARTUP = startup
	end
	-- Plotly reads this lazily; explicit user choices remain available.
	env.PLOTLY_RENDERER = env.PLOTLY_RENDERER or vim.env.PLOTLY_RENDERER or "browser"
	env.IRON_IMAGE_PROTOCOL = image_config.protocol
	env.IRON_IMAGE_CELL_WIDTH = tostring(image_config.cell_width)
	env.IRON_IMAGE_CELL_HEIGHT = tostring(image_config.cell_height)
	env.PYTHON_BASIC_REPL = env.PYTHON_BASIC_REPL or "1"

	if not vim.api.nvim_buf_is_valid(bufnr) then
		error("iron: image REPL buffer is invalid")
	end
	M.detach(bufnr)
	local session = { namespace = namespace(), last_id = 0 }
	session.backend = image_config.protocol == "kitty"
		and require("iron.image.kitty").new(image_config)
		or require("iron.image.sixel").new(image_config, bufnr)
	sessions[bufnr] = session

	vim.api.nvim_create_autocmd("TermRequest", {
		group = group,
		buffer = bufnr,
		callback = function(args)
			local sequence = args.data and args.data.sequence or ""
			if sequence:sub(1, #transport.prefix) ~= transport.prefix then
				return
			end
			local ok, err = pcall(transport.receive, session, sequence, args.data.cursor)
			if not ok then
				vim.notify("iron: image rendering failed: " .. tostring(err), vim.log.levels.WARN)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = group,
		buffer = bufnr,
		once = true,
		callback = function()
			M.detach(bufnr)
		end,
	})
	env.IRON_IMAGE_NAMESPACE = tostring(session.namespace)
	opts.env = env
	return cmd
end

vim.api.nvim_create_autocmd("VimLeavePre", {
	group = group,
	callback = function()
		local bufnr = next(sessions)
		while bufnr do
			M.detach(bufnr)
			bufnr = next(sessions)
		end
	end,
})

return M
