-- Scan jobs yield for subprocesses, filesystem I/O and long Lua loops.
-- The synchronous review API uses the same queue as editor commands.
local M = {}
local jobs = setmetatable({}, { __mode = "k" })

function M.run(fn, done)
  local co = coroutine.create(fn)
  jobs[co] = vim.uv.hrtime()
  local function resume(...)
    local ok, value = coroutine.resume(co, ...)
    if not ok or coroutine.status(co) == "dead" then
      jobs[co] = nil
      if not ok then value = debug.traceback(co, tostring(value)) end
      done(ok, value)
    else
      local subscribed, err = pcall(value, function(...)
        local args = vim.F.pack_len(...)
        vim.schedule(function()
          jobs[co] = vim.uv.hrtime()
          resume(vim.F.unpack_len(args))
        end)
      end)
      if not subscribed then
        jobs[co] = nil
        done(false, debug.traceback(co, tostring(err)))
      end
    end
  end
  resume()
end

function M.wait(subscribe)
  if jobs[coroutine.running()] then return coroutine.yield(subscribe) end
  local result
  subscribe(function(...) result = vim.F.pack_len(...) end)
  while not result do
    local _, reason = vim.wait(10000, function() return result ~= nil end, 5)
    if reason == -2 then error("Interrupted while waiting for workspace capture") end
  end
  return vim.F.unpack_len(result)
end

function M.slice()
  local since = jobs[coroutine.running()]
  if since and vim.uv.hrtime() - since > 3000000 then
    -- A scheduled callback can run in the same event drain. Yield through a
    -- timer so input and other ready handles get a poll between slices.
    M.wait(function(next_step) vim.defer_fn(next_step, 1) end)
  end
end

function M.system(cmd, opts)
  if not jobs[coroutine.running()] then return vim.system(cmd, opts):wait() end
  return M.wait(function(done)
    local ok, err = pcall(vim.system, cmd, opts, done)
    if not ok then done({ code = -1, stderr = tostring(err) }) end
  end)
end

function M.fs(op, ...)
  local args = vim.F.pack_len(...)
  if not jobs[coroutine.running()] then return vim.uv[op](vim.F.unpack_len(args)) end
  local err, result = M.wait(function(done)
    args.n = args.n + 1
    args[args.n] = done
    local req, message = vim.uv[op](vim.F.unpack_len(args))
    if not req then done(message) end
  end)
  return result, err
end

function M.action(fn)
  return function(...)
    local args = vim.F.pack_len(...)
    M.run(function() return fn(vim.F.unpack_len(args)) end, function(ok, err)
      if not ok then vim.notify("weave: " .. tostring(err), vim.log.levels.ERROR) end
    end)
  end
end

return M
