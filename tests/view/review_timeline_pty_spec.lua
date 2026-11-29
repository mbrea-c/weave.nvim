local termdraw = require("fibrous.bench.termdraw")

describe("the review timeline in a terminal", function()
  it("opens on the applied point, browses across days and finds folded edits", function()
    local fibrous = vim.fn.fnamemodify(debug.getinfo(termdraw.drive, "S").source:sub(2), ":p:h:h:h:h")
    local root, samples = vim.fn.tempname(), vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    termdraw.drive({
      rtp = { fibrous, vim.fn.getcwd() }, cols = 80, rows = 24,
      init = ([[
        local root = %q
        local Review = require("weave.review")
        local state = Review.new(root)
        state.start.time = state.start.time - 86400
        for i = 1, 50 do
          state.journal.seq = state.journal.seq + 1
          table.insert(state.marks, { kind = "turn", label = "After turn " .. i,
            time = os.time(), seq = state.journal.seq })
        end
        for _, file in ipairs({ "alpha.lua", "needle.lua" }) do
          vim.fn.writefile({ "edit" }, root .. "/" .. file)
          Review.record(state, root .. "/" .. file, nil, { "edit" }, "you")
        end
        state.refs.example = "custom"
        local view = require("weave.view.review").open(state)
        _G.open = view.choose_point
        _G.sample = function()
          vim.cmd.redraw()
          local row = vim.fn.line(".")
          local pos = vim.fn.screenpos(0, row, 1)
          local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
          vim.fn.writefile({ vim.json.encode({ line = lines[row], visible = pos.row > 0,
            height = vim.api.nvim_win_get_height(0),
            edit_visible = table.concat(lines, "\n"):find("needle.lua", 1, true) ~= nil,
            in_list = vim.api.nvim_get_current_win() == view.list.winid,
            selected = state.selected.label, override = state.refs.example }) }, %q, "a")
        end
        open()
      ]]):format(root, samples),
      steps = vim.tbl_map(function(step) step.wait_ms = 160; return step end, {
        { lua = "sample()" }, { send = "k" }, { lua = "sample()" },
        { send = "\027" }, { lua = "sample(); open()" },
        { send = "/needle\r" }, { lua = "sample()" }, { send = "\r" },
        { lua = "sample(); open()" }, { lua = "sample()" },
        { send = "k" }, { send = "\r" }, { lua = "sample()" },
        { send = "\r" }, { send = "j" }, { lua = "sample()" },
        { send = "/no-such-path\r" }, { lua = "sample()" }, { send = "\027" }, { lua = "sample()" },
      }),
    })
    local rows = vim.tbl_map(vim.json.decode, vim.fn.readfile(samples))
    vim.fn.delete(samples)
    vim.fn.delete(root, "rf")
    assert.equal(10, #rows)
    assert.truthy(rows[1].line:match("✓.*Session start"))
    assert.is_true(rows[1].visible)
    assert.is_false(rows[1].edit_visible)
    assert.truthy(rows[2].line:match("After turn 1%s"))
    assert.equal("Session start", rows[2].selected)
    assert.is_true(rows[3].in_list)
    assert.equal("custom", rows[3].override)
    assert.truthy(rows[4].line:match("needle%.lua.*you"))
    assert.is_true(rows[5].in_list)
    assert.equal("you  needle.lua", rows[5].selected)
    assert.truthy(rows[6].line:match("✓.*needle%.lua"))
    assert.is_true(rows[6].visible)
    assert.truthy(rows[7].line:match("▸ 2 file edits"))
    assert.is_false(rows[7].edit_visible)
    assert.truthy(rows[8].line:match("✓.*needle%.lua"))
    assert.truthy(rows[9].line:match("No matching points"))
    assert.is_true(rows[10].in_list)
    assert.equal(rows[5].selected, rows[10].selected)
    assert.equal(rows[1].height, rows[4].height)
  end)
end)
