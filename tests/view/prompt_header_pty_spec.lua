local termdraw = require("fibrous.bench.termdraw")

describe("the draft header in a real terminal", function()
  it("shimmers the live turn label and settles when the provider finishes", function()
    local fibrous = vim.fn.fnamemodify(debug.getinfo(termdraw.drive, "S").source:sub(2), ":p:h:h:h:h")
    local path = vim.fn.tempname()
    termdraw.drive({
      rtp = { fibrous, vim.fn.getcwd() }, cols = 100, rows = 30,
      init = ([[
        vim.o.termguicolors = true
        require("weave").setup({})
        local client = { state = "connected" }
        function client:create_session(handlers, cb) self.handlers = handlers; cb({ sessionId = "test" }) end
        function client:send_prompt(_, _, cb) self.finish = cb end
        local session = require("weave.session"):new({ get_instance = function(_, cb) cb(client); return client end })
        session:start()
        assert(vim.wait(1000, function() return session:is_ready() end))
        local store = session:get_store()
        local panel = require("weave.view.panel").open({
          store = store, session = session, on_submit = function(text) session:submit(text) end, prefs = require("weave.view.prefs"):new(), width = 77, sidebar_width = 18,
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
              local colors = {}
              for col = x, x + #label - 1 do colors[#colors + 1] = vim.fn.screenattr(y, col) end
              local sample = {
                label = cells(x, #label), colors = colors, pos = { y, x },
                label_hl = vim.fn.screenattr(y, x),
                draft_hl = vim.fn.screenattr(y + 2, x),
              }
              vim.fn.writefile({ vim.json.encode(sample) }, %q, "a")
              return
            end
          end
        end
        _G.capture = capture
        _G.blur = function() vim.api.nvim_set_current_win(panel.transcript.winid) end
        _G.submit = function()
          panel.focus_prompt()
          vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-s>", true, false, true), "xt", false)
        end
        _G.generate = function()
          client.handlers.on_session_update({ sessionUpdate = "agent_message_chunk", content = { type = "text", text = "reply" } })
        end
        _G.finish = function() store:pop_permission(); client.finish({}) end
        _G.approval = function()
          store:enqueue_permission({ request = { toolCall = { toolCallId = "a" }, options = {} }, respond = function() end })
        end
      ]]):format(path),
      steps = {
        { lua = "capture('Waiting'); blur()", wait_ms = 140 },
        { lua = "capture('Waiting'); submit()", wait_ms = 140 },
        { lua = "capture('Thinking'); generate()", wait_ms = 160 },
        { lua = "capture('Generating')", wait_ms = 320 },
        { lua = "capture('Generating'); approval()", wait_ms = 140 },
        { lua = "capture('Needs approval')", wait_ms = 250 },
        { lua = "capture('Needs approval'); finish()", wait_ms = 150 },
        { lua = "capture('Waiting')", wait_ms = 100 },
      },
    })
    local samples = vim.tbl_map(vim.json.decode, vim.fn.readfile(path))
    vim.fn.delete(path)
    assert.equal(8, #samples)
    for i, label in ipairs({ "Waiting", "Waiting", "Thinking", "Generating", "Generating", "Needs approval", "Needs approval", "Waiting" }) do
      assert.equal(label, samples[i].label)
      assert.same(samples[1].pos, samples[i].pos)
    end
    assert.is_true(samples[1].label_hl ~= samples[2].label_hl)
    assert.is_true(samples[1].draft_hl ~= samples[2].draft_hl)
    assert.is_false(vim.deep_equal(samples[4].colors, samples[5].colors))
    assert.same(samples[6], samples[7])
    assert.same(samples[1], samples[8])
  end)
end)
