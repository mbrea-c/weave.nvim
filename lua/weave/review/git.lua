-- All Git reads are local. Paths and refs are argv values, including for
-- linked worktrees where .git is a file.
local Workspace = require("weave.review.workspace")
local M = {}

local function git(dir, ...)
  local cmd = { "git", "-C", dir }
  vim.list_extend(cmd, {...})
  local result = vim.system(cmd):wait()
  if result.code == 0 then return result.stdout end
  return nil, vim.trim(result.stderr or "")
end

local function rev(dir, ref)
  local id = git(dir, "rev-parse", "--verify", "--end-of-options", ref .. "^{commit}")
  return id and vim.trim(id)
end

local function default_ref(dir)
  if rev(dir, "@{upstream}") then return "@{upstream}" end
  local branch = git(dir, "symbolic-ref", "--short", "-q", "HEAD")
  if not branch then return nil end
  branch = vim.trim(branch)
  local log = git(dir, "reflog", "show", "--format=%gs", "refs/heads/" .. branch) or ""
  local from = vim.trim(log):match("branch: Created from ([^\n]+)$")
  if from and from ~= "HEAD" and rev(dir, from) then return from end
  -- A typical switch -c records the previous branch in the HEAD reflog.
  local head = git(dir, "reflog", "show", "--format=%H%x09%gs", "HEAD") or ""
  local born = git(dir, "reflog", "show", "--format=%H", "refs/heads/" .. branch) or ""
  local initial = vim.trim(born):match("(%x+)$")
  local candidate
  for line in head:gmatch("[^\n]+") do
    local hash, parent, child = line:match("^(%x+)\tcheckout: moving from (.+) to (.+)$")
    if hash == initial and child == branch and parent ~= child then
      if candidate and candidate ~= parent then return nil end
      candidate = parent
    end
  end
  if candidate and rev(dir, "refs/heads/" .. candidate) then return candidate end
end

function M.discover(root)
  if vim.fn.executable("git") == 0 then return {} end
  local dirs = {}
  local enclosing = git(root, "rev-parse", "--show-toplevel")
  if enclosing then dirs[root] = true end
  for path, kind in vim.fs.dir(root, { depth = math.huge, skip = function(p)
    return vim.fs.basename(p) ~= ".git"
  end }) do
    if vim.fs.basename(path) == ".git" and (kind == "directory" or kind == "file") then
      dirs[vim.fs.dirname(vim.fs.joinpath(root, path))] = true
    end
  end
  local sorted = vim.tbl_keys(dirs)
  table.sort(sorted)
  return sorted
end

-- Overlay Git's base for tracked paths. Process nested worktrees separately
-- and skip gitlink objects (the nested files have their own baselines).
function M.overlay(s, current, bases, git_paths)
  local repos, dirs = {}, M.discover(s.root)
  local roots, owners = {}, {}
  for _, dir in ipairs(dirs) do roots[dir] = true end
  local function owner(dir)
    if roots[dir] then return dir end
    if not owners[dir] then owners[dir] = owner(vim.fs.dirname(dir)) end
    return owners[dir]
  end
  for _, dir in ipairs(dirs) do
    local name = vim.fs.relpath(s.root, dir) or "."
    if name == "" then name = "." end
    local ref = s.refs[name] or default_ref(dir)
    local id = ref and ref ~= ":checkpoint" and rev(dir, ref)
    if s.refs[name] and ref ~= ":checkpoint" and not id then error("Unknown Git base for " .. name .. ": " .. ref) end
    local repo = { name = name, ref = ref, id = id }
    repos[#repos + 1] = repo
    if id then
      local function relative(path) return name == "." and path or name .. "/" .. path end
      local changed = assert(git(dir, "diff", "--relative", "--no-ext-diff", "--no-renames", "--name-only", "-z", id, "--", "."))
      local wanted = {}
      for path in changed:gmatch("[^%z]+") do wanted[relative(path)] = true end
      for path, value in pairs(current) do
        if value ~= s.baseline[path] then wanted[path] = true end
      end
      local tree = assert(git(dir, "ls-tree", "-rlz", id, "--", "."))
      local blobs, paths, bytes = {}, {}, 0
      for entry in tree:gmatch("[^%z]+") do
        local mode, oid, size, path = entry:match("^(%d+) blob (%x+) +(%d+)\t(.*)$")
        path = path and relative(path)
        if path and wanted[path] and (mode == "100644" or mode == "100755")
          and owner(vim.fs.dirname(vim.fs.joinpath(s.root, path))) == dir and tonumber(size) <= Workspace.file_limit then
          blobs[#blobs + 1], paths[#paths + 1] = oid, path
          bytes = bytes + tonumber(size)
        end
      end
      if #blobs > 0 then
        assert(bytes <= Workspace.total_limit, "Git comparison exceeds the text checkpoint budget for " .. name)
        local batch = vim.system({ "git", "-C", dir, "cat-file", "--batch" },
          { stdin = table.concat(blobs, "\n") .. "\n" }):wait()
        assert(batch.code == 0, batch.stderr)
        local offset = 1
        for _, path in ipairs(paths) do
          local last = assert(batch.stdout:find("\n", offset, true))
          local size = assert(tonumber(batch.stdout:sub(offset, last - 1):match(" blob (%d+)$")))
          local blob = batch.stdout:sub(last + 1, last + size)
          offset = last + size + 2
          if not blob:find("\0", 1, true) then
            bases[path], git_paths[path] = blob, true
            if current[path] == nil then current[path] = Workspace.read(vim.fs.joinpath(s.root, path)) end
          end
        end
      end
      -- Index additions since the base, including additions committed since it.
      local added = assert(git(dir, "diff", "--relative", "--no-renames", "--diff-filter=A", "--name-only", "-z", id, "--", "."))
      for path in added:gmatch("[^%z]+") do
        local key = relative(path)
        if current[key] ~= nil and owner(vim.fs.dirname(vim.fs.joinpath(s.root, key))) == dir then
          bases[key], git_paths[key] = nil, true
        end
      end
    end
  end
  return repos
end

return M
