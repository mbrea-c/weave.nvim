-- Ripple physics, compact rendering, and interaction in the draft header.

local mount = require("fibrous.inline.mount")
local ui = require("fibrous.inline.components")
local water = require("weave.view.water")

describe("view.water glyphs", function()
  it("maps octant bitmaps to the shared block glyphs", function()
    assert.equal(" ", water.glyph(0))
    assert.equal("█", water.glyph(255))
    assert.equal("▄", water.glyph(204)) -- bottom two rows, both columns
    assert.equal("▐", water.glyph(240)) -- whole right column
    assert.equal("⣿", water.glyph(255, "braille"))
  end)

  it("dot(s) lights a SINGLE surface sub-row at height s (rows from the bottom)", function()
    -- surface line only, like the old wave — nothing is filled below it.
    assert.equal(8, water.dot(0)) -- bottom row
    assert.equal(4, water.dot(1)) -- second from the bottom (the rest baseline)
    assert.equal(2, water.dot(2))
    assert.equal(1, water.dot(3)) -- top row
    -- a cell is left dot + right dot (right = left << 4)
    assert.equal(68, water.dot(1) + water.dot(1) * 16) -- both columns at baseline
  end)
end)

describe("view.water sim", function()
  it("a disturbance decays and settles toward rest", function()
    local st = water.new(12) -- 24 sub-columns
    water.disturb(st, 12, 2.0)
    local e0 = water.energy(st)
    assert.is_true(e0 > 0)
    for _ = 1, 1000 do
      water.step(st)
    end
    assert.is_true(water.energy(st) < e0 * 0.01)
    for i = 1, #st.h do
      assert.is_true(math.abs(st.h[i]) < 0.1)
    end
  end)

  it("a disturbance propagates outward to far columns", function()
    local st = water.new(12)
    water.disturb(st, 12, 2.0)
    -- a column far from the centre starts undisturbed …
    assert.is_true(math.abs(st.h[20]) < 1e-9 and math.abs(st.v[20]) < 1e-9)
    for _ = 1, 40 do
      water.step(st)
    end
    -- … and the ripple has reached it
    assert.is_true(math.abs(st.h[20]) > 1e-6 or math.abs(st.v[20]) > 1e-6)
  end)

  it("stays bounded over many steps (stable integration)", function()
    local st = water.new(12)
    water.disturb(st, 12, 3.0)
    for _ = 1, 3000 do
      water.step(st)
    end
    for i = 1, #st.h do
      assert.is_true(math.abs(st.h[i]) < 100)
    end
  end)
end)

describe("view.water frame", function()
  it("draws both surface dots in each cell", function()
    local levels = { 0, 3, 2, 1 }
    assert.equal(water.glyph(water.dot(0) + water.dot(3) * 16)
      .. water.glyph(water.dot(2) + water.dot(1) * 16), water.frame(levels))
  end)
end)

describe("view.water component", function()
  local function line0(bufnr)
    return vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] or ""
  end

  it("keeps the ripple within five cells", function()
    local handle = mount.floating(function()
      return { comp = ui.col, props = {}, children = { { comp = water.Water, props = { status = "idle" } } } }
    end, {}, { width = 20, height = 3 })
    assert.equal(5, vim.fn.strwidth(vim.trim(line0(handle.bufnr))))
    handle.unmount()
  end)

  it("<CR> on the line drops a ripple where the cursor is (via on_press local x)", function()
    local handle = mount.floating(function()
      return { comp = ui.col, props = {}, children = { { comp = water.Water, props = { status = "idle" } } } }
    end, {}, { width = 20, height = 3 })
    local rest = line0(handle.bufnr) -- flat rest line

    vim.api.nvim_set_current_win(handle.winid)
    vim.api.nvim_win_set_cursor(handle.winid, { 1, 0 }) -- first ripple cell
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
    -- the sim animates on a timer; let a few frames elapse
    vim.wait(300, function()
      return line0(handle.bufnr) ~= rest
    end)
    assert.is_true(line0(handle.bufnr) ~= rest) -- the water moved

    handle.unmount()
  end)
end)
