-- A five-cell ripple beside the prompt status. Two spring-coupled heights
-- per terminal cell select a surface glyph from the shared octant table.

local ui = require("fibrous.inline.components")
local Theme = require("weave.view.theme")

local uv = vim.uv or vim.loop

local M = {}

local octant = require("weave.view.octant")

local TOP = 3 -- highest surface row index (0 = bottom … 3 = top), 4 rows
local REST_S = 1 -- baseline surface: the SECOND row from the bottom
local GAIN = 1.2 -- displacement → surface-row scaling

-- Glyph tables live in the shared octant module; re-exported so the water API
-- (and its spec) stay put. A cell's bitmap is `dot(sl) + dot(sr) * 16` (left
-- column bits 1,2,4,8 TOP→bottom, right column those << 4); the surface is a
-- single dot per column — nothing filled below, exactly like the old wave.

--- @param bitmap integer 0-255
--- @param set? "octant"|"braille"
--- @return string
M.glyph = octant.glyph

--- Left-column bit for the surface dot at height `s` (0 = bottom … 3 = top). A
--- cell is `dot(sl) + dot(sr) * 16` (the right column is the left shifted up 4).
--- @param s integer 0..3
--- @return integer
M.dot = octant.dot

-- ── The sim ──────────────────────────────────────────────────────────────────

local K = 0.008 -- restoring spring toward rest (gentle: ripples travel first)
local C = 0.22 -- neighbour coupling (wave speed; < 0.5 keeps explicit Euler stable)
local DRAG = 0.985 -- velocity damping (energy bleed → settles)

--- A fresh height field of `2*width` sub-columns, all at rest.
--- @param width integer cells
--- @return { h: number[], v: number[], width: integer }
function M.new(width)
  local h, v = {}, {}
  for i = 1, 2 * width do
    h[i], v[i] = 0, 0
  end
  return { h = h, v = v, width = width }
end

--- Drop a raindrop-style dent at sub-column `subcol` (a small gaussian dip that
--- springs back up), which then propagates outward.
--- @param st table sim state
--- @param subcol integer 1-based sub-column
--- @param amount? number dip depth (default 1.5)
function M.disturb(st, subcol, amount)
  amount = amount or 1.5
  local h, n = st.h, #st.h
  local sigma = 1.5
  for d = -3, 3 do
    local i = subcol + d
    if i >= 1 and i <= n then
      h[i] = h[i] - amount * math.exp(-(d * d) / (2 * sigma * sigma))
    end
  end
  return st
end

--- Advance the field one tick (symplectic Euler): each column feels a spring
--- toward rest plus coupling to its neighbours, velocity is damped, then heights
--- integrate. Reflective (Neumann) ends: the edge's missing neighbour mirrors
--- it, so waves bounce back instead of leaking.
--- @param st table sim state
function M.step(st)
  local h, v, n = st.h, st.v, #st.h
  for i = 1, n do
    local left = h[i - 1] or h[1]
    local right = h[i + 1] or h[n]
    local a = C * (left + right - 2 * h[i]) - K * h[i]
    v[i] = (v[i] + a) * DRAG
  end
  for i = 1, n do
    h[i] = h[i] + v[i]
  end
  return st
end

--- Total energy (kinetic + spring potential); ~0 when settled.
--- @param st table sim state
--- @return number
function M.energy(st)
  local e = 0
  for i = 1, #st.h do
    e = e + st.v[i] * st.v[i] + K * st.h[i] * st.h[i]
  end
  return e
end

--- Quantise each sub-column's displacement to a surface row 0..TOP, baseline at
--- REST_S (the 2nd row from the bottom).
--- @param st table sim state
--- @return integer[]
function M.levels(st)
  local out = {}
  for i = 1, #st.h do
    local s = math.floor(REST_S + st.h[i] * GAIN + 0.5)
    out[i] = math.max(0, math.min(TOP, s))
  end
  return out
end

-- ── Render ───────────────────────────────────────────────────────────────────

--- Draw one surface dot per sub-column, two sub-columns per cell.
function M.frame(levels, set)
  local cells = {}
  for i = 1, #levels, 2 do
    cells[#cells + 1] = M.glyph(M.dot(levels[i]) + M.dot(levels[i + 1]) * 16, set)
  end
  return table.concat(cells)
end

local WIDTH = 5
local STILL = { 0, 1, 1, 2, 2, 1, 1, 0, 0, 0 }

--- Five cells of water. The status text and preset live in the stationary
--- sibling label so neither their color nor their position depends on a frame.
function M.Water(ctx, props)
  local st = ctx.use_ref()
  local tick = ctx.use_state(0)
  tick.get()
  local status = props.status or "idle"
  local active = status ~= "idle" and status ~= "awaiting"
  local fps = props.fps or 8

  local function stop()
    local timer = st.timer
    st.timer = nil
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
  local function start()
    if st.timer then return end
    st.sim = st.sim or M.new(WIDTH)
    local timer = uv.new_timer()
    st.timer = timer
    local period = math.max(1, math.floor(1000 / fps))
    timer:start(0, period, vim.schedule_wrap(function()
      if st.timer ~= timer then return end
      st.frame = (st.frame or 0) + 1
      if active then
        if st.frame % 3 == 1 then
          local left = st.frame % 6 == 1
          M.disturb(st.sim, left and 3 or 8, left and 1.3 or -1.3)
        end
        st.tail = 4
      else
        st.tail = st.tail - 1
      end
      M.step(st.sim)
      M.step(st.sim)
      if not active and st.tail <= 0 then
        st.sim = nil
        stop()
      end
      tick.set(st.frame)
    end))
  end
  ctx.use_effect(function()
    if active or (status == "idle" and (st.tail or 0) > 0) then
      start()
    else
      st.sim, st.tail = nil, 0
    end
    return stop
  end, { active, status == "awaiting", fps })

  local hl = props.hl or Theme.PROMPT_ACTIVITY_HL
  local levels = status ~= "awaiting" and st.sim and M.levels(st.sim) or STILL
  return { comp = ui.label, props = {
    width = WIDTH, align_self = "start",
    text = M.frame(levels, props.set), style = { text_hl = hl },
    role = status ~= "awaiting" and "button" or nil,
    on_press = status ~= "awaiting" and function(x)
      st.sim = st.sim or M.new(WIDTH)
      M.disturb(st.sim, 2 * (x or 2) + 1, 1.6)
      st.tail = 6
      start()
    end or nil,
  } }
end

return M
