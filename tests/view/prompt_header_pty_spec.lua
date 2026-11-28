local termdraw = require("fibrous.bench.termdraw")

describe("the draft header in a real terminal", function()
  it("keeps the status still while the ripple moves, and shows who has focus", function()
    local fibrous = vim.fn.fnamemodify(debug.getinfo(termdraw.drive, "S").source:sub(2), ":p:h:h:h:h")
    local path = vim.fn.tempname()
    termdraw.drive({
      rtp = { fibrous, vim.fn.getcwd() }, cols = 100, rows = 30,
      init = ([[
        vim.o.termguicolors = true
        require("weave").setup({})
        local store = require("weave.session_store"):new()
        local panel = require("weave.view.panel").open({
          store = store, prefs = require("weave.view.prefs"):new(), width = 77, sidebar_width = 18,
        })
        panel.focus_prompt()
        local input = vim.api.nvim_get_current_win()
        vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(input), 0, -1, false, { "draft" })
        local function capture(label)
          vim.cmd.redraw()
          for row, line in ipairs(vim.api.nvim_buf_get_lines(panel.bufnr, 0, -1, false)) do
            local byte = line:find(label, 1, true)
            if byte then
              local pos = vim.fn.screenpos(panel.winid, row, byte)
              local y, x = pos.row, pos.col
              local function cells(start, count)
                local chars = {}
                for col = start, start + count - 1 do chars[#chars + 1] = vim.fn.screenstring(y, col) end
                return table.concat(chars)
              end
              local sample = {
                label = cells(x, #label), ripple = cells(x - 6, 5), pos = { y, x },
                label_hl = vim.fn.screenattr(y, x), ripple_hl = vim.fn.screenattr(y, x - 4),
                draft_hl = vim.fn.screenattr(y + 2, x),
              }
              vim.fn.writefile({ vim.json.encode(sample) }, %q, "a")
              return
            end
          end
        end
        _G.capture = capture
        _G.blur = function() vim.api.nvim_set_current_win(panel.transcript.winid) end
        _G.generate = function() store:set_status("generating") end
        _G.focus = panel.focus_prompt
        _G.approval = function()
          store:enqueue_permission({ request = { toolCall = { toolCallId = "a" }, options = {} }, respond = function() end })
        end
      ]]):format(path),
      steps = {
        { lua = "capture('Waiting'); blur()", wait_ms = 140 },
        { lua = "capture('Waiting'); generate()", wait_ms = 140 },
        { lua = "capture('Generating'); focus()", wait_ms = 250 },
        { lua = "capture('Generating'); approval()", wait_ms = 140 },
        { lua = "capture('Needs approval')", wait_ms = 250 },
        { lua = "capture('Needs approval')", wait_ms = 120 },
      },
    })
    local samples = vim.tbl_map(vim.json.decode, vim.fn.readfile(path))
    vim.fn.delete(path)
    assert.equal(6, #samples)
    for i, label in ipairs({ "Waiting", "Waiting", "Generating", "Generating", "Needs approval", "Needs approval" }) do
      assert.equal(label, samples[i].label)
      assert.same(samples[1].pos, samples[i].pos)
      assert.equal(samples[i].label_hl, samples[i].ripple_hl)
    end
    assert.is_true(samples[1].label_hl ~= samples[2].label_hl)
    assert.is_true(samples[1].draft_hl ~= samples[2].draft_hl)
    assert.equal(samples[1].ripple, samples[2].ripple)
    assert.equal(samples[3].label_hl, samples[4].label_hl)
    assert.equal(samples[2].draft_hl, samples[3].draft_hl)
    assert.equal(samples[1].draft_hl, samples[4].draft_hl)
    assert.is_true(samples[3].ripple ~= samples[4].ripple)
    assert.same(samples[5], samples[6])
  end)
end)
