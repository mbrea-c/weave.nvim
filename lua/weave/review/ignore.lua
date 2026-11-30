-- Compile workspace-relative gitignore patterns once per shared journal.
local M = {}
-- A leading ] is a class member, and [:digit:] has its own closing ].
local function class_end(pattern, i)
  local pos = i + 1
  if pattern:sub(pos, pos):match("[!%^]") then pos = pos + 1 end
  if pattern:sub(pos, pos) == "]" then pos = pos + 1 end
  while pos <= #pattern do
    local c = pattern:sub(pos, pos)
    if c == "]" then return pos end
    if c == "\\" then pos = pos + 1
    elseif pattern:sub(pos, pos + 1) == "[:" then
      local close = pattern:find(":]", pos + 2, true)
      if close then pos = close + 1 end
    end
    pos = pos + 1
  end
end

local function regex(pattern)
  local out, i = {}, 1
  local function literal(c) return (c:byte() >= 128 or c:match("[%w_]")) and c or "\\" .. c end
  while i <= #pattern do
    local c = pattern:sub(i, i)
    if c == "\\" and i < #pattern then
      i = i + 1
      out[#out + 1] = literal(pattern:sub(i, i))
    elseif c == "*" then
      local last = pattern:find("[^*]", i) or (#pattern + 1)
      local component = i == 1 or pattern:sub(i - 1, i - 1) == "/"
      if last - i >= 2 and component and pattern:sub(last, last) == "/" then
        out[#out + 1], last = "([^/]+/)*", last + 1
      elseif last - i >= 2 and component and last > #pattern then
        out[#out + 1] = ".*"
      else
        out[#out + 1] = "[^/]*"
      end
      i = last - 1
    elseif c == "?" then
      out[#out + 1] = "[^/]"
    elseif c == "[" then
      local close = class_end(pattern, i)
      if close then
        out[#out + 1] = "(/)@!" .. pattern:sub(i, close):gsub("^%[!", "[^")
        i = close
      else
        out[#out + 1] = literal(c)
      end
    else
      out[#out + 1] = literal(c)
    end
    i = i + 1
  end
  return vim.regex([[\v\C^]] .. table.concat(out) .. "$")
end

local function applies(root, match)
  if match == "*" then return true end
  assert(type(match) == "table" and type(match.root_contains) == "string",
    "review.ignore match must be '*' or { root_contains = 'filename glob' }")
  local pat = match.root_contains
  assert(not pat:find("/", 1, true), "review.ignore root_contains matches a filename in the workspace root")
  if not pat:find("[*?%[\\]") then
    local st = vim.uv.fs_stat(vim.fs.joinpath(root, pat))
    return st and st.type == "file"
  end
  local re = regex(pat)
  for name, kind in vim.fs.dir(root) do
    if kind == "file" and re:match_str(name) then return true end
  end
end

-- Compile one ignore file. Callers supply paths relative to its directory.
function M.compile(lines)
  local patterns = {}
  for _, line in ipairs(lines) do
    local pat = line
    while pat:sub(-1) == " " and pat:sub(-2) ~= "\\ " do pat = pat:sub(1, -2) end
    if pat ~= "" and pat:sub(1, 1) ~= "#" then
      local omit = pat:sub(1, 1) ~= "!"
      if not omit then pat = pat:sub(2) end
      local directory = pat:sub(-1) == "/"
      if directory then pat = pat:sub(1, -2) end
      local anchored = pat:find("/", 1, true) ~= nil
      if pat:sub(1, 1) == "/" then pat = pat:sub(2) end
      if pat ~= "" then
        patterns[#patterns + 1] = { re = regex(pat), anchored = anchored, directory = directory, omit = omit }
      end
    end
  end
  return patterns
end

-- nil means this file has no opinion. A negation explicitly includes the path.
function M.match(patterns, path, directory)
  local name = path:match("[^/]+$")
  for i = #patterns, 1, -1 do
    local p = patterns[i]
    if (directory or not p.directory) and p.re:match_str(p.anchored and path or name) then return p.omit end
  end
end

function M.new(root, rules)
  local raw, dirs = {}, { ["."] = false }
  for _, rule in ipairs(rules or {}) do
    if applies(root, rule.match) then
      for _, line in ipairs(rule.patterns) do
        assert(not line:find("[\r\n]"), "review.ignore expects one gitignore pattern per string")
        raw[#raw + 1] = line
      end
    end
  end
  local patterns = M.compile(raw)
  local function ignores(path, directory)
    if #patterns == 0 then return false end
    if directory and dirs[path] ~= nil then return dirs[path] end
    local parent = path:match("^(.*)/[^/]+$")
    local omit = parent and ignores(parent, true) or false
    if not omit then omit = M.match(patterns, path, directory) or false end
    if directory then dirs[path] = omit end
    return omit
  end
  return { patterns = raw, ignores = ignores }
end

return M
