-- A directory inherits .gitignore files down to the next reachable repository.
-- Scans cache directory decisions. Live edits start a fresh walk so a saved
-- rule takes effect before Weave reads the buffer or a tool's preimage.
local Async = require("weave.review.async")
local Ignore = require("weave.review.ignore")
local M = {}

local function sync_fs(op, ...) return vim.uv[op](...) end

local function stamp(st)
  return st and table.concat({ st.dev, st.ino, st.size, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec }, "/")
end

local function matches(scope, abs, directory)
  if scope.blocked then return true end
  local rules = scope.rules
  while rules do
    local decision = Ignore.match(rules.patterns, abs:sub(rules.first), directory)
    if decision ~= nil then return decision end
    rules = rules.parent
  end
  return false
end

function M.new(root)
  local parsed, indexes = {}, {}
  local function load_rules(dir, fs)
    local path = vim.fs.joinpath(dir, ".gitignore")
    local st = fs("fs_lstat", path)
    if not st or st.type ~= "file" then parsed[dir] = nil; return end
    local key = stamp(st)
    if parsed[dir] and parsed[dir].stamp == key then return parsed[dir].patterns end
    local fd = fs("fs_open", path, "r", 0)
    if not fd then return end
    local data, err = fs("fs_read", fd, st.size, 0)
    fs("fs_close", fd)
    assert(data, err)
    local lines = vim.split(data:gsub("^\239\187\191", ""):gsub("\r\n", "\n"), "\n", { plain = true })
    local patterns = Ignore.compile(lines)
    parsed[dir] = { stamp = key, patterns = patterns }
    return patterns
  end

  -- Only a matching live path needs an index lookup. Remember the result until
  -- the index changes, including in a linked worktree with its own index.
  local function tracked(repo, abs)
    if not repo or vim.fn.executable("git") == 0 then return false end
    local cache = indexes[repo]
    if not cache then
      local result = vim.system({ "git", "-C", repo, "rev-parse", "--path-format=absolute", "--git-path", "index" }):wait()
      if result.code ~= 0 then return false end
      cache = { path = result.stdout:gsub("\n$", "") }
      indexes[repo] = cache
    end
    local path = vim.fs.relpath(repo, abs)
    local key = stamp(vim.uv.fs_stat(cache.path))
    if cache.files and key == cache.stamp and cache.files[path] ~= nil then return cache.files[path] end
    local needed = { [path] = true }
    if not cache.files or cache.stamp ~= key then
      cache.files, cache.stamp = {}, key
      -- At startup or after staging, query the open buffers together. A large
      -- index should be opened once even with many ignored buffers on screen.
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" then
          local name = vim.api.nvim_buf_get_name(buf)
          local relative = name ~= "" and vim.fs.relpath(repo, name)
          if relative and relative ~= "." and vim.fn.isdirectory(name) == 0 then needed[relative] = true end
        end
      end
    end
    local cmd = { "git", "--literal-pathspecs", "-C", repo, "ls-files", "-z", "--" }
    local args, size = {}, 0
    local function query()
      local result = vim.system(vim.list_extend(vim.list_slice(cmd), args)):wait()
      if result.code == 0 then
        for _, name in ipairs(args) do cache.files[name] = false end
        for name in result.stdout:gmatch("[^%z]+") do
          if needed[name] then cache.files[name] = true end
        end
      end
      args, size = {}, 0
    end
    for name in pairs(needed) do
      if size + #name > 32768 and #args > 0 then query() end
      args[#args + 1], size = name, size + #name + 1
    end
    query()
    return cache.files[path]
  end

  local function view(background)
    local fs = background and Async.fs or sync_fs
    local scopes, base = {}, nil
    local function scope(dir, marker, has_rules)
      if scopes[dir] then return scopes[dir] end
      base = base or vim.fs.root(root, ".git") or root
      local parent_dir = vim.fs.dirname(dir)
      local parent = dir ~= base and parent_dir ~= dir and scope(parent_dir) or {}
      local current = { repo = parent.repo, rules = parent.rules }
      if dir ~= base and matches(parent, dir, true) then
        current.blocked = true
      else
        if marker == nil then
          local st = fs("fs_lstat", vim.fs.joinpath(dir, ".git"))
          marker = st and (st.type == "file" or st.type == "directory")
        end
        if marker then current.repo, current.rules = dir, nil end
        local patterns = has_rules ~= false and load_rules(dir, fs)
        if patterns and #patterns > 0 then
          current.rules = { parent = current.rules, first = #dir + (dir:sub(-1) == "/" and 1 or 2), patterns = patterns }
        end
      end
      scopes[dir] = current
      return current
    end
    local function ignored(path, directory)
      if path == "." or path == "" or ("/" .. path .. "/"):find("/.git/", 1, true) then return true end
      local abs = vim.fs.joinpath(root, path)
      local parent = scope(vim.fs.dirname(abs))
      return matches(parent, abs, directory), parent.repo
    end
    local function ignored_file(path)
      local omit, repo = ignored(path)
      return omit and not tracked(repo, vim.fs.joinpath(root, path))
    end
    return { enter = scope, ignored = ignored, ignored_file = ignored_file }
  end
  return { view = view }
end

return M
