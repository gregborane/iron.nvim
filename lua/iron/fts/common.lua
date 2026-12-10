local is_windows = require("iron.util.os").is_windows
local open_code = "\27[200~"
local close_code = "\27[201~"
local cr = "\13"

local common = {}


---@param lines table
-- Removes empty lines. On unix this includes lines only with whitespaces.
local function remove_empty_lines(lines)
  local newlines = {}

  for _, line in ipairs(lines) do
    if line:find("[^ \t]") then
      newlines[#newlines + 1] = line
    end
  end

  return newlines
end


---@param s string
--- A helper function using in bracked_paste_python.
-- Checks in a string starts with any of the exceptions.
local python_close_indent_exceptions = {
  elif = true,
  ["else"] = true,
  except = true,
  finally = true,
  ["#"] = true,
}

local function keeps_indent_open(line)
  return python_close_indent_exceptions[line:match("^([^%s:]+)")] == true
end


common.format = function(repldef, lines)
  assert(type(lines) == "table", "Supplied lines is not a table")

  local new

  -- passing the command is for python. this will not affect bracketed_paste.
  if repldef.format then
    return repldef.format(lines, { command = repldef.command })
  elseif #lines == 1 then
    new = lines
  else
    new = {}
    if type(repldef.open) == "table" then
      vim.list_extend(new, repldef.open)
    elseif repldef.open ~= nil then
      new[1] = repldef.open
    end
    vim.list_extend(new, lines)
    if type(repldef.close) == "table" then
      vim.list_extend(new, repldef.close)
    elseif repldef.close ~= nil then
      new[#new + 1] = repldef.close
    end
  end

  if #new > 0 then
    if not is_windows() then
      new[#new] = new[#new] .. cr
    end
  end

  return new
end


common.bracketed_paste = function(lines)
  if #lines == 0 then
    return { cr }
  elseif #lines == 1 then
    return { lines[1] .. cr }
  else
    local new = { open_code .. lines[1] }
    for line = 2, #lines do
      new[line] = lines[line]
    end

    new[#new + 1] = close_code .. cr

    return new
  end
end


--- @param lines table  "each item of the table is a new line to send to the repl"
--- @return table  "returns the table of lines to be sent the the repl with
-- the return carriage added"
common.bracketed_paste_python = function(lines, extras)
  local result = {}

  local cmd = extras.command
  if type(cmd) == "function" then
    cmd = cmd({ current_buffer = vim.api.nvim_get_current_buf() })
  end

  local name = vim.fn.fnamemodify(cmd[1], ":t"):lower():gsub("%.exe$", "")
  local jupyter = name == "jupyter-console" or (name == "jupyter" and cmd[2] == "console")
  if name:match("^python[%d.]*$") then
    for index, arg in ipairs(cmd) do
      if arg == "-m" then
        jupyter = cmd[index + 1] == "jupyter_console"
          or (cmd[index + 1] == "jupyter" and cmd[index + 2] == "console")
        break
      end
    end
  end
  if jupyter then return common.bracketed_paste(lines) end

  local windows = is_windows()
  local ipython = false
  local ptpython = false

  for _, arg in ipairs(cmd) do
    ipython = ipython or arg:find("ipython", 1, true) ~= nil
    ptpython = ptpython or arg:find("ptpython", 1, true) ~= nil
  end
  ptpython = not ipython and ptpython
  local python = not ipython and not ptpython
  local close_indents = not windows or python

  lines = remove_empty_lines(lines)

  local indent_open = false
  for i, line in ipairs(lines) do
    if string.match(line, "^%s") ~= nil then
      indent_open = true
    end

    result[#result + 1] = line

    if close_indents then
      if i < #lines and indent_open and string.match(lines[i + 1], "^%s") == nil then
        if not keeps_indent_open(lines[i + 1]) then
          indent_open = false
          result[#result + 1] = cr
        end
      end
    end
  end

  local newline = windows and "\r\n" or cr
  if #result == 0 then  -- handle sending blank lines
    result[1] = cr
  elseif #result > 0 and result[#result]:sub(1, 1) == " " then
    -- Since the last line of code is indented, the Python REPL
    -- requires and extra newline in order to execute the code
    result[#result + 1] = newline
  else
    if not windows then
      result[#result + 1] = ""
    end
  end

  if ptpython then
    table.insert(result, 1, open_code)
    table.insert(result, close_code)
    table.insert(result, "\n")
  end

  return result
end


return common
