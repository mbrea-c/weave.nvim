-- The transcript: store.state → per-entry fibrous components (the design
-- decision recorded in open_tasks_and_issues.md — no raw managed buffer).
-- Every entry kind is its own component, mounted `memo = true` from the
-- entries timeline. The store's reassign discipline keeps unchanged entry
-- objects reference-stable, so a store mutation re-renders exactly the
-- changed entry; fibrous's paint descend + canvas growth keep the repaint
-- scoped to its rows. Line-building logic ported from agentic's
-- reactive/view/render.lua (transcript_lines).

local ui = require("fibrous.inline.components")
local Json = require("weave.utils.json")
local Keys = require("weave.keys")
local Peek = require("weave.view.peek")
local Theme = require("weave.view.theme")
local ToolCall = require("weave.view.tool_call")
local Groups = require("weave.view.tool_groups")
local FeedbackSource = require("weave.transcript_feedback")

local function source(props, part, offset)
  if part ~= "entry" and not props.mapped then return nil end
  return FeedbackSource.source(props.store, props.record, part or "text", nil, offset)
end
local use_store = require("weave.view.use_store")

local M = {}

-- The `peek` action opens an entry's raw source in the peek modal — fibrous
-- just routes declared keys to the on_key handler of the component under the
-- cursor; the panel mount declares the key(s) (Keys.lhs_list), the entries
-- below handle them.

--- An `on_key` map (fibrous component keybinding) that opens `entry`'s raw source
--- in the peek modal.
--- @param entry weave.store.ChatEntry
--- @return table<string, fun()>
local function peek_keys(entry, props)
  return Keys.on_key("peek", function()
    local origin = props and FeedbackSource.source(props.store, props.record, "text")
    Peek.open(entry.text, entry.kind, nil, origin)
  end)
end

--- The same action over a TOOL CALL, whose raw source is the call itself:
--- indented JSON of the whole block. A tool call has no prose to show — the
--- entry IS the projection (a one-line header, a capped input dump), so the
--- peek is the only place the full command, arguments and output are legible.
--- @param block table normalized tool-call block
--- @return table<string, fun()>
local function tool_peek_keys(block)
  return Keys.on_key("peek", function()
    Peek.open(Json.pretty(block), ToolCall.tool_tag(block), "json")
  end)
end

--- Collapse any newlines in agent-supplied single-line text (titles, kinds).
--- Multi-line CONTENT goes through paragraphs, which handle "\n"; headers are
--- one row by design, so a stray newline must not break them in two.
--- @param text string|nil
--- @return string
local function one_line(text)
  return (tostring(text or ""):gsub("[\r\n]+", " "))
end

-- Tool-call rendering (header/body/metadata subrenderers plus the override
-- registry) lives in weave.view.tool_call; re-exported because the panel and
-- specs reach for the title through here.
M.tool_title = ToolCall.tool_title

-- ── Streaming prettify ───────────────────────────────────────────────────────
-- While the tail agent entry streams, a timer advances a SAFE PARSE BOUNDARY
-- through its text every STREAM_PARSE_MS: everything before the boundary
-- renders as parsed markdown, the remainder raw. Tokens still appear the
-- moment they arrive (the raw tail re-renders per chunk, no parse), and every
-- tick another stretch of a long response takes shape — instead of the whole
-- thing staying raw until the turn ends.

--- How often the streaming parse boundary advances (ms).
M.STREAM_PARSE_MS = 7000

--- The stable mount key of the streaming tail entry. The store REPLACES the
--- tail entry table on every chunk, so keying on the entry would remount the
--- component per chunk and throw away the parsed prefix's AST cache.
local STREAM_TAIL_KEY = "weave-stream-tail"

--- Byte index of the last safe parse boundary in `text`: the final "\n\n"
--- whose prefix leaves no code fence open (cutting inside a fence would render
--- its tail as prose). 0 when there is none. The prefix to parse is
--- `text:sub(1, cut - 1)`, the raw tail `text:sub(cut + 2)`.
--- @param text string
--- @return integer
function M.stream_cut(text)
  local best, fences, from = 0, 0, 1
  local len = #text
  while from <= len do
    local nl = text:find("\n", from, true)
    if text:sub(from, from + 2) == "```" then
      fences = fences + 1
    end
    if nl == from and from > 1 and fences % 2 == 0 then
      best = from - 1 -- the empty line: from-1 is the FIRST \n of the "\n\n"
    end
    if not nl then
      break
    end
    from = nl + 1
  end
  return best
end

-- ── Entry components ─────────────────────────────────────────────────────────
-- Each takes reference-stable props (the entry/block object out of the store,
-- plus scalars), so `memo = true` mounting skips them whenever their slice of
-- state didn't change.

--- The prompt body renders as markdown, gated by the same "Prettify markdown"
--- pref as agent prose. `conceal` off keeps the ORIGINAL raw path — our own
--- tinted paragraph, not ui.markdown's raw mode — so the pref-off rendering is
--- unchanged, and parsed blocks take the standard @markup styling with only
--- the ❯ marker tinted. The flip lives HERE, at the row level, rather than on
--- ui.markdown's `live` prop: it says what it means (weave picks raw vs
--- formatted), and it once dodged a since-fixed fibrous repaint gap (a
--- component swapping its inner root under a row left stale cells).
--- @param props { entry: weave.store.ChatEntry, conceal: boolean }
function M.UserEntry(_, props)
  local body
  if props.conceal then
    body = { comp = ui.markdown, props = { text = props.entry.text, source = source(props) } }
  else
    body = { comp = ui.paragraph, props = { text = props.entry.text, source = source(props), style = { text_hl = Theme.USER_MSG_HL } } }
  end
  local prompt = { comp = ui.row, children = {
    { comp = ui.label, props = { text = "❯ ", style = { text_hl = Theme.USER_MARKER_HL } } },
    body,
  } }
  if props.preview then
    prompt = { comp = ui.typeset_markdown, props = {
      preview = props.preview, text = props.entry.text, seed = props.record.id, base_dir = props.base_dir,
      surface_hl = Theme.USER_BUBBLE_HL, leading_marker_hl = Theme.USER_MARKER_HL,
      style = props.typeset_style, fallback = prompt, grow = 1, source = source(props),
      highlights = props.highlights, highlight_hl = Theme.CODE_FEEDBACK_HL,
    } }
  end
  local children = { prompt }
  -- What was handed over WITH the message: the transcript should show that an
  -- image went to the model, not just the sentence about it.
  for _, att in ipairs(props.entry.attachments or {}) do
    children[#children + 1] = {
      comp = ui.label,
      props = { text = "  📎 " .. att.name, style = { text_hl = "@comment" } },
    }
  end
  -- A raised fill and leading marker distinguish user messages in the transcript.
  return {
    comp = ui.col,
    props = {
      widget_mode_target = true,
      on_key = peek_keys(props.entry, props),
      source_entry = source(props, "entry"),
      style = {
        hl = Theme.USER_BUBBLE_HL,
        border = "rounded",
        border_hl = Theme.USER_BUBBLE_BORDER_HL,
        padding = { x = 1 },
      },
    },
    children = children,
  }
end

--- Tutor-mode sends: weave talking to the agent on the user's behalf. One
--- labelled line, quiet, with the payload behind the peek key — the payload is
--- a diff of everything the user just did, and pasting that into the timeline
--- every debounce window would bury the conversation it exists to support.
--- @param props { entry: weave.store.ChatEntry }
function M.TutorEntry(_, props)
  local entry = props.entry
  return {
    comp = ui.col,
    props = {
      widget_mode_target = true,
      source_entry = source(props, "entry"),
      on_key = Keys.on_key("peek", function()
        Peek.open(entry.payload or entry.text or "", "tutor", "diff")
      end),
    },
    children = {
      {
        comp = ui.row,
        props = {},
        children = {
          { comp = ui.label, props = { text = "⇅ ", style = { text_hl = Theme.TUTOR_MSG_HL } } },
          {
            comp = ui.paragraph,
            props = { text = one_line(entry.text), style = { text_hl = Theme.TUTOR_MSG_HL } },
          },
        },
      },
    },
  }
end

--- @param props { entry: weave.store.ChatEntry }
function M.ThoughtEntry(_, props)
  return {
    comp = ui.col,
    props = { widget_mode_target = true, on_key = peek_keys(props.entry, props), source_entry = source(props, "entry") },
    children = {
      { comp = ui.label, props = { text = "[thinking]", style = { text_hl = Theme.THINKING_TAG_HL } } },
      {
        comp = ui.row,
        props = {},
        children = {
          { comp = ui.label, props = { text = "  " } },
          { comp = ui.paragraph, props = { text = props.entry.text, source = source(props), style = { text_hl = "@comment" } } },
        },
      },
    },
  }
end

--- Agent prose renders FLUSH-LEFT (no marker/indent) so markdown block
--- elements (headings, lists, fenced code) parse at column 0, through fibrous's
--- built-in `ui.markdown` (a pure-Lua parser feeding the shared document
--- renderer, with treesitter code highlighting where available). It parses once
--- and caches when settled; while still streaming (`live`) it renders the raw
--- text without parsing. The conceal_markdown pref ("Prettify markdown") maps
--- onto that same raw path: off = show the source, on = render it. Both inputs
--- are scalars, so the memo bailout invalidates exactly when they flip.
---
--- A streaming entry with prettify on additionally takes `cut`, the Transcript
--- debounce's safe boundary (M.stream_cut): the prefix before it renders
--- parsed — its text only changes on a tick, so ui.markdown's AST cache holds
--- between chunks — and the tail after it raw, so tokens still appear
--- instantly. gap = 1 matches the doc renderer's block spacing, keeping the
--- raw tail one blank row under the last parsed block like the "\n\n" it
--- replaced.
--- @param props { entry: weave.store.ChatEntry, live: boolean, conceal: boolean, cut?: integer }
function M.AgentEntry(_, props)
  local entry = props.entry
  if props.live and props.conceal and (props.cut or 0) > 0 then
    local children = {
      { comp = ui.markdown, props = { text = entry.text:sub(1, props.cut - 1), source = source(props) } },
    }
    local tail = entry.text:sub(props.cut + 2)
    if tail ~= "" then
      children[#children + 1] = { comp = ui.paragraph, props = { text = tail, source = source(props, "text", props.cut + 1) } }
    end
    return { comp = ui.col, props = { widget_mode_target = true, gap = 1, on_key = peek_keys(entry, props), source_entry = source(props, "entry") }, children = children }
  end
  if props.preview then
    return { comp = ui.col, props = { widget_mode_target = true, source_entry = source(props,"entry"),
      on_key = peek_keys(entry,props) }, children = {{ comp = ui.typeset_markdown, props = {
        preview = props.preview, text = entry.text, seed = props.record.id, base_dir = props.base_dir,
        surface_hl = Theme.PANEL_HL, style = props.typeset_style, source = source(props),
        highlights = props.highlights, highlight_hl = Theme.CODE_FEEDBACK_HL,
      } }} }
  end
  return {
    comp = ui.markdown,
    props = {
      widget_mode_target = true,
      text = entry.text,
      source = source(props), source_entry = source(props, "entry"),
      -- streaming OR "prettify off" both render the raw source (no parse)
      live = props.live or not props.conceal,
      on_key = peek_keys(entry, props),
    },
  }
end

--- One tool call. Rendering (and any registered override) lives in
--- weave.view.tool_call — see its header for the subrenderer/override
--- contract. This just forwards the store slice it was memo'd on.
---
--- Entry keys ride on a wrapper col so they cover registered renderers too:
--- K inspects the original call, and the fold action works anywhere in the
--- entry without changing the disclosure's Enter/click activation.
--- @param props { store: weave.store.SessionStore, block: table, expanded: boolean, awaiting: boolean, show_diff: boolean }
function M.ToolCallEntry(_, props)
  return {
    comp = ui.col,
    props = { widget_mode_target = true, style = props.nested and { padding = { left = 2 } } or nil,
      source_entry = source(props, "entry"), on_key = vim.tbl_extend("force", tool_peek_keys(props.block),
      Keys.on_key("toggle_tool_call", function()
        props.store:toggle_tool_call(props.block.tool_call_id)
      end)) },
    children = { { comp = ToolCall.Dispatch, props = props } },
  }
end

-- The header and its body occupy one transcript item in either fold state.
-- Only the header owns the fold key, and only the button handles activation.
local function ToolGroupEntry(_, props)
  local disclosure = props.expanded and Theme.CHEVRON.expanded or Theme.CHEVRON.collapsed
  local width = vim.api.nvim_strwidth(disclosure)
  local header = {
    comp = ui.row,
    props = { gap = 1, on_key = Keys.on_key("toggle_tool_call", props.toggle) },
    children = {
      { comp = ui.button, props = {
        theme = false, label = disclosure, width = width, height = 1, on_press = props.toggle,
        style = { text_hl = Theme.TOOL_GROUP_SUMMARY_HL },
      } },
      { comp = ui.text, props = {
        text = props.summary.counts, grow = 1, wrap = true, style = { text_hl = Theme.TOOL_GROUP_SUMMARY_HL },
      } },
    },
  }
  local body = { comp = ui.text, props = {
    text = props.summary.breakdown, wrap = true, style = { padding = { left = width + 1 } },
  } }
  return { comp = ui.col, props = { source_entry = source(props, "entry") }, children = { header, body } }
end

--- The HEAD permission request with its option buttons, plus a "1 of N" line
--- when more are queued. Pressing an option pops the head (promoting the
--- next) and answers the agent via the request's own respond closure — the
--- consumer side of the queue pattern in session_store.lua.
--- @param props { store: weave.store.SessionStore, permission: weave.store.PendingPermission, count: integer }
function M.PermissionBlock(_, props)
  local request = props.permission.request
  local tc = request.toolCall or {}
  local title = tc.title or ("tool call " .. tostring(tc.toolCallId or "?"))

  local children = {
    { comp = ui.label, props = { text = "Permission required", style = { text_hl = "Title" } } },
  }
  if (props.count or 1) > 1 then
    children[#children + 1] = {
      comp = ui.label,
      props = { text = string.format("(1 of %d pending)", props.count), style = { text_hl = "@comment" } },
    }
  end
  children[#children + 1] = { comp = ui.paragraph, props = { text = title } }

  local buttons = {}
  for _, opt in ipairs(request.options or {}) do
    buttons[#buttons + 1] = {
      comp = ui.button,
      props = {
        label = opt.name or opt.optionId, wrap = true,
        on_press = function()
          -- Pop first, then answer: respond only talks to the agent, queue
          -- management is ours (no double-pop; see the store's queue note).
          if props.store:get_permission() ~= props.permission then return end
          local head = props.store:pop_permission()
          if head then
            head.respond(opt.optionId)
          end
        end,
      },
    }
  end
  -- A column, not a row: labels carry the resource an "always" rule persists
  -- for, and a row lays its children on one line with the overflow clipped
  -- (fibrous rows do not flex-wrap), so long options lost their tail off the
  -- right edge. Stacked they always fit, and it matches the sidebar's list.
  children[#children + 1] = { comp = ui.col, props = {}, children = buttons }

  return {
    comp = ui.col,
    props = { widget_mode_target = true, style = { border = "rounded", padding = { x = 1 } } },
    children = children,
  }
end

-- A short split can only show the end of a tall request. The status action
-- opens the same options in a scrolling popup without unpinning the transcript.
function M.open_permission(store)
  local head = store:get_permission()
  if not head then return end
  local Float = require("weave.view.float")
  local unsubscribe
  local app = Float.mount(M.PermissionBlock, {
    store = store, permission = head, count = store.state.permission_count,
  }, { on_unmount = function() if unsubscribe then unsubscribe() end end })
  unsubscribe = store:subscribe(function(state)
    if state.permission ~= head then
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(app.winid) then app.unmount() end
      end)
    end
  end)
  return Float.chrome(app, { close = app.unmount, desc = "weave: close permission request" })
end

-- ── The transcript ───────────────────────────────────────────────────────────

--- The timeline: one memo'd component per entry, tool calls resolved through
--- the keyed table so live updates re-render just that call; queued prompts
--- after the timeline; the pending-permission block last. View prefs gate
--- thought entries and diff previews (`prefs` is a required prop — the hook
--- subscription must be unconditional).
--- @param ctx table
--- @param props { store: weave.store.SessionStore, prefs: weave.view.Prefs, visibility?: table }
function M.Transcript(ctx, props)
  local store = props.store
  local state = use_store(ctx, store)
  local prefs = use_store(ctx, props.prefs)

  -- Streaming prettify debounce: while the tail agent entry streams (and
  -- "Prettify markdown" is on), a repeating timer re-derives the safe parse
  -- boundary from the CURRENT text and bumps `stream_tick` when it moved —
  -- that re-render is the only time the parsed prefix changes, so the parse
  -- runs once per tick, never per chunk. The ref carries {index, cut} for the
  -- render below; the effect re-keys on the tail's index, so a new streaming
  -- entry resets the boundary and the turn's end stops the timer.
  -- The panel owns these lightweight handles across visibility unmounts.
  local owner = ctx.use_ref()
  local history = store:transcript()
  if owner.history ~= history then
    owner.history, owner.handles = history, {}
  end
  local handles = owner.handles
  local typeset = prefs.transcript_markdown == "Typeset"
  local draft_tick = ctx.use_state(0)
  ctx.use_effect(function()
    if typeset then
      return require("weave.feedback_store").subscribe(function()
        draft_tick.set(draft_tick.get() + 1)
      end)
    end
  end, { typeset })
  local highlights
  if typeset then
    draft_tick.get()
    highlights = FeedbackSource.highlights(store, require("weave.feedback_store").comments())
    -- Keep memoized entries stable when unrelated comments are added or edited.
    for id, ranges in pairs(highlights) do
      local prev = owner.highlights and owner.highlights[id]
      if prev and vim.deep_equal(prev, ranges) then highlights[id] = prev end
    end
  end
  owner.highlights = highlights
  ctx.use_effect(function()
    return function()
      for _, preview in pairs(handles) do preview:dispose() end
    end
  end, {handles})
  local function preview_for(index)
    if not typeset then return end
    local record = store:transcript().records[index]
    if not handles[record.id] then handles[record.id] = require("fibrous.typeset").new() end
    return handles[record.id]
  end
  local formatted = prefs.transcript_markdown ~= "Source"
  local stream = ctx.use_ref()
  local stream_tick = ctx.use_state(0)
  stream_tick.get() -- the bump is what re-renders us when the boundary moves
  local tail_i = #state.entries
  local streaming_tail = state.status == "generating"
    and tail_i > 0
    and state.entries[tail_i].kind == "agent"
    and formatted
  ctx.use_effect(function()
    stream.index = streaming_tail and tail_i or nil
    stream.cut = 0
    if not streaming_tail then
      return
    end
    local timer = vim.uv.new_timer()
    timer:start(
      M.STREAM_PARSE_MS,
      M.STREAM_PARSE_MS,
      vim.schedule_wrap(function()
        local s = store.state
        local entry = stream.index and s.entries[stream.index]
        if s.status ~= "generating" or not entry or entry.kind ~= "agent" then
          return -- settling re-runs the effect; it will stop this timer
        end
        local cut = M.stream_cut(entry.text)
        if cut ~= stream.cut then
          stream.cut = cut
          stream_tick.set(stream_tick.get() + 1)
        end
      end)
    )
    return function()
      -- nil-ing the index bails any tick already scheduled behind this
      -- cleanup (it would otherwise set state on a settled or unmounted tree)
      stream.index = nil
      timer:stop()
      timer:close()
    end
  end, { streaming_tail and tail_i or false })

  local groups, open, toggle_group = Groups.use(ctx, state, history, prefs)
  local count = groups and #groups.rows or #state.entries

  -- Tail window: render only entries[window_start .. #entries] (the store caps
  -- this on a huge session; the panel slides it while following). Older entries
  -- collapse behind an expander so relayout/resize cost stays bounded — see
  -- SessionStore.WINDOW / open_tasks_and_issues.md.
  local visibility = props.visibility
  local window_start = state.window_start or 1
  local window_end = math.min(state.window_end or #state.entries, #state.entries)
  local sequences = {}
  local total = count + (state.permission and 1 or 0)
  if visibility then
    visibility.entry_indices = groups and groups.index_of
    window_start, window_end = visibility:use_range(ctx, total, groups or prefs.show_thoughts)
  elseif groups then
    local first_group = groups.group_of[window_start]
    if first_group and first_group.first == window_start then
      window_start = first_group.header
    else
      window_start = math.max(1, groups.index_of[window_start] or 1)
    end
    window_end = groups.index_of[window_end] or 0
  end
  local children = {}

  local function group_entry(group)
    group.toggle = group.toggle or function() toggle_group(group) end
    return {
      comp = ToolGroupEntry, key = "tool-group:" .. group.first, memo = true,
      props = {
        store = store, record = history.records[group.first], expanded = open[group.first],
        summary = Groups.summary(group, groups), toggle = group.toggle,
      },
    }
  end

  if not visibility and window_start > 1 then
    local item = groups and groups.rows[window_start] or window_start
    local first = type(item) == "table" and item.first or item
    local older = first - 1
    children[#children + 1] = {
      comp = ui.button,
      props = {
        theme = false, -- bare row, no button chrome (like the tool-call header)
        label = { { string.format("▸ %d older messages", older), hl = "@comment" } },
        on_press = function()
          store:reveal_older(first)
        end,
      },
    }
  end

  for index = window_start, math.min(window_end, count) do
    local prior = #children
    local item = groups and groups.rows[index] or index
    local is_group = type(item) == "table"
    local i = is_group and item.first or item
    local entry = state.entries[i]
    if is_group then
      children[#children + 1] = group_entry(item)
    elseif entry.kind == "tool_call" then
      local group = groups and groups.group_of[i]
      -- In button mode the bounded slice can begin midway through an open
      -- group. Keep its disclosure reachable at the start of the slice.
      if group and not visibility and index == window_start then
        children[#children + 1] = group_entry(group)
      end
      local tc = state.tool_calls[entry.tool_call_id]
      if tc then
        children[#children + 1] = {
          comp = M.ToolCallEntry,
          -- `key` = the entry's stable identity, so fibrous's cursor anchor keeps
          -- the reader's place on THIS entry across a resize/thinking-toggle
          -- relayout (positional reconciliation reuses fibers by index).
          key = entry,
          memo = true,
          props = {
            store = store,
            record = store:transcript().records[i], mapped = state.transcript_sources,
            block = tc,
            expanded = state.expanded[entry.tool_call_id] == true,
            awaiting = state.awaiting_tool_calls[entry.tool_call_id] == true,
            nested = group ~= nil,
            show_diff = prefs.show_diffs,
          },
        }
      end
    elseif entry.kind == "user" then
      children[#children + 1] = {
        comp = M.UserEntry,
        key = entry,
        memo = true,
        props = {
          entry = entry, store = store, record = history.records[i], mapped = state.transcript_sources,
          conceal = formatted, preview = preview_for(i), base_dir = props.base_dir, typeset_style = prefs.typeset_style,
          highlights = highlights and highlights[history.records[i].id],
        },
      }
    elseif entry.kind == "tutor" then
      children[#children + 1] = { comp = M.TutorEntry, key = entry, memo = true, props = { entry = entry, store = store, record = store:transcript().records[i], mapped = state.transcript_sources } }
    elseif entry.kind == "thought" then
      if prefs.show_thoughts then
        children[#children + 1] = { comp = M.ThoughtEntry, key = entry, memo = true, props = { entry = entry, store = store, record = store:transcript().records[i], mapped = state.transcript_sources } }
      end
    elseif entry.kind == "agent" then
      -- Only the timeline TAIL can still be streaming: an entry settles
      -- for good the moment anything follows it or the turn goes idle.
      local live = i == #state.entries and state.status == "generating"
      children[#children + 1] = {
        comp = M.AgentEntry,
        -- The streaming tail keys on a SENTINEL: the store replaces the tail
        -- entry table on every chunk, and an entry key would remount the
        -- component (and drop the parsed prefix's AST cache) per chunk. It
        -- re-keys onto the settled entry once the turn ends.
        key = live and STREAM_TAIL_KEY or entry,
        memo = true,
        props = {
          entry = entry,
          store = store, record = store:transcript().records[i], mapped = state.transcript_sources,
          live = live,
          preview = not live and preview_for(i) or nil, base_dir = props.base_dir, typeset_style = prefs.typeset_style,
          highlights = highlights and highlights[history.records[i].id],
          conceal = formatted,
          cut = (live and stream.index == i) and stream.cut or nil,
        },
      }
    end
    if visibility and #children > prior then sequences[#children] = index end
  end

  if not visibility and window_end < count then
    children[#children + 1] = { comp = ui.button, props = {
      theme = false, label = ("Show newer messages (%d)"):format(#state.entries - state.window_end),
      on_press = function() store:follow_window() end,
    } }
  end

  -- Queued prompts no longer render here: they stack in the prompt block, above
  -- the input box (view/prompt.lua), so you can edit/reorder/cancel them there.

  if state.permission and (not visibility or window_end == total) then
    children[#children + 1] = {
      comp = M.PermissionBlock, key = "permission-request",
      props = { store = store, permission = state.permission, count = state.permission_count },
    }
    if visibility then sequences[#children] = total end
  end

  if #children == 0 and (not visibility or count == 0) then
    children[1] = { comp = ui.label, props = { text = "(no messages yet)", style = { text_hl = "@comment" } } }
  end

  local column = {gap = 1}
  if visibility then
    column.content_visibility, column.visibility, column.sequences = "auto", visibility, sequences
  end
  return {comp = ui.col, props = column, children = children}
end

return M
