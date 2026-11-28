-- Whole-file checkpoint contents. A false entry is a file outside the text
-- budget or format; it remains distinguishable from a missing file.
local M = {}
M.file_limit = 1024 * 1024
M.total_limit = 32 * M.file_limit

local function read(path)
  local stat = vim.uv.fs_lstat(path)
  if not stat then return nil end
  if stat.type ~= "file" or stat.size > M.file_limit then return false end
  local fd = assert(vim.uv.fs_open(path, "r", 0))
  local data, err = vim.uv.fs_read(fd, stat.size + 1, 0)
  vim.uv.fs_close(fd)
  assert(data, err)
  assert(#data <= stat.size, "File grew during workspace capture: " .. path)
  if #data > M.file_limit or data:find("\0", 1, true) then return false end
  return data
end
M.read = read

function M.snapshot(root)
  local rg = require("weave.tools.search").rg_path()
  assert(rg, "Workspace checkpoints require ripgrep. Set tools.ripgrep_path or install rg.")
  local proc = vim.system({ rg, "--files", "--null", "--hidden", "--no-require-git",
    "--glob", "!.git", "--glob", "!**/.git/**" }, { cwd = root }):wait()
  assert(proc.code == 0 or proc.code == 1, proc.stderr)
  local files, bytes = {}, 0
  local function put(path, value)
    local old = files[path]
    bytes = bytes - (type(old) == "string" and #old or 0) + (type(value) == "string" and #value or 0)
    assert(bytes <= M.total_limit, "Workspace exceeds the 32 MiB text checkpoint budget.")
    files[path] = value
  end
  for name in proc.stdout:gmatch("[^%z]+") do put(name, read(vim.fs.joinpath(root, name))) end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and vim.bo[buf].modified then
      local abs = vim.api.nvim_buf_get_name(buf)
      local name = vim.fs.relpath(root, abs)
      if name and abs ~= "" and (files[name] ~= nil or not vim.uv.fs_lstat(abs)) then
        if vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) > M.file_limit then
          put(name, false)
        else
          local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
          local sep = vim.bo[buf].fileformat == "dos" and "\r\n" or "\n"
          local binary = false
          for _, line in ipairs(lines) do if line:find("\n", 1, true) then binary = true; break end end
          if binary then put(name, false)
          else put(name, table.concat(lines, sep) .. (vim.bo[buf].endofline and sep or "")) end
        end
      end
    end
  end
  return files
end

return M
