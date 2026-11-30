-- Clean tracked files carry immutable Git object IDs. Other disk files carry
-- a stat signature so an unchanged file need not be opened again.
local M = { file_limit = 1024 * 1024 }
local Async = require("weave.review.async")
M.untracked_budget = 4 * 1024 * 1024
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

function M.buffers(root, ignore, cache)
  local buffers, retained = {}, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and vim.bo[buf].modified then
      local abs = vim.api.nvim_buf_get_name(buf)
      local path = abs ~= "" and vim.fs.relpath(root, abs)
      if path and not ignore.ignores(path) then
        local tick = vim.api.nvim_buf_get_changedtick(buf)
        local format, eol = vim.bo[buf].fileformat, vim.bo[buf].endofline
        local slot = cache[buf]
        if not slot or slot.tick ~= tick or slot.format ~= format or slot.eol ~= eol then
          slot = { tick = tick, format = format, eol = eol, text = M.buffer(buf) }
        end
        retained[buf], buffers[path] = slot, slot.text
      end
    end
  end
  return buffers, retained
end

local function files_under(root, ignore)
  local rg = assert(require("weave.tools.search").rg_path(), "Workspace checkpoints require ripgrep")
  local cmd = { rg, "--files", "--null", "--hidden", "--no-require-git", "--glob", "!.git", "--glob", "!**/.git/**" }
  local temp
  if #ignore.patterns > 0 then
    temp = vim.fn.tempname()
    assert(vim.fn.writefile(ignore.patterns, temp) == 0, "Cannot write review ignore patterns")
    vim.list_extend(cmd, { "--ignore-file", temp })
  end
  local ok, proc = pcall(Async.system, cmd, { cwd = root })
  if temp then vim.fn.delete(temp) end
  assert(ok, proc)
  assert(proc.code == 0 or proc.code == 1, proc.stderr)
  return proc.stdout
end

local function recent(stat, at)
  local function since(t)
    return t and (t.sec > at.sec or t.sec == at.sec and t.nsec >= at.nsec)
  end
  return since(stat.mtime) or since(stat.ctime)
end

function M.scan(root, old, req, ignore)
  local Git = require("weave.review.git")
  local dirs, excludes = Git.discover(root, ignore)
  local files, heads, racy_index = Git.index(root, dirs, excludes, ignore, old.files, function(st) return recent(st, req.at) end)
  local disk, buffers, bytes = {}, {}, 0
  local function defer(path, stat)
    files[path], disk[path] = old.files[path], old.disk[path]
    -- An existing file overwritten before the first observation has no preimage.
    if not old.initialized and stat and not recent({ mtime = stat.birthtime }, req.at) then
      files[path] = M.unavailable
    end
  end
  local function capture(path, tracked)
    local abs = root .. "/" .. path
    local st = Async.fs("fs_lstat", abs)
    if not st then files[path] = nil; return end
    if recent(st, req.at) then defer(path, st); return end
    if st.type ~= "file" or st.size > M.file_limit then files[path] = false; return end
    local stamp, cached = signature(st), old.disk[path]
    if cached and cached.signature == stamp and not (tracked and cached.value == M.unavailable) then
      disk[path], files[path] = cached, cached.value
      return
    end
    local value = M.unavailable
    if tracked or bytes + st.size <= M.untracked_budget then
      local fd, err = Async.fs("fs_open", abs, "r", 0)
      if not fd then
        if Async.fs("fs_lstat", abs) then error(err) end
        defer(path)
        return
      end
      local data, read_err = Async.fs("fs_read", fd, st.size, 0)
      Async.fs("fs_close", fd)
      assert(data, read_err)
      if not tracked then bytes = bytes + #data end
      local after = Async.fs("fs_lstat", abs)
      if not after or signature(after) ~= stamp then defer(path, st); return end
      value = not data:find("\0", 1, true) and data or false
    end
    disk[path], files[path] = { signature = stamp, value = value }, value
  end
  -- Keep the index until untracked discovery finishes, including tracked deletions.
  local listing = files_under(root, ignore)
  for path in listing:gmatch("[^%z]+") do
    Async.slice()
    if files[path] == nil and not ignore.ignores(path) then capture(path, false) end
  end
  for path, value in pairs(files) do
    Async.slice()
    if value == true then capture(path, true)
    elseif type(value) == "table" and value.oid and racy_index[value.dir] and value ~= old.files[path] then
      local st = Async.fs("fs_lstat", root .. "/" .. path)
      if not st or recent(st, req.at) then defer(path, st) end
    end
  end
  -- Missing paths have no stat. A later directory mutation can be a rename
  -- or unlink, so carry the old version forward until a subsequent scan.
  local parents = {}
  local function directory_changed(dir)
    if parents[dir] == nil then
      local st = Async.fs("fs_stat", dir)
      if st then parents[dir] = recent(st, req.at)
      elseif dir ~= root then parents[dir] = directory_changed(vim.fs.dirname(dir))
      else parents[dir] = true end
    end
    return parents[dir]
  end
  for path in pairs(old.files) do
    Async.slice()
    if files[path] == nil and directory_changed(vim.fs.dirname(root .. "/" .. path)) then defer(path) end
  end
  for path, value in pairs(req.buffers) do
    files[path], buffers[path] = value, true
  end
  return { files = files, disk = disk, buffers = buffers, dirs = dirs, excludes = excludes, heads = heads,
    untracked_bytes = bytes, initialized = true }
end

return M
