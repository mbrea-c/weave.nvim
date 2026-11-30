-- All Git reads are local. Paths and refs are argv values, including for
-- linked worktrees where .git is a file.
local Workspace = require("weave.review.workspace")
local Async = require("weave.review.async")
local M = {}

local function invoke(dir, args, pathspecs)
  local cmd = { "git", "-C", dir }
  if not pathspecs then cmd[#cmd + 1] = "--literal-pathspecs" end
  vim.list_extend(cmd, args)
  local result = Async.system(cmd)
  if result.code == 0 then return result.stdout end
  return nil, vim.trim(result.stderr or "")
end

local function git(dir, ...) return invoke(dir, { ... }) end

local function list_paths(dir, excludes, ...)
  local args = { ... }
  vim.list_extend(args, { "--", "." })
  vim.list_extend(args, excludes[dir] or {})
  return invoke(dir, args, true)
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

function M.discover(root, ignore, gitignore)
  if vim.fn.executable("git") == 0 then return {}, {}, {} end
  local dirs, omitted, outside = {}, {}, {}
  local enclosing = git(root, "rev-parse", "--show-toplevel")
  if enclosing then dirs[root] = true end
  local pending = { "" }
  while #pending > 0 do
    local prefix = table.remove(pending)
    local dir = prefix == "" and root or vim.fs.joinpath(root, prefix)
    local handle = Async.fs("fs_scandir", dir)
    local children, marker, has_rules = {}, false, false
    while handle do
      Async.slice()
      local name, kind = vim.uv.fs_scandir_next(handle)
      if not name then break end
      if name == ".git" then
        marker = kind == "directory" or kind == "file"
      elseif name == ".gitignore" and kind == "file" then
        has_rules = true
      elseif kind == "directory" then
        children[#children + 1] = prefix == "" and name or prefix .. "/" .. name
      end
    end
    gitignore.enter(dir, marker, has_rules)
    if marker then dirs[dir] = true end
    for _, path in ipairs(children) do
      Async.slice()
      if ignore.ignores(path, true) then
        omitted[#omitted + 1] = path
      else
        -- Gitignored directories can contain indexed files. Only configured
        -- review exclusions belong in Git's index and diff pathspecs.
        local skip, repo = gitignore.ignored(path, true)
        if not skip then pending[#pending + 1] = path
        elseif not repo then outside[#outside + 1] = path end
      end
    end
  end
  local sorted = vim.tbl_keys(dirs)
  table.sort(sorted)
  local excludes, sizes = {}, {}
  for _, path in ipairs(omitted) do
    Async.slice()
    local abs = vim.fs.joinpath(root, path)
    local parent = vim.fs.dirname(abs)
    while parent do
      if dirs[parent] then
        local spec = ":(exclude,literal)" .. vim.fs.relpath(parent, abs)
        local size = (sizes[parent] or 0) + #spec + 1
        -- Keep argv bounded on workspaces with thousands of excluded directories.
        -- The matcher still checks every returned index/diff entry.
        if size <= 32768 then
          excludes[parent] = excludes[parent] or {}
          table.insert(excludes[parent], spec)
          sizes[parent] = size
        end
      end
      if parent == root then break end
      parent = vim.fs.dirname(parent)
    end
  end
  return sorted, excludes, outside
end

local function repo_name(root, dir)
  return dir == root and "." or vim.fs.relpath(root, dir)
end

local function relative(name, path)
  return name == "." and path or name .. "/" .. path
end

-- The index supplies the immutable version for clean working-tree files,
-- including staged edits. Only unstaged or conflicted files need disk reads.
function M.index(root, dirs, excludes, ignore, previous, recent)
  local files, heads, racy = {}, {}, {}
  for _, dir in ipairs(dirs) do
    local name = repo_name(root, dir)
    heads[name] = rev(dir, "HEAD") or false
    local dirty = {}
    local changed = assert(list_paths(dir, excludes, "diff-files", "--relative", "--name-only", "-z"))
    for path in changed:gmatch("[^%z]+") do Async.slice(); dirty[path] = true end
    local index = assert(list_paths(dir, excludes, "ls-files", "-v", "--stage", "-z"))
    for entry in index:gmatch("[^%z]+") do
      Async.slice()
      local flag, mode, oid, stage, path = entry:match("^(.) (%d+) (%x+) (%d)\t(.*)$")
      local key = relative(name, path)
      if not ignore.ignores(key) then
        if flag == "S" or flag == "s" or mode ~= "100644" and mode ~= "100755" then files[key] = false
        elseif stage ~= "0" or dirty[path] then files[key] = true
        else
          local old = previous[key]
          files[key] = type(old) == "table" and old.dir == dir and old.oid == oid and old or { dir = dir, oid = oid }
        end
      end
    end
    local index_path = git(dir, "rev-parse", "--path-format=absolute", "--git-path", "index")
    local st = index_path and Async.fs("fs_stat", vim.trim(index_path))
    racy[dir] = st and recent(st)
  end
  return files, heads, racy
end

-- Group object reads by repository and bound each process's output. Large
-- reviews can span many batches without imposing a total workspace limit.
function M.prefetch(objects)
  local groups = {}
  for _, object in ipairs(objects) do
    if type(object) == "table" and object.oid and object.content == nil then
      local group = groups[object.dir] or {}
      local refs = group[object.oid] or {}
      refs[#refs + 1] = object
      group[object.oid], groups[object.dir] = refs, group
    end
  end
  for dir, group in pairs(groups) do
    local function batch(mode, ids)
      local result = Async.system({ "git", "-C", dir, "cat-file", mode },
        { stdin = table.concat(ids, "\n") .. "\n" })
      if result.code == 0 then return result.stdout end
    end
    local function put(oid, value)
      for _, object in ipairs(group[oid]) do object.content = value end
    end
    local ids, bytes = {}, 0
    local function flush()
      if #ids == 0 then return end
      local data, pos = batch("--batch", ids), 1
      if not data then
        for _, oid in ipairs(ids) do put(oid, Workspace.unavailable) end
        ids, bytes = {}, 0
        return
      end
      for _, oid in ipairs(ids) do
        local last = assert(data:find("\n", pos, true))
        local size = tonumber(data:sub(pos, last - 1):match(" blob (%d+)$"))
        pos = last + 1
        if size then
          local content = data:sub(pos, pos + size - 1)
          put(oid, not content:find("\0", 1, true) and content or false)
          pos = pos + size + 1
        else
          put(oid, Workspace.unavailable)
        end
      end
      ids, bytes = {}, 0
    end
    local metadata = batch("--batch-check", vim.tbl_keys(group))
    if not metadata then
      for oid in pairs(group) do put(oid, Workspace.unavailable) end
    end
    for line in (metadata or ""):gmatch("[^\n]+") do
      local oid, size = line:match("^(%x+) blob (%d+)$")
      if not size then put(line:match("^(%x+)"), Workspace.unavailable)
      elseif tonumber(size) > Workspace.file_limit then put(oid, false)
      else
        if bytes + tonumber(size) > 4 * 1024 * 1024 then flush() end
        ids[#ids + 1], bytes = oid, bytes + tonumber(size)
      end
    end
    flush()
  end
end

function M.blob(object)
  M.prefetch({ object })
  return object.content
end

-- Page reachable commits without checking out a branch. Decorations identify
-- branch and tag tips. An explicit ref can also select an unreachable commit.
function M.commits(dir, skip, query)
  local args = { "log", "--all", "--date-order", "--max-count=41", "--skip=" .. skip,
    "--format=%H%x09%h%x09%D%x09%s" }
  if query and query ~= "" then
    local id = rev(dir, query)
    if id then
      args = { "log", "-1", "--format=%H%x09%h%x09%D%x09%s", id }
    else
      args[#args + 1] = "--fixed-strings"
      args[#args + 1] = "--regexp-ignore-case"
      args[#args + 1] = "--grep=" .. query
    end
  end
  args[#args + 1] = "--"
  local log = assert(git(dir, unpack(args)))
  local rows = {}
  for line in log:gmatch("[^\n]+") do
    local id, short, refs, subject = line:match("^(%x+)\t(%x+)\t([^\t]*)\t(.*)$")
    if id then rows[#rows + 1] = { id = id, label = short .. " " .. subject .. (refs ~= "" and " (" .. refs .. ")" or "") } end
  end
  local more = #rows > 40
  if more then table.remove(rows) end
  return rows, more
end

function M.overlay(s, scan, current, bases, git_paths)
  local repos = {}
  local roots = {}
  for _, dir in ipairs(scan.dirs) do roots[dir] = true end
  local function owner(path)
    local dir = vim.fs.dirname(vim.fs.joinpath(s.root, path))
    while dir and not roots[dir] and dir ~= s.root do dir = vim.fs.dirname(dir) end
    return dir
  end
  for _, dir in ipairs(scan.dirs) do
    local name = repo_name(s.root, dir)
    local ref = s.refs[name] or (s.session_base and ":checkpoint") or default_ref(dir)
    if ref == ":default" then ref = default_ref(dir) end
    local id = ref and ref ~= ":checkpoint" and rev(dir, ref)
    if s.refs[name] and ref and ref ~= ":checkpoint" and not id then error("Unknown Git base for " .. name .. ": " .. ref) end
    repos[#repos + 1] = { name = name, dir = dir, ref = ref, id = id }
    if id then
      local wanted, additions = {}, {}
      local delta = assert(list_paths(dir, scan.excludes, "diff", "--relative", "--no-ext-diff", "--no-renames",
        "--name-status", "-z", id))
      for status, path in delta:gmatch("([^%z]+)%z([^%z]+)%z") do
        local key = relative(name, path)
        Async.slice()
        if not s.journal.ignore.ignores(key) and owner(key) == dir then
          wanted[key] = true
          if status == "A" then additions[key] = true end
        end
      end
      for _, paths in ipairs({ current, bases, scan.buffers }) do
        for key in pairs(paths) do if owner(key) == dir then wanted[key] = true end end
      end
      local keys = vim.tbl_keys(wanted)
      for i = 1, #keys, 128 do
        local args = { "ls-tree", "-z", id, "--" }
        for j = i, math.min(i + 127, #keys) do
          local key = keys[j]
          args[#args + 1] = name == "." and key or key:sub(#name + 2)
        end
        local tree = assert(git(dir, unpack(args)))
        for item in tree:gmatch("[^%z]+") do
          local mode, oid, path = item:match("^(%d+) blob (%x+)\t(.*)$")
          if mode == "100644" or mode == "100755" then
            local key = relative(name, path)
            bases[key], git_paths[key] = { dir = dir, oid = oid }, true
            current[key] = scan.files[key]
          end
        end
      end
      for key in pairs(additions) do
        bases[key], git_paths[key], current[key] = nil, true, scan.files[key]
      end
    end
  end
  return repos
end

return M
