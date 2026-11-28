-- Clean tracked files carry immutable Git object IDs. Other disk files carry
-- a stat signature so an unchanged file need not be opened again.
local M = { file_limit = 1024 * 1024 }
local initial_untracked_budget = 256 * 1024
M.unavailable = {}

function M.read(path)
  local stat = vim.uv.fs_lstat(path)
  if not stat then return nil end
  if stat.type ~= "file" or stat.size > M.file_limit then return false end
  local fd, err = vim.uv.fs_open(path, "r", 0)
  if not fd then
    if not vim.uv.fs_lstat(path) then return nil end
    error(err)
  end
  local data, read_err = vim.uv.fs_read(fd, M.file_limit + 1, 0)
  vim.uv.fs_close(fd)
  assert(data, read_err)
  if #data > M.file_limit or data:find("\0", 1, true) then return false end
  return data
end

function M.content(value)
  if type(value) ~= "table" or value == M.unavailable then return value end
  if value.content == nil then value.content = require("weave.review.git").blob(value) end
  return value.content
end

function M.buffer(buf)
  local n = vim.api.nvim_buf_line_count(buf)
  if vim.api.nvim_buf_get_offset(buf, n) > M.file_limit then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, line in ipairs(lines) do if line:find("\n", 1, true) then return false end end
  local sep = vim.bo[buf].fileformat == "dos" and "\r\n" or "\n"
  return table.concat(lines, sep) .. (vim.bo[buf].endofline and sep or "")
end

local function signature(stat)
  return table.concat({ stat.dev, stat.ino, stat.size, stat.mtime.sec, stat.mtime.nsec,
    stat.ctime.sec, stat.ctime.nsec }, "/")
end

function M.unchanged(abs, cached)
  local stat = vim.uv.fs_lstat(abs)
  return stat and cached and signature(stat) == cached.signature
end

function M.scan(root, previous)
  local Git = require("weave.review.git")
  local dirs = Git.discover(root)
  local tracked, heads = Git.index(root, dirs)
  local rg = assert(require("weave.tools.search").rg_path(), "Workspace checkpoints require ripgrep")
  local proc = vim.system({ rg, "--files", "--null", "--hidden", "--no-require-git",
    "--glob", "!.git", "--glob", "!**/.git/**" }, { cwd = root }):wait()
  assert(proc.code == 0 or proc.code == 1, proc.stderr)
  local files, disk, buffers = {}, {}, {}
  local remaining = initial_untracked_budget
  local function capture(path, tracked_file)
    local abs = vim.fs.joinpath(root, path)
    local stat = vim.uv.fs_lstat(abs)
    if not stat then return end
    if stat.type ~= "file" or stat.size > M.file_limit then files[path] = false; return end
    local stamp = signature(stat)
    local old = previous and previous[path]
    local value
    if old and old.signature == stamp and not (tracked_file and old.value == M.unavailable) then
      value = old.value
    elseif tracked_file or previous or stat.size <= remaining then
      value = M.read(abs)
      if not previous and not tracked_file then remaining = remaining - stat.size end
    else
      value = M.unavailable
    end
    disk[path] = { signature = stamp, value = value }
    files[path] = value
  end
  for path, object in pairs(tracked) do
    if type(object) == "table" then files[path] = object
    elseif object then capture(path, true)
    else files[path] = false end
  end
  for path in proc.stdout:gmatch("[^%z]+") do
    if tracked[path] == nil then capture(path, false) end
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and vim.bo[buf].modified then
      local abs = vim.api.nvim_buf_get_name(buf)
      local path = abs ~= "" and vim.fs.relpath(root, abs)
      if path and (files[path] ~= nil or not vim.uv.fs_lstat(abs)) then
        files[path], buffers[path] = M.buffer(buf), true
      end
    end
  end
  return { files = files, disk = disk, dirs = dirs, heads = heads, buffers = buffers }
end

return M
