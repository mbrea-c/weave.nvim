-- Run from weave.nvim: nvim --headless -u NONE -i NONE -l bench/review_capture.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.opt.runtimepath:prepend(vim.env.FIBROUS_PATH or "../fibrous.nvim")
local Review = require("weave.review")
local uv = vim.uv
local root = vim.fn.tempname()
local tracked = tonumber(arg[1]) or 20000
local untracked = tonumber(arg[2]) or 5000
local function git(...)
  local args = { "git", "-C", root .. "/src" }
  vim.list_extend(args, { ... })
  local r = vim.system(args):wait()
  assert(r.code == 0, r.stderr)
end
local function populate(dir, count, size, generation)
  local body = string.rep("x", size)
  for i = 1, count do
    local folder = root .. "/" .. dir .. "/" .. math.floor((i - 1) / 100)
    if i % 100 == 1 then vim.fn.mkdir(folder, "p") end
    vim.fn.writefile({ generation .. " " .. i, body }, folder .. "/file" .. i)
  end
end

local emit
local entry = { session = { get_store = function(self) return self end,
  permissions = function() return { project_root = function() return root end } end,
  subscribe_events = function(_, cb) emit = cb; return function() end end } }
local function measure(label, request)
  collectgarbage()
  local rss = uv.resident_set_memory()
  local peak = rss
  local start = uv.hrtime()
  local last, longest = start, 0
  local function sample()
    local now = uv.hrtime()
    longest = math.max(longest, (now - last) / 1e6)
    last, peak = now, math.max(peak, uv.resident_set_memory())
  end
  local timer = uv.new_timer()
  timer:start(0, 5, vim.schedule_wrap(sample))
  request()
  local submitted = (uv.hrtime() - start) / 1e6
  local state = Review.for_session(entry)
  Review.await(state)
  sample()
  timer:stop()
  timer:close()
  print(("%s: request %.1f ms, elapsed %.0f ms, max heartbeat gap %.1f ms, untracked %d bytes, peak RSS +%.1f MiB")
    :format(label, submitted, (last - start) / 1e6, longest, state.journal.scan.untracked_bytes, (peak - rss) / 2^20))
end

local ok, err = xpcall(function()
  populate("src", tracked, 80, "tracked")
  git("init", "-q")
  git("add", ".")
  git("-c", "user.name=Review", "-c", "user.email=review@example.com", "commit", "-qm", "baseline")
  populate("data", untracked, 48 * 1024, "before")
  print(("%d tracked files, %d untracked files (%.0f MiB of untracked text)"):format(tracked, untracked, untracked * 48 / 1024))
  measure("session start", function() Review.watch(entry) end)
  populate("data", untracked, 48 * 1024, "after")
  measure("turn boundary", function() emit({ kind = "turn_finished" }) end)
end, debug.traceback)
Review.forget(entry)
vim.fn.delete(root, "rf")
assert(ok, err)
