local termdraw = require("fibrous.bench.termdraw")

describe("the draft header in a real terminal", function()
  it("shimmers the live turn label and settles when the provider finishes", function()
    local fibrous = vim.fn.fnamemodify(debug.getinfo(termdraw.drive, "S").source:sub(2), ":p:h:h:h:h")
    local path = vim.fn.tempname()
    termdraw.drive({
      rtp = { fibrous, vim.fn.getcwd() }, cols = 100, rows = 30,
      init = ([[
        vim.o.background = "dark"
        vim.o.termguicolors = true
        vim.api.nvim_set_hl(0, "NormalFloat", { fg = 0x64dada, bg = 0x232631 })
        vim.api.nvim__inspect_cell(1, 0, 0) -- enable highlight inspection before the first panel redraw
        require("weave").setup({})
        local client = { state = "connected" }
        function client:create_session(handlers, cb) self.handlers, self.ready = handlers, cb end
        function client:send_prompt(_, _, cb) self.finish = cb end
        local session = require("weave.session"):new({ get_instance = function(_, cb) cb(client); return client end })
        session:start()
        _G.ready = function() client.ready({ sessionId = "test" }) end
        local store = session:get_store()
        local panel = require("weave.view.panel").open({
          store = store, session = session, on_submit = function(text) session:submit(text) end, prefs = require("weave.view.prefs"):new(), width = 77, sidebar_width = 18,
        })
        panel.focus_prompt()
        local input = vim.api.nvim_get_current_win()
        vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(input), 0, -1, false, { "draft" })
        local function capture(label, check_motion)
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
                glyph = cells(x - 2, 1), gap = cells(x - 1, 1), glyph_hl = vim.fn.screenattr(y, x - 2),
                label = cells(x, #label), colors = colors, pos = { y, x },
                label_offset = x - vim.fn.screenpos(input, 1, 1).col,
                label_hl = vim.fn.screenattr(y, x),
                draft_hl = vim.fn.screenattr(y + 2, x),
              }
              local surface = vim.api.nvim_get_hl(0, { name = "WeavePromptHeaderSurface", link = false }).bg
              sample.header_surface = surface
              for col = x - 2, x - 3 + vim.api.nvim_win_get_width(input) do
                local cell = vim.api.nvim__inspect_cell(1, y - 1, col - 1)
                if col == x - 2 then sample.glyph_fg = cell[2].foreground end
                if cell[2].background ~= surface then
                  sample.wrong_cell = col
                  break
                end
              end
              for _, group in ipairs({ "WeavePanelSurface", "WeavePromptSurface", "WeavePromptFocusedSurface" }) do
                local other = vim.api.nvim_get_hl(0, { name = group, link = false }).bg
                if surface == other then sample.matching_surface = group end
              end
              if check_motion then
                local low, high = 255, 0
                local first_tip, crossed
                vim.wait(2900, function()
                  vim.cmd.redraw()
                  local glyph = cells(x - 2, 1)
                  if glyph == "⭑" or glyph == "🟐" then
                    first_tip = first_tip or glyph
                    if glyph ~= first_tip then crossed = true end
                    if crossed and glyph == first_tip then sample.pulsed = true end
                  end
                  for col = x, x + #label - 1 do
                    local attrs = vim.api.nvim__inspect_cell(1, y - 1, col - 1)[2]
                    local fg = attrs.foreground or 0
                    if attrs.bold and col == x then sample.sweep_start = true end
                    if attrs.bold and col == x + #label - 1 then sample.sweep_end = true end
                    local r, g, b = bit.rshift(fg, 16), bit.band(bit.rshift(fg, 8), 255), bit.band(fg, 255)
                    low, high = math.min(low, g), math.max(high, g)
                    if r < math.max(g, b) + 50 then sample.off_red = fg end
                  end
                  return sample.pulsed and sample.sweep_start and sample.sweep_end
                end, 25)
                sample.shimmer_range = high - low
              end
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
        { lua = "capture('Busy'); ready()", wait_ms = 140 },
        { lua = "capture('Waiting'); blur()", wait_ms = 140 },
        { lua = "capture('Waiting'); submit()", wait_ms = 140 },
        { lua = "capture('Thinking'); generate()", wait_ms = 160 },
        { lua = "capture('Generating', true)", wait_ms = 3200 },
        { lua = "capture('Generating'); approval()", wait_ms = 140 },
        { lua = "capture('Needs approval')", wait_ms = 250 },
        { lua = "capture('Needs approval'); finish()", wait_ms = 150 },
        { lua = "capture('Waiting')", wait_ms = 100 },
      },
    })
    local samples = vim.tbl_map(vim.json.decode, vim.fn.readfile(path))
    vim.fn.delete(path)
    assert.same({ "Busy", "Waiting", "Waiting", "Thinking", "Generating", "Generating", "Needs approval", "Needs approval", "Waiting" },
      vim.tbl_map(function(sample) return sample.label end, samples))
    local busy, waiting, blurred, thinking, first, second, approval, held, finished = unpack(samples)
    for _, sample in ipairs(samples) do
      assert.is_not_nil(sample.header_surface)
      assert.equal(2, sample.label_offset)
      assert.is_nil(sample.wrong_cell)
      assert.is_nil(sample.matching_surface)
      assert.same(waiting.pos, sample.pos)
      assert.equal(" ", sample.gap)
      assert.equal(1, vim.api.nvim_strwidth(sample.glyph))
    end
    assert.equal(0x83adf5, waiting.glyph_fg)
    assert.equal(0x7295c6, blurred.glyph_fg)
    assert.equal(0xdfd86e, thinking.glyph_fg)
    assert.equal(0xf57777, first.glyph_fg)
    assert.equal("✧", waiting.glyph)
    assert.equal("!", approval.glyph)
    assert.is_nil(first.off_red)
    assert.is_true(first.pulsed)
    assert.is_true(first.sweep_start and first.sweep_end)
    assert.is_true(first.shimmer_range >= 55)

    local seen = {}
    for _, sample in ipairs({ busy, waiting, blurred, thinking, first, approval }) do
      assert.is_nil(seen[sample.glyph_hl])
      seen[sample.glyph_hl] = true
    end
    assert.is_true(waiting.label_hl ~= blurred.label_hl)
    assert.is_true(waiting.draft_hl ~= blurred.draft_hl)
    assert.is_false(vim.deep_equal(first.colors, second.colors))
    assert.same(approval, held)
    assert.same(waiting, finished)
  end)
end)
