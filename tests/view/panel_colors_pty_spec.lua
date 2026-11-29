local termdraw = require("fibrous.bench.termdraw")

describe("panel colors in the TUI", function()
  it("paints the borderless sidebar from its first row to the footer", function()
    local root = vim.fn.getcwd()
    local result = vim.fn.tempname()
    termdraw.drive({
      cols = 100, rows = 32, rtp = { vim.env.FIBROUS_PATH or (root .. "/../fibrous.nvim"), root },
      init = ([[
        vim.o.termguicolors = true
        vim.api.nvim__inspect_cell(1, 0, 0)
        local panel = require("weave.view.panel").open({
          store = require("weave.session_store"):new(), prefs = require("weave.view.prefs"):new(),
          width = 70, sidebar_width = 24,
        })
        _G.capture = function()
          vim.cmd.redraw()
          local top = vim.api.nvim_win_get_position(panel.winid)
          local height = vim.api.nvim_win_get_height(panel.winid)
          local right = top[2] + vim.api.nvim_win_get_width(panel.winid) - 1
          local left = right - panel.sidebar_width + 1
          local sidebar = vim.api.nvim_get_hl(0, { name = "WeaveSidebarSurface", link = false }).bg
          local sample = { sidebar = sidebar,
            panel = vim.api.nvim_get_hl(0, { name = "WeavePanelSurface", link = false }).bg }
          for row = top[1], top[1] + height - 1 do
            local glyph, style = unpack(vim.api.nvim__inspect_cell(1, row, left))
            if glyph ~= " " or style.background ~= sidebar then sample.bad_edge = row; break end
          end
          -- The Session heading combines its own text color with the column fill.
          sample.heading = vim.api.nvim__inspect_cell(1, top[1], left + 1)[2].background
          sample.footer_padding = vim.api.nvim__inspect_cell(1, top[1] + height - 1, right)[2].background
          vim.fn.writefile({ vim.json.encode(sample) }, %q, "a")
        end
      ]]):format(result),
      steps = {
        { lua = "capture()", wait_ms = 100 },
        { lua = "vim.cmd.colorscheme('retrobox')", wait_ms = 100 },
        { lua = "capture()", wait_ms = 100 },
      },
    })
    local samples = vim.tbl_map(vim.json.decode, vim.fn.readfile(result))
    vim.fn.delete(result)
    assert.equal(2, #samples)
    for _, sample in ipairs(samples) do
      assert.is_not_nil(sample.sidebar)
      assert.is_true(sample.sidebar ~= sample.panel)
      assert.is_nil(sample.bad_edge)
      assert.equal(sample.sidebar, sample.heading)
      assert.equal(sample.sidebar, sample.footer_padding)
    end
  end)

  it("restores the visible user marker and bubble when switching themes from the transcript", function()
    local root = vim.fn.getcwd()
    local result = vim.fn.tempname()
    termdraw.drive({
      cols = 100, rows = 32, rtp = { vim.env.FIBROUS_PATH or (root .. "/../fibrous.nvim"), root },
      init = ([[
        vim.o.termguicolors = true
        vim.cmd.colorscheme("habamax")
        local store = require("weave.session_store"):new()
        store:append_entry({ kind = "user", text = "review the change" })
        local panel = require("weave.view.panel").open({ store = store, prefs = require("weave.view.prefs"):new() })
        vim.api.nvim_set_current_win(panel.transcript.winid)
        local highlight_at = dofile(%q)
        _G.capture = function()
          local bg = vim.api.nvim_get_hl(0, { name = "WeaveUserBubble", link = false }).bg
          local marker = highlight_at(panel.transcript.bufnr, "❯")
          vim.fn.writefile({ vim.json.encode({ bubble = bg, marker = marker.bg }) }, %q)
        end
      ]]):format(root .. "/tests/view/highlight_at.lua", result),
      steps = {
        { lua = "vim.cmd.colorscheme('retrobox')", wait_ms = 100 },
        { lua = "capture()", wait_ms = 100 },
      },
    })
    local colors = vim.json.decode(vim.fn.readfile(result)[1])
    vim.fn.delete(result)
    assert.is_not_nil(colors.bubble, "the global Normal foreground should supply the missing panel foreground")
    assert.equal(colors.bubble, colors.marker)
  end)
end)
