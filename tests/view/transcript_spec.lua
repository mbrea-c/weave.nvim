-- The transcript view (roadmap R4): per-entry fibrous components projecting
-- store.state — the design decided against agentic's raw managed buffer.
-- Entries render as memo'd components, so a store mutation re-renders exactly
-- the changed entry (asserted here via host-node reference stability, the
-- contract fibrous's `memo = true` + reassign discipline provide).

local mount = require("fibrous.inline.mount")
local runtime = require("fibrous.reactive.runtime")
local inline_host = require("fibrous.inline.host")

local SessionStore = require("weave.session_store")
local Prefs = require("weave.view.prefs")
local transcript = require("weave.view.transcript")
local Theme = require("weave.view.theme")

local function trimmed(bufnr)
  local out = {}
  for i, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    out[i] = (l:gsub("%s+$", ""))
  end
  return out
end

-- Extmark spans with the given hl group, as { row, col, end_col } triples.
local function marks_with(bufnr, hl)
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, -1, 0, -1, { details = true })) do
    if m[4].hl_group == hl then
      out[#out + 1] = { row = m[2], col = m[3], end_col = m[4].end_col }
    end
  end
  return out
end

local function move_cursor(handle, row, col)
  vim.api.nvim_win_set_cursor(handle.winid, { row, col })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = handle.bufnr })
end

local function press(handle, key)
  vim.api.nvim_set_current_win(handle.winid)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "xt", false)
end

-- Find "needle" in the buffer; returns 1-based row and 0-based col.
local function locate(bufnr, needle)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    local col = l:find(needle, 1, true)
    if col then
      return i, col - 1
    end
  end
  error("not found in buffer: " .. needle)
end

local function mount_transcript(store, width, prefs)
  if not prefs then
    prefs = Prefs:new()
    prefs:set("collect_tool_calls", false)
  end
  return mount.floating(
    transcript.Transcript,
    { store = store, prefs = prefs },
    -- `keys` is what the panel declares for the peek action; routing K to the
    -- entry under the cursor is a mount-level opt, so the specs that press it
    -- have to ask for it too.
    { width = width or 60, height = 20, mode = "scroll", keys = { "K" } }
  )
end

--- The first window (other than the mount's) whose buffer contains `needle` —
--- the peek modal, found by its content rather than by window order.
local function wait_float(needle, exclude)
  local win, buf
  vim.wait(2000, function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if w ~= exclude then
        local b = vim.api.nvim_win_get_buf(w)
        if table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"):find(needle, 1, true) then
          win, buf = w, b
          return true
        end
      end
    end
    return false
  end, 10)
  return win, buf
end

local function tool_header(_status, kind, title, expanded)
  local chevron = expanded and Theme.CHEVRON.expanded or Theme.CHEVRON.collapsed
  return " " .. chevron .. " " .. Theme.KIND_ICON[kind] .. "[" .. kind .. "] " .. title
end

describe("view.transcript entries", function()
  it("visits each rendered entry and skips hidden thoughts", function()
    local store, prefs = SessionStore:new(), Prefs:new()
    prefs:set("collect_tool_calls", false)
    prefs:set("show_thoughts", true)
    store:append_entry({ kind = "user", text = "first prompt" })
    store:append_entry({ kind = "agent", text = "agent prose" })
    store:append_entry({ kind = "thought", text = "working" })
    store:append_entry({ kind = "tutor", text = "tutor update" })
    store:upsert_tool_call({ tool_call_id = "one", kind = "read", title = "read file", status = "completed" })
    local h = mount_transcript(store, nil, prefs)
    vim.api.nvim_set_current_win(h.winid)
    local rows = {}
    move_cursor(h, locate(h.bufnr, "first prompt"))
    for i = 1, 4 do
      press(h, "j")
      rows[i] = vim.trim(vim.api.nvim_get_current_line())
    end
    prefs:set("show_thoughts", false)
    move_cursor(h, locate(h.bufnr, "agent prose"))
    press(h, "j")
    local next_visible = vim.api.nvim_get_current_line()
    h.unmount()
    assert.equal("agent prose", rows[1])
    assert.equal("[thinking]", rows[2])
    assert.equal("⇅ tutor update", rows[3])
    assert.equal(tool_header("completed", "read", "tool call one", false):match("^%s*(.*)$"), rows[4])
    assert.equal("⇅ tutor update", vim.trim(next_visible))
  end)

  it("collects visible runs, keeps nested folds and updates the status counts", function()
    local store, prefs = SessionStore:new(), Prefs:new()
    prefs:set("collect_tool_calls", true)
    prefs:set("show_thoughts", false)
    local function call(id, status)
      store:upsert_tool_call({ tool_call_id = id, kind = "read", status = status })
    end
    call("alpha", "completed")
    store:append_entry({ kind = "thought", text = "checking" })
    call("beta", "failed")
    call("gamma", "in_progress")
    store:append_entry({ kind = "agent", text = "done checking" })
    call("delta", "pending")
    local h = mount_transcript(store, 80, prefs)
    local function activate(needle)
      move_cursor(h, locate(h.bufnr, needle))
      press(h, "<CR>")
    end
    local function shown(needle)
      return table.concat(trimmed(h.bufnr), "\n"):find(needle, 1, true)
    end
    local counts = "1 tool call completed, 1 failed, 1 in progress"
    locate(h.bufnr, "[+] " .. counts)
    assert.falsy(shown("tool call beta"))
    activate("[+] " .. counts)
    local row = locate(h.bufnr, "tool call beta")
    local disclosure = assert(trimmed(h.bufnr)[row]:find(Theme.CHEVRON.collapsed, 1, true))
    move_cursor(h, row, disclosure - 1)
    press(h, "<CR>")
    assert.is_true(store.state.expanded.beta)
    activate("[-] " .. counts)
    assert.falsy(shown("tool call beta"))
    call("gamma", "completed")
    activate("[+] 2 tool calls completed, 1 failed")
    locate(h.bufnr, tool_header("failed", "read", "tool call beta", true))
    prefs:set("show_thoughts", true)
    locate(h.bufnr, "checking")
    locate(h.bufnr, "[+] 1 tool call completed, 1 failed")
    prefs:set("collect_tool_calls", false)
    locate(h.bufnr, "tool call delta")
    assert.falsy(shown("tool call completed"))
    h.unmount()
  end)

  it("shows each call awaiting approval outside the fold until its request is resolved", function()
    local store, prefs = SessionStore:new(), Prefs:new()
    prefs:set("collect_tool_calls", true)
    for _, id in ipairs({ "one", "two", "three", "four" }) do
      store:upsert_tool_call({ tool_call_id = id, kind = "read", status = "completed" })
    end
    for _, id in ipairs({ "two", "three" }) do
      store:enqueue_permission({ request = { toolCall = { toolCallId = id, title = "Approve " .. id },
        options = {} }, respond = function() end })
    end
    local h = mount_transcript(store, 80, prefs)
    locate(h.bufnr, "[read] tool call two")
    locate(h.bufnr, "[read] tool call three")
    store:pop_permission()
    locate(h.bufnr, "[+] 2 tool calls completed")
    locate(h.bufnr, "[read] tool call three")
    assert.falsy(table.concat(trimmed(h.bufnr), "\n"):find("[read] tool call two", 1, true))
    store:remove_permission_for_tool_call("three")
    locate(h.bufnr, "[+] 4 tool calls completed")
    h.unmount()
  end)

  it("keeps client-side approvals visible when MCP and transcript IDs differ", function()
    local store, prefs = SessionStore:new(), Prefs:new()
    prefs:set("collect_tool_calls", true)
    local h = mount_transcript(store, 80, prefs)
    store:enqueue_permission({ client_side = true, request = { toolCall = {
      toolCallId = "weave-gate:4", title = "Read foo", rawInput = { path = "foo" } },
      options = {} }, respond = function() end })
    for _, path in ipairs({ "foo", "bar" }) do
      store:upsert_tool_call({ tool_call_id = path, input = { path = path }, kind = "read", status = "pending" })
    end
    locate(h.bufnr, "[read] tool call foo")
    locate(h.bufnr, "[+] 1 tool call in progress")
    store:pop_permission()
    locate(h.bufnr, "[+] 2 tool calls in progress")
    store:set_all_expanded(true)
    locate(h.bufnr, "[-] 2 tool calls in progress")
    store:set_all_expanded(false)
    locate(h.bufnr, "[+] 2 tool calls in progress")
    store:upsert_tool_call({ tool_call_id = "foo", status = "cancelled" })
    locate(h.bufnr, "[+] 1 tool call cancelled, 1 in progress")
    h.unmount()
  end)

  it("reveals the message before a folded run in one press in button mode", function()
    local store, prefs = SessionStore:new(), Prefs:new()
    prefs:set("collect_tool_calls", true)
    store:append_entry({ kind = "user", text = "start here" })
    for i = 1, 100 do store:upsert_tool_call({ tool_call_id = tostring(i), status = "completed" }) end
    store:follow_window()
    local h = mount_transcript(store, 50, prefs)
    locate(h.bufnr, "[+] 100 tool calls completed")
    move_cursor(h, locate(h.bufnr, "older messages"))
    press(h, "<CR>")
    locate(h.bufnr, "start here")
    h.unmount()
  end)

  it("renders the empty placeholder", function()
    local store = SessionStore:new()
    local handle = mount_transcript(store)
    assert.same({ "(no messages yet)" }, trimmed(handle.bufnr))
    handle.unmount()
  end)

  it("renders user, thought, and agent entries in timeline order", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "user", text = "run the tests" })
    store:append_streaming_text("thought", "hmm")
    store:append_streaming_text("agent", "on it")

    local handle = mount_transcript(store)
    local user_row = locate(handle.bufnr, "❯ run the tests")
    local thought_row = locate(handle.bufnr, "[thinking]")
    local agent_row = locate(handle.bufnr, "on it")
    assert.is_true(user_row < thought_row, "user before thought")
    assert.is_true(thought_row < agent_row, "thought before agent")
    handle.unmount()
  end)

  -- Each user message sits in its own bubble: user-tinted rounded border over
  -- a background one step off Normal's, so the user's words are findable at a
  -- glance while scrolling.
  it("wraps a user prompt in the tinted bubble", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "user", text = "run the tests" })
    local handle = mount_transcript(store)
    local ls = trimmed(handle.bufnr)
    -- prefix/suffix matches, not `─+`: a Lua pattern quantifier applies to the
    -- multibyte glyph's LAST byte only, so `─+` cannot span a border run
    assert.truthy(ls[1]:match("^╭─") and ls[1]:match("╮$"), "top border, got: " .. ls[1])
    assert.truthy(ls[2]:find("│ ❯ run the tests", 1, true), "framed message, got: " .. ls[2])
    assert.truthy(ls[3]:match("^╰─") and ls[3]:match("╯$"), "bottom border, got: " .. ls[3])

    -- fibrous composes fg runs over the fill (hlmix): the border and the ❯
    -- marker must both keep the bubble bg UNDER their own fg — a bare
    -- fg-only group here would punch a window-bg hole in the bubble
    local bubble_bg = vim.api.nvim_get_hl(0, { name = Theme.USER_BUBBLE_HL, link = false }).bg
    local border_fg = vim.api.nvim_get_hl(0, { name = Theme.USER_BUBBLE_BORDER_HL, link = false }).fg
    local function mark_resolving(want)
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(handle.bufnr, -1, 0, -1, { details = true })) do
        local r = vim.api.nvim_get_hl(0, { name = m[4].hl_group, link = false })
        local ok = true
        for k, v in pairs(want) do
          if r[k] ~= v then
            ok = false
            break
          end
        end
        if ok then
          return m
        end
      end
      return nil
    end
    assert.is_not_nil(mark_resolving({ bg = bubble_bg, fg = border_fg }), "border lost the bubble bg")
    local marker_fg = vim.api.nvim_get_hl(0, { name = Theme.USER_MARKER_HL, link = false }).fg
    assert.is_not_nil(marker_fg, "the marker needs a foreground color")
    assert.is_not_nil(mark_resolving({ bg = bubble_bg, fg = marker_fg }), "the ❯ marker lost the bubble bg")
    handle.unmount()
  end)

  it("matches the default border to the colorscheme's bubble fill", function()
    local bubble, border = Theme.USER_BUBBLE_HL, Theme.USER_BUBBLE_BORDER_HL
    local saved_fill = vim.api.nvim_get_hl(0, { name = bubble })
    local saved_border = vim.api.nvim_get_hl(0, { name = border })
    vim.api.nvim_set_hl(0, bubble, { bg = 0x113355, ctermbg = 24 })
    vim.api.nvim_set_hl(0, border, {})
    vim.api.nvim_exec_autocmds("ColorScheme", { group = "WeavePanelHighlights" })
    local derived = vim.api.nvim_get_hl(0, { name = border, link = false })
    vim.api.nvim_set_hl(0, border, { fg = 0xabcdef })
    vim.api.nvim_exec_autocmds("ColorScheme", { group = "WeavePanelHighlights" })
    local explicit = vim.api.nvim_get_hl(0, { name = border, link = false })
    vim.api.nvim_set_hl(0, bubble, saved_fill)
    vim.api.nvim_set_hl(0, border, saved_border)

    assert.equal(0x113355, derived.fg)
    assert.equal(0x113355, derived.bg)
    assert.equal(24, derived.ctermfg)
    assert.equal(24, derived.ctermbg)
    assert.equal(0xabcdef, explicit.fg)
  end)

  -- User prompts render as markdown under the same "Prettify markdown" pref
  -- as agent prose: prettified, a single newline is a soft break (one wrapping
  -- paragraph); with the pref off the raw source shows, continuation lines
  -- indented under the marker as before.
  it("user markdown: prettify joins soft breaks, raw keeps the lines", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "user", text = "first\nsecond" })
    local prefs = Prefs:new()
    local handle = mount_transcript(store, nil, prefs)
    locate(handle.bufnr, "❯ first second") -- one joined paragraph

    prefs:toggle("conceal_markdown")
    local text = table.concat(trimmed(handle.bufnr), "\n")
    assert.falsy(text:find("first second", 1, true), "joined line must not survive the toggle")
    local first_row = locate(handle.bufnr, "❯ first")
    local second_row = locate(handle.bufnr, "second")
    assert.equal(first_row + 1, second_row, "raw keeps the source lines")
    handle.unmount()
  end)

  it("user markdown: settled formatting highlights + conceals like agent prose", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "user", text = "please **fix** this" })
    local handle = mount_transcript(store)
    locate(handle.bufnr, "❯ please fix this")
    -- inside the bubble the strong span paints as a COMPOSED group (fibrous
    -- hlmix: @markup.strong's attrs over the bubble bg), so resolve attrs
    -- instead of matching the group name
    local strong
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(handle.bufnr, -1, 0, -1, { details = true })) do
      if vim.api.nvim_get_hl(0, { name = m[4].hl_group, link = false }).bold then
        strong = m
      end
    end
    assert.is_not_nil(strong, "no bold span for **fix**")
    handle.unmount()
  end)

  -- Tutor-mode sends are weave talking on the user's behalf. They render as a
  -- one-line marker, never as prose the user appears to have written, and the
  -- payload (a diff, usually) stays behind the peek key rather than flooding
  -- the timeline every debounce window.
  it("renders a tutor entry as a single labelled line, not its payload", function()
    local store = SessionStore:new()
    store:append_entry({
      kind = "tutor",
      text = "sent 2 files you changed",
      payload = "--- a/x.lua\n+++ b/x.lua\n@@ -1 +1 @@\n-one\n+two\n",
    })
    local handle = mount_transcript(store)
    assert.same({ "⇅ sent 2 files you changed" }, trimmed(handle.bufnr))
    handle.unmount()
  end)

  it("streams live: chunks appended after mount show up coalesced", function()
    local store = SessionStore:new()
    local handle = mount_transcript(store)
    store:append_streaming_text("agent", "hel")
    store:append_streaming_text("agent", "lo")
    assert.same({ "hello" }, trimmed(handle.bufnr))
    handle.unmount()
  end)

  it("agent markdown: settled entries highlight+conceal, the streaming tail stays plain", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "agent", text = "settled **bold** prose" })
    -- A user entry breaks streaming coalescing, like a real next turn.
    store:append_entry({ kind = "user", text = "next" })
    local handle = mount_transcript(store)
    -- Settled: parsed, and conceal_markdown (default on) strips the markers.
    assert.equal("settled bold prose", trimmed(handle.bufnr)[1])
    assert.equal(1, #marks_with(handle.bufnr, "@markup.strong"))

    -- A streaming tail renders plain — no parse per tick, markers visible.
    store:set_status("generating")
    store:append_streaming_text("agent", "streaming **loud**")
    local tail_row = locate(handle.bufnr, "streaming")
    assert.equal("streaming **loud**", trimmed(handle.bufnr)[tail_row])
    assert.equal(1, #marks_with(handle.bufnr, "@markup.strong"))

    -- Turn end settles it: parsed and concealed like any other entry.
    store:set_status("idle")
    assert.equal("streaming loud", trimmed(handle.bufnr)[tail_row])
    assert.equal(2, #marks_with(handle.bufnr, "@markup.strong"))
    handle.unmount()
  end)

  -- The streaming prettify debounce: every STREAM_PARSE_MS the transcript
  -- advances a safe boundary through the streaming tail — the prefix renders
  -- parsed, the tail after it raw — so a long response takes shape while it
  -- flows instead of staying raw until the turn ends.
  it("streaming: the parsed prefix advances on the debounce tick, the tail stays raw", function()
    local old_ms = transcript.STREAM_PARSE_MS
    transcript.STREAM_PARSE_MS = 40
    local store = SessionStore:new()
    local handle = mount_transcript(store)
    store:set_status("generating")
    store:append_streaming_text("agent", "some **bold** intro\n\nstreaming **tail**")

    -- before the first tick everything renders raw
    locate(handle.bufnr, "some **bold** intro")
    assert.equal(0, #marks_with(handle.bufnr, "@markup.strong"))

    -- a tick advances the boundary to the last "\n\n": prefix parsed +
    -- concealed, tail still raw
    local ticked = vim.wait(2000, function()
      return #marks_with(handle.bufnr, "@markup.strong") > 0
    end, 10)
    assert.is_true(ticked, "the debounce tick never advanced the boundary")
    locate(handle.bufnr, "some bold intro")
    locate(handle.bufnr, "streaming **tail**")

    -- turn end settles the whole entry as before
    store:set_status("idle")
    locate(handle.bufnr, "streaming tail")
    assert.equal(2, #marks_with(handle.bufnr, "@markup.strong"))

    transcript.STREAM_PARSE_MS = old_ms
    handle.unmount()
  end)

  it("toggling conceal_markdown re-renders settled prose, live", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "agent", text = "some **bold** here" })
    local prefs = Prefs:new()
    local handle = mount_transcript(store, nil, prefs)
    assert.equal("some bold here", trimmed(handle.bufnr)[1])

    prefs:toggle("conceal_markdown")
    -- "Prettify" off shows the raw source, rendered plain (no markdown parse,
    -- so no @markup highlighting) — the widget's raw path.
    assert.equal("some **bold** here", trimmed(handle.bufnr)[1])
    assert.equal(0, #marks_with(handle.bufnr, "@markup.strong"))
    handle.unmount()
  end)

  it("does NOT render queued prompts (they live in the prompt block now)", function()
    local store = SessionStore:new()
    store:append_streaming_text("agent", "busy")
    store:enqueue_prompt("and then this")
    local handle = mount_transcript(store)
    -- queued prompts stack in the prompt block (view/prompt.lua), not here
    assert.same({ "busy" }, trimmed(handle.bufnr))
    handle.unmount()
  end)
end)

describe("view.transcript stream_cut", function()
  it("returns 0 with no paragraph boundary", function()
    assert.equal(0, transcript.stream_cut("just one paragraph"))
    assert.equal(0, transcript.stream_cut(""))
  end)

  it("finds the last blank-line boundary", function()
    local text = "one\n\ntwo\n\nthree"
    local cut = transcript.stream_cut(text)
    assert.equal("one\n\ntwo", text:sub(1, cut - 1))
    assert.equal("three", text:sub(cut + 2))
  end)

  it("never cuts inside an open code fence", function()
    local text = "intro\n\n```lua\nlocal x = 1\n\nlocal y = 2"
    local cut = transcript.stream_cut(text)
    assert.equal("intro", text:sub(1, cut - 1))
  end)

  it("cuts after a closed fence", function()
    local text = "```lua\nx\n```\n\ntail"
    local cut = transcript.stream_cut(text)
    assert.equal("```lua\nx\n```", text:sub(1, cut - 1))
    assert.equal("tail", text:sub(cut + 2))
  end)
end)

describe("view.transcript tail window", function()
  local K = SessionStore.WINDOW

  -- append n user entries e1..eN
  local function seed(store, n)
    for i = 1, n do
      store:append_entry({ kind = "user", text = "e" .. i })
    end
  end

  local function count_prompts(bufnr)
    local n = 0
    for _, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
      if l:find("❯ ", 1, true) then
        n = n + 1
      end
    end
    return n
  end

  it("renders only entries from window_start, behind an older-messages expander", function()
    local store = SessionStore:new()
    seed(store, K + 5)
    store:follow_window() -- the panel's job; window_start = 6
    local handle = mount_transcript(store)
    local text = table.concat(trimmed(handle.bufnr), "\n")

    assert.truthy(text:find("▸ 5 older messages", 1, true), "expander missing")
    assert.equal(K, count_prompts(handle.bufnr))
    -- "❯ e1 " with the trailing space: inside the bubble every message is
    -- followed by fill up to the border, so this matches a leaked e1 without
    -- also matching e10..e19
    assert.falsy(text:find("❯ e1 ", 1, true), "collapsed entry leaked")
    assert.falsy(text:find("❯ e5 ", 1, true), "collapsed entry leaked")
    assert.truthy(text:find("❯ e6", 1, true), "first windowed entry missing")
    assert.truthy(text:find("❯ e35", 1, true), "newest entry missing")
    handle.unmount()
  end)

  it("shows no expander when the window already covers every entry", function()
    local store = SessionStore:new()
    seed(store, 3)
    store:follow_window() -- no-op at <= K
    local handle = mount_transcript(store)
    local text = table.concat(trimmed(handle.bufnr), "\n")
    assert.falsy(text:find("older messages", 1, true))
    assert.truthy(text:find("❯ e1", 1, true))
    handle.unmount()
  end)

  it("pressing the expander reveals the previous window of older entries", function()
    local store = SessionStore:new()
    seed(store, K + 5)
    store:follow_window() -- window_start = 6
    local handle = mount_transcript(store)

    local row, col = locate(handle.bufnr, "older messages")
    move_cursor(handle, row, col)
    press(handle, "<CR>")

    assert.equal(1, store.state.window_start)
    local text = table.concat(trimmed(handle.bufnr), "\n")
    assert.falsy(text:find("older messages", 1, true), "expander should be gone once fully revealed")
    assert.truthy(text:find("❯ e1", 1, true), "oldest entry not revealed")
    handle.unmount()
  end)
end)

describe("view.transcript tool calls", function()
  it("renders a collapsed header from the title chain", function()
    local store = SessionStore:new()
    store:upsert_tool_call({ tool_call_id = "t1", kind = "execute", argument = "ls -la", status = "pending" })
    local handle = mount_transcript(store)
    assert.same({ tool_header("pending", "execute", "ls -la") }, trimmed(handle.bufnr))
    handle.unmount()
  end)

  it("expanding in the store reveals metadata and capped raw input", function()
    local store = SessionStore:new()
    store:upsert_tool_call({
      tool_call_id = "t1",
      kind = "execute",
      argument = "ls",
      status = "pending",
      input = { cmd = "ls" },
    })
    local handle = mount_transcript(store)

    store:toggle_tool_call("t1")
    assert.same({
      tool_header("pending", "execute", "ls", true),
      "    kind: execute",
      "    status: pending",
      "    input:",
      "    │ {",
      '    │   cmd = "ls"',
      "    │ }",
    }, trimmed(handle.bufnr))

    store:toggle_tool_call("t1")
    assert.same({ tool_header("pending", "execute", "ls") }, trimmed(handle.bufnr))
    handle.unmount()
  end)

  it("<CR> on the disclosure control toggles expansion", function()
    local store = SessionStore:new()
    store:upsert_tool_call({ tool_call_id = "t1", kind = "read", argument = "a.txt", status = "completed" })
    local handle = mount_transcript(store)

    move_cursor(handle, 1, 2)
    press(handle, "<CR>")
    assert.is_true(store.state.expanded.t1)
    local lines = trimmed(handle.bufnr)
    assert.equal("    kind: read", lines[2])

    press(handle, "<CR>")
    assert.falsy(store.state.expanded.t1)
    handle.unmount()
  end)

  it("renders an interleaved unified diff with Diff* highlights", function()
    local store = SessionStore:new()
    store:upsert_tool_call({
      tool_call_id = "e1",
      kind = "edit",
      file_path = "a.lua",
      status = "completed",
      diff = { old = { "local a = 1" }, new = { "local a = 2" } },
    })
    local handle = mount_transcript(store)

    local lines = trimmed(handle.bufnr)
    assert.equal(tool_header("completed", "edit", "a.lua"), lines[1])
    assert.equal("    1   - local a = 1", lines[2])
    assert.equal("      1 + local a = 2", lines[3])
    -- the changed rows carry the Diff* fills; the syntax runs (file_path
    -- names a.lua, so the sides highlight as lua) sit composed over them
    assert.truthy(#marks_with(handle.bufnr, "DiffDelete") >= 1)
    assert.truthy(#marks_with(handle.bufnr, "DiffAdd") >= 1)
    handle.unmount()
  end)

  it("wraps a long title instead of clipping it at the pane edge", function()
    local store = SessionStore:new()
    local command = "grep --line-number --recursive 'needle' /very/long/path/to/the/haystack"
    store:upsert_tool_call({ tool_call_id = "t1", kind = "execute", argument = command, status = "completed" })
    local handle = mount_transcript(store, 40)

    local lines = trimmed(handle.bufnr)
    assert.is_true(#lines > 1, "the header spans more than one row")
    -- every character of the command survives, in order, across the rows
    local joined = table.concat(lines, "")
    assert.truthy(joined:find(command:sub(1, 20), 1, true))
    assert.truthy(joined:find("haystack", 1, true))
    handle.unmount()
  end)

  it("K over a tool call peeks at the raw call as JSON", function()
    local store = SessionStore:new()
    store:upsert_tool_call({
      tool_call_id = "t1",
      kind = "execute",
      argument = "ls",
      status = "completed",
      input = { command = "ls -la /tmp" },
    })
    local handle = mount_transcript(store)

    move_cursor(handle, 1, 0)
    press(handle, "K")
    local win, buf = wait_float('"command"', handle.winid)
    assert.is_not_nil(win, "the peek float")
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    -- the rendered header shows "ls"; the peek shows the call weave received
    assert.truthy(text:find('"command": "ls -la /tmp"', 1, true))
    assert.truthy(text:find('"tool_call_id": "t1"', 1, true))
    assert.equal("json", vim.bo[buf].filetype)

    pcall(vim.api.nvim_win_close, win, true)
    handle.unmount()
  end)

  it("a pending permission overrides the targeted call's disclosure color", function()
    local store = SessionStore:new()
    store:upsert_tool_call({ tool_call_id = "t1", kind = "execute", argument = "rm -rf", status = "in_progress" })
    store:enqueue_permission({
      request = { toolCall = { toolCallId = "t1", kind = "execute" }, options = {} },
      respond = function() end,
    })
    local handle = mount_transcript(store)
    local header = trimmed(handle.bufnr)[1]
    assert.truthy(header:find(Theme.CHEVRON.collapsed, 1, true))
    assert.is_true(#marks_with(handle.bufnr, Theme.HEADER_HL.awaiting_permission) > 0)
    handle.unmount()
  end)
end)

describe("view.transcript permission block", function()
  local function pending(store, id, respond)
    store:enqueue_permission({
      request = {
        toolCall = { toolCallId = id, kind = "execute" },
        options = {
          { optionId = "allow", name = "Allow", kind = "allow_once" },
          { optionId = "reject", name = "Reject", kind = "reject_once" },
        },
      },
      respond = respond or function() end,
    })
  end

  it("renders the head request with its option buttons", function()
    local store = SessionStore:new()
    pending(store, "t1")
    pending(store, "t2")
    local handle = mount_transcript(store, 40)

    local lines = table.concat(trimmed(handle.bufnr), "\n")
    assert.truthy(lines:find("Permission required", 1, true))
    assert.truthy(lines:find("(1 of 2 pending)", 1, true))
    assert.truthy(lines:find("tool call t1", 1, true))
    assert.truthy(lines:find("Allow", 1, true))
    assert.truthy(lines:find("Reject", 1, true))
    handle.unmount()
  end)

  it("pressing an option answers the agent, pops the head, and promotes the next", function()
    local store = SessionStore:new()
    local answered = {}
    pending(store, "t1", function(option_id)
      answered[#answered + 1] = option_id
    end)
    pending(store, "t2")
    local handle = mount_transcript(store, 40)

    local row, col = locate(handle.bufnr, "Allow")
    move_cursor(handle, row, col)
    press(handle, "<CR>")

    assert.same({ "allow" }, answered)
    assert.equal(1, store.state.permission_count)
    assert.equal("t2", store.state.permission.request.toolCall.toolCallId)
    assert.truthy(table.concat(trimmed(handle.bufnr), "\n"):find("tool call t2", 1, true))
    handle.unmount()
  end)

  it("disappears when the queue drains", function()
    local store = SessionStore:new()
    store:append_streaming_text("agent", "done")
    pending(store, "t1")
    local handle = mount_transcript(store, 40)
    store:drain_permissions()
    assert.same({ "done" }, trimmed(handle.bufnr))
    handle.unmount()
  end)
end)

describe("view.transcript memoization", function()
  it("keeps an unrelated tool group's host node when a call changes", function()
    local store, prefs = SessionStore:new(), Prefs:new()
    prefs:set("collect_tool_calls", true)
    store:upsert_tool_call({ tool_call_id = "a", kind = "read", status = "completed" })
    store:append_entry({ kind = "agent", text = "found it" })
    store:upsert_tool_call({ tool_call_id = "b", kind = "edit", status = "in_progress" })
    local host = inline_host.new({ get_size = function() return { width = 60 } end })
    local root = runtime.create_root(transcript.Transcript, { store = store, prefs = prefs }, { host = host })
    root:render()
    local first, last = host.tree.children[1], host.tree.children[3]
    store:upsert_tool_call({ tool_call_id = "b", status = "completed" })
    assert.is_true(rawequal(first, host.tree.children[1]), "another group was redrawn")
    assert.is_false(rawequal(last, host.tree.children[3]))
    root:unmount()
  end)

  it("a store mutation keeps every unchanged entry's host node", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "user", text = "hi" })
    store:append_streaming_text("agent", "hello")
    store:upsert_tool_call({ tool_call_id = "t1", kind = "execute", argument = "ls", status = "pending" })

    local host = inline_host.new({
      get_size = function()
        return { width = 60 }
      end,
    })
    local prefs = Prefs:new()
    prefs:set("collect_tool_calls", false)
    local root = runtime.create_root(transcript.Transcript, { store = store, prefs = prefs }, { host = host })
    root:render()

    local user_node = host.tree.children[1]
    local agent_node = host.tree.children[2]
    local tool_node = host.tree.children[3]

    -- appending re-renders the list; the three existing entries bail out
    store:append_entry({ kind = "user", text = "more" })
    assert.rawequal(user_node, host.tree.children[1])
    assert.rawequal(agent_node, host.tree.children[2])
    assert.rawequal(tool_node, host.tree.children[3])

    -- updating ONE tool call rebuilds only its node
    store:upsert_tool_call({ tool_call_id = "t1", status = "completed" })
    assert.rawequal(user_node, host.tree.children[1])
    assert.rawequal(agent_node, host.tree.children[2])
    assert.is_false(rawequal(tool_node, host.tree.children[3]))

    root:unmount()
  end)

  it("unmounting unsubscribes from the store", function()
    local store = SessionStore:new()
    local handle = mount_transcript(store)
    handle.unmount()
    assert.has_no_error(function()
      store:append_entry({ kind = "user", text = "after" })
    end)
    assert.equal(0, #store._subscribers)
  end)
end)

describe("view.transcript prefs", function()
  it("show_thoughts=false hides thought entries, live", function()
    local store = SessionStore:new()
    store:append_entry({ kind = "user", text = "q" })
    store:append_streaming_text("thought", "hmm")
    store:append_streaming_text("agent", "a")
    local prefs = Prefs:new()
    local handle = mount_transcript(store, nil, prefs)

    prefs:toggle("show_thoughts")
    local text = table.concat(trimmed(handle.bufnr), "\n")
    assert.falsy(text:find("[thinking]", 1, true))
    assert.falsy(text:find("hmm", 1, true))
    locate(handle.bufnr, "❯ q")

    prefs:toggle("show_thoughts")
    text = table.concat(trimmed(handle.bufnr), "\n")
    assert.truthy(text:find("[thinking]", 1, true))
    assert.truthy(text:find("hmm", 1, true))
    handle.unmount()
  end)

  it("show_diffs=false hides the diff preview but keeps the header, live", function()
    local store = SessionStore:new()
    store:upsert_tool_call({
      tool_call_id = "e1",
      kind = "edit",
      file_path = "a.lua",
      status = "completed",
      diff = { old = { "local a = 1" }, new = { "local a = 2" } },
    })
    local prefs = Prefs:new()
    prefs:set("collect_tool_calls", false)
    local handle = mount_transcript(store, nil, prefs)

    prefs:toggle("show_diffs")
    assert.same({ tool_header("completed", "edit", "a.lua") }, trimmed(handle.bufnr))
    assert.same({}, marks_with(handle.bufnr, "DiffAdd"))

    prefs:toggle("show_diffs")
    assert.equal("      1 + local a = 2", trimmed(handle.bufnr)[3])
    handle.unmount()
  end)

  it("unmounting unsubscribes from prefs too", function()
    local store = SessionStore:new()
    local prefs = Prefs:new()
    local handle = mount_transcript(store, nil, prefs)
    handle.unmount()
    assert.equal(0, #prefs._subscribers)
  end)
end)
