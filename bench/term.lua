-- Measure the prompt ripple on a real terminal, including its own timer and
-- Fibrous redraws. The full-panel benchmark also measures it while streaming.
local root = vim.fn.getcwd()
local fibrous = vim.env.FIBROUS_PATH or (root .. "/../fibrous.nvim")
vim.opt.runtimepath:prepend(fibrous)

local cols = tonumber(vim.env.BENCH_COLS) or 80
local rows = tonumber(vim.env.BENCH_ROWS) or 24
local frames = tonumber(vim.env.BENCH_FRAMES) or 60
local duration = math.max(125, frames * 125) -- 8 frames per second
local result = require("fibrous.bench.termdraw").drive({
  rtp = { root, fibrous }, cols = cols, rows = rows,
  init = [[
    local mount = require("fibrous.inline.mount")
    local water = require("weave.view.water")
    mount.floating(function(ctx)
      local status = ctx.use_state("idle")
      _G.set_status = status.set
      return { comp = water.Water, props = { status = status.get() } }
    end, {}, { width = 5, height = 1 })
  ]],
  steps = {
    { label = "Waiting", wait_ms = 1000 },
    { label = "Thinking", lua = "set_status('thinking')", wait_ms = duration },
    { label = "Needs approval", lua = "set_status('awaiting')", wait_ms = 1000 },
    { label = "Approval settled", wait_ms = 1000 },
  },
})
for _, step in ipairs(result.steps) do
  io.write(("%-18s %7d bytes  %4d writes\n"):format(step.label, step.bytes, step.writes))
end
