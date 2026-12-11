-- The panel shell (roadmap R5, reworked onto fibrous ui.container): ONE
-- docked pane, ONE fibrous mount, one component tree. The pane renders the
-- canvas into its OWN buffer (`render = "buffer"`), so there is no covering
-- float over the dock —
--
--   row
--   ├── col (grow)
--   │   ├── LastPrompt (fixed strip above the scroller)
--   │   ├── container (grow, scroll)  ← the transcript, in its OWN buffer
--   │   └── Prompt (status row + text_input subwin)
--   └── col (sidebar_width) — Sidebar, inline in the root canvas
--
-- The transcript container is fibrous's multi-buffer boundary: its entries
-- flush into a dedicated buffer shown in a natively-scrolling float, with its
-- own interaction layer (tool-call toggles, hover) wired by the subwin
-- manager — the shell never touches any of that. What the shell DOES own:
-- panel keymaps, follow-mode autoscroll, and teardown/origin restore.

local mount = require("fibrous.inline.mount")
local ui = require("fibrous.inline.components")

local TranscriptView = require("weave.view.transcript")
local Transcript = TranscriptView.Transcript
local LastPrompt = require("weave.view.last_prompt")
local Prompt = require("weave.view.prompt").Prompt
local SidebarView = require("weave.view.sidebar")
local Sidebar = SidebarView.Sidebar
local Config = require("weave.config")
local Keys = require("weave.keys")
local Theme = require("weave.view.theme")

local M = {}

--- The default ;;<n> answer: pop the HEAD permission and respond with its
--- n-th option (as numbered in the sidebar). Pop-then-respond — respond only
--- talks to the agent; queue management is ours (see the store's queue note).
--- @param store weave.store.SessionStore
--- @return fun(index: integer)
local function default_permission_answer(store)
  return function(index)
    local head = store:get_permission()
    if not head then
      return
    end
    local opt = head.request.options and head.request.options[index]
    if not opt then
      return
    end
    store:pop_permission()
    head.respond(opt.optionId)
  end
end

--- The panel component: a pure function of its props (everything stateful
--- lives in the store/prefs; the on_create hooks are fibrous's creation-time
--- escape hatches handing the shell the transcript float and input buffer).
local function Panel(ctx, props)
  local locked = require("weave.view.use_store")(ctx, props.prefs).follow
  return {
    comp = ui.row,
    props = {},
    children = {
      {
        comp = ui.col,
        props = { grow = 1 },
        children = {
          { comp = LastPrompt, memo = true, props = {
            store = props.store, transcript = props.transcript, visibility = props.visibility, locked = locked,
          } },
          {
            comp = ui.container,
            -- Vertical-only: the transcript wraps to its width and never scrolls
            -- sideways, so a stray horizontal scroll (visual mode reaching a
            -- padded line's trailing newline) can't drift the content right.
            -- The visibility model restores logical item + row on remeasurement.
            -- A second keyed reanchor would move the viewport again after paint.
            props = { grow = 1, scroll_x = false, widget_mode_opaque = true, anchor = not locked and not props.visibility,
              on_create = props.on_transcript_create },
            children = {
              { comp = Transcript, props = { store = props.store, prefs = props.prefs, visibility = props.visibility, base_dir = props.base_dir } },
            },
          },
          {
            comp = Prompt,
            props = {
              store = props.store,
              height = props.prompt_height,
              locked = locked, width = props.width - props.sidebar_width,
              on_review_permission = props.on_review_permission,
              on_submit = props.on_submit,
              on_steer = props.on_steer,
              on_interrupt_and_send = props.on_interrupt_and_send,
              session = props.session,
              on_create = props.on_prompt_create,
            },
          },
          props.sidebar_width == 0 and { comp = SidebarView.OverviewButton, props = props } or nil,
        },
      },
      props.sidebar_width > 0 and {
        comp = Sidebar,
        props = {
          sidebar_width = props.sidebar_width,
          store = props.store,
          prefs = props.prefs,
          session = props.session,
          session_settings = props.session_settings,
          on_details = props.on_session_details,
          on_overview = props.on_overview,
        },
      } or nil,
    },
  }
end

--- @class weave.view.PanelHandle
--- @field bufnr integer       the root canvas buffer (sidebar/prompt keymaps live here)
--- @field winid integer       the mount's root float
--- @field host_winid integer  the docked native pane
--- @field transcript { bufnr: integer, winid: integer }  the transcript container's buffer and float
--- @field width integer         resolved panel width (opts, else Config.view)
--- @field sidebar_width integer resolved sidebar width (post half-panel clamp)
--- @field prompt_height integer resolved prompt height
--- @field visibility? table  opt-in viewport model; nil in button mode
--- @field focus_prompt fun()
--- @field close fun()
--- @field is_open fun(): boolean

--- Open the panel.
--- @param opts { store: weave.store.SessionStore, prefs: weave.settings.Store, session?: table, session_settings?: weave.settings.Store, on_submit?: fun(text: string), on_steer?: fun(text: string, entry?: table), on_interrupt_and_send?: fun(text: string, entry?: table), on_cancel?: fun(), on_permission?: fun(index: integer), on_cycle_permission_mode?: fun(), on_pick_model?: fun(), on_pick_mode?: fun(), on_restore_picker?: fun(), on_sessions?: fun(), on_session_details?: fun(), width?: integer, sidebar_width?: integer, prompt_height?: integer, content_visibility?: "button"|"auto" }
--- @return weave.view.PanelHandle handle
function M.open(opts)
  local store = opts.store
  local prefs = opts.prefs
  local on_submit = opts.on_submit or function(_) end
  local on_steer = opts.on_steer or function(_) end
  local on_cancel = opts.on_cancel or function() end
  local on_permission = opts.on_permission or default_permission_answer(store)
  local on_cycle = opts.on_cycle_permission_mode or function()
    require("weave.permissions").for_store(store).cycle()
  end
  local on_pick_model = opts.on_pick_model or function() end
  local on_pick_mode = opts.on_pick_mode or function() end
  local on_restore_picker = opts.on_restore_picker or function() end
  local on_sessions = opts.on_sessions or function() end

  -- Geometry: a per-open opt wins, else the configured default (Config.view).
  local width = opts.width or Config.view.width
  local sidebar_size = opts.sidebar_width or Config.view.sidebar_width
  local function sidebar_at(cols)
    if cols < Config.view.sidebar_min_width then return 0 end
    return math.min(sidebar_size, math.floor(cols / 2))
  end
  local prompt_height = opts.prompt_height or Config.view.prompt_height

  local function open_overview()
    return SidebarView.open_overview({
      store = store, prefs = prefs, session = opts.session,
      session_settings = opts.session_settings, on_details = opts.on_session_details,
    })
  end

  local origin_win = vim.api.nvim_get_current_win()

  -- Filled by the on_create hooks during the mount's first (synchronous)
  -- flush; the buffers persist for the panel's lifetime.
  local history_mode = opts.content_visibility or Config.view.content_visibility
  local visibility = history_mode == "auto" and
    require("fibrous.inline.visibility").new({estimate = 3, gap = 1, tail = prefs.state.follow})
  local transcript = {}
  local input_bufnr

  local panel_props = {
    width = width,
    base_dir = opts.session and opts.session.permissions and opts.session:permissions().project_root() or vim.fn.getcwd(),
    visibility = visibility,
    transcript = transcript,
    store = store,
    prefs = prefs,
    sidebar_width = sidebar_at(width),
    prompt_height = prompt_height,
    on_submit = on_submit,
    on_steer = on_steer,
    on_interrupt_and_send = opts.on_interrupt_and_send,
    on_session_details = opts.on_session_details,
    on_overview = open_overview,
    on_review_permission = function() TranscriptView.open_permission(store) end,
    session = opts.session,
    session_settings = opts.session_settings,
    on_transcript_create = function(bufnr, winid)
      transcript.bufnr, transcript.winid = bufnr, winid
      Theme.apply_surface(winid, Theme.PANEL_HL)
      vim.b[bufnr].weave_transcript = true
      if visibility then
        visibility:bind(winid)
      end
    end,
    on_prompt_create = function(bufnr)
      input_bufnr = bufnr
    end,
  }
  local app = mount.split(Panel, panel_props, {
    split = { direction = "vertical", position = "right", size = width },
    -- render into the pane's own buffer rather than under a covering float:
    -- one fewer window in the layout (measured: 5 -> 4), and a resize
    -- relayouts the canvas instead of moving a float vim already redrew.
    render = "buffer",
    mode = "fixed",
    -- Entry actions route independently of Enter/click activation: peek works
    -- on every entry; folding works across the tool header and body.
    keys = vim.list_extend(Keys.lhs_list("peek"), Keys.lhs_list("toggle_tool_call")),
  })

  Theme.apply_surface(app.host_winid, Theme.PANEL_HL)

  local group = vim.api.nvim_create_augroup("WeavePanel_" .. app.host_winid, { clear = true })
  local closing = false
  local open = true
  local unsubscribe_store, unsubscribe_prefs

  local handle = {}
  local function resize()
    if not open or not vim.api.nvim_win_is_valid(app.host_winid) then return end
    local cols = vim.api.nvim_win_get_width(app.host_winid)
    handle.width, handle.sidebar_width = cols, sidebar_at(cols)
    if cols ~= panel_props.width then
      panel_props = vim.tbl_extend("force", panel_props, { width = cols, sidebar_width = handle.sidebar_width })
      app.set_props(panel_props)
    end
  end
  resize()
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, { group = group, callback = resize })

  local function close()
    if closing then
      return
    end
    closing = true
    open = false
    -- Focus etiquette: pull focus back to the origin window only when the
    -- user is actually IN the panel. A close triggered from elsewhere — the
    -- session modal's ✕, stop() reaching a panel in another tab — must not
    -- steal focus from wherever the user is.
    local cur = vim.api.nvim_get_current_win()
    local cur_buf = vim.api.nvim_win_get_buf(cur)
    local had_focus = cur == app.winid
      or cur == app.host_winid
      or cur == transcript.winid
      or cur_buf == app.bufnr
      or cur_buf == transcript.bufnr
      or cur_buf == input_bufnr
    unsubscribe_store()
    unsubscribe_prefs()
    if visibility then visibility:close() end
    pcall(vim.api.nvim_del_augroup_by_id, group)
    -- One unmount tears the whole tree down, innermost first (fibrous walks
    -- any stranded focus out level by level).
    app.unmount()
    if had_focus and vim.api.nvim_win_is_valid(origin_win) then
      pcall(vim.api.nvim_set_current_win, origin_win)
    end
  end

  -- Keep the last screenful in view. Moving the cursor among its controls is
  -- fine, including the buttons on a pending permission request.
  local scroll_pending = false
  local function pin()
    local win = transcript.winid
    if not open or not prefs.state.follow or not vim.api.nvim_win_is_valid(win) then return end
    local last = vim.api.nvim_buf_line_count(transcript.bufnr)
    local height = vim.api.nvim_win_get_height(win)
    local top = math.max(1, last - height + 1)
    if vim.fn.getwininfo(win)[1].topline ~= top then
      vim.api.nvim_win_call(win, function()
        local view = vim.fn.winsaveview()
        if view.lnum < top then view.lnum, view.col = last, 0 end
        view.topline = top
        vim.fn.winrestview(view)
      end)
    end
    if visibility and (not visibility.tail or visibility.top ~= top - 1 or visibility.height ~= height) then
      visibility:refresh()
    end
  end
  local function schedule_pin()
    if scroll_pending or not open or not prefs.state.follow then return end
    scroll_pending = true
    vim.schedule(function()
      scroll_pending = false
      pin()
    end)
  end
  vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized" }, {
    group = group, callback = function(ev)
      local win = transcript.winid
      if tonumber(ev.match) == win or vim.v.event[tostring(win)] or vim.tbl_contains(vim.v.event.windows or {}, win) then
        schedule_pin()
      end
    end,
  })
  vim.api.nvim_buf_attach(transcript.bufnr, false, {
    on_lines = function(_, _, _, _, old_end, new_end)
      if not open then return true end
      if old_end ~= new_end then schedule_pin() end
    end,
  })
  local original_scrolloff = vim.api.nvim_get_option_value("scrolloff", { win = transcript.winid, scope = "local" })
  local function set_lock(locked)
    vim.wo[transcript.winid].scrolloff = locked and 0 or original_scrolloff
    if locked then
      if not visibility then store:follow_window() end
      schedule_pin()
    end
  end
  local function reveal(sequence)
    -- A collected transcript measures group headers and visible members.
    visibility:reveal(visibility.entry_indices and visibility.entry_indices[sequence] or sequence)
  end
  -- Only CONTENT growth follows. Snapshots are immutable (mutations reassign
  -- fields with fresh tables), so reference checks tell content mutations
  -- (entries, tool-call updates) apart from visibility ones (expanded,
  -- permission queue) — toggling a fold must not yank the cursor off the
  -- header the user just pressed.
  local followed = store.state
  unsubscribe_store = store:subscribe(function(state)
    local content = state.entries ~= followed.entries or state.tool_calls ~= followed.tool_calls
    local request = state.reveal_request
    local jump = visibility and request and request ~= followed.reveal_request
    followed = state
    if jump and not prefs.state.follow then reveal(request.sequence) end
    if prefs.state.follow and (content or state.window_end) then
      -- Slide the transcript's tail window forward as content arrives. Only
      -- while following (view pinned to the bottom): the entries that fall out
      -- the top are off-screen, so the collapse is invisible. Scrolled up, we
      -- leave the window frozen so history under the reader never shifts.
      -- follow_window is a store mutation; its re-entrant notify sees no content
      -- change (same entries table) and is change-guarded, so it can't loop.
      if not visibility then store:follow_window() end
    end
  end)
  local was_following = prefs.state.follow
  set_lock(was_following)
  unsubscribe_prefs = prefs:subscribe(function(state)
    if state.follow ~= was_following then
      was_following = state.follow
      set_lock(state.follow)
    end
  end)

  if visibility and store.state.reveal_request and not prefs.state.follow then
    reveal(store.state.reveal_request.sequence)
  end

  -- ── Panel keymaps ───────────────────────────────────────────────────────
  -- Applied to every panel buffer — the root canvas, the transcript
  -- container, the prompt input — so the chords work wherever the user is.
  -- Each action's key(s) come from Config.keys, through weave.keys.
  local function apply_maps(bufnr)
    Keys.map(bufnr, "toggle_thoughts", function()
      prefs:toggle("show_thoughts")
    end)
    Keys.map(bufnr, "toggle_diffs", function()
      prefs:toggle("show_diffs")
    end)
    Keys.map(bufnr, "toggle_conceal", function()
      prefs:toggle("conceal_markdown")
    end)
    Keys.map(bufnr, "toggle_follow", function()
      prefs:toggle("follow")
    end)
    Keys.map(bufnr, "open_settings", function()
      require("weave.view.settings_window").open({ view = prefs, session = opts.session_settings })
    end)
    Keys.map(bufnr, "open_overview", open_overview)
    Keys.map(bufnr, "cycle_permission_mode", on_cycle)
    Keys.map(bufnr, "pick_model", on_pick_model)
    Keys.map(bufnr, "pick_mode", on_pick_mode)
    Keys.map(bufnr, "restore_session", on_restore_picker)
    Keys.map(bufnr, "sessions", on_sessions)
    Keys.map(bufnr, "expand_all", function()
      store:set_all_expanded(true)
    end)
    Keys.map(bufnr, "collapse_all", function()
      store:set_all_expanded(false)
    end)
    Keys.map(bufnr, "cancel", on_cancel)
    Keys.map_permissions(bufnr, on_permission)
  end
  apply_maps(app.bufnr)
  if transcript.bufnr then
    apply_maps(transcript.bufnr)
  end
  if input_bufnr then
    apply_maps(input_bufnr)
  end

  -- Closing the dock pane (:q, <C-w>q) closes the panel. The mount already
  -- tears ITSELF down on the pane's close; this restores origin focus and
  -- flips is_open. Deferred: windows can't close mid-WinClosed.
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = tostring(app.host_winid),
    callback = function()
      vim.schedule(close)
    end,
  })

  local function focus_prompt()
    if input_bufnr then
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == input_bufnr then
          vim.api.nvim_set_current_win(win)
          return
        end
      end
    end
    if vim.api.nvim_win_is_valid(app.winid) then
      vim.api.nvim_set_current_win(app.winid)
    end
  end

  -- Opened from `-u init` (the demo, a user's config), a focus grab NOW gets
  -- silently undone: startup re-enters the first window after init sourcing
  -- with autocmds suppressed, stranding the prompt's _focus style ON with the
  -- cursor elsewhere. Defer past startup — the grab then fires real
  -- WinEnter/WinLeave and sticks.
  if vim.v.vim_did_enter == 1 then
    focus_prompt()
  else
    vim.api.nvim_create_autocmd("VimEnter", {
      group = group,
      once = true,
      callback = function()
        vim.schedule(function()
          if open then
            focus_prompt()
          end
        end)
      end,
    })
  end

  handle = vim.tbl_extend("force", handle, {
    bufnr = app.bufnr,
    winid = app.winid,
    host_winid = app.host_winid,
    transcript = transcript,
    visibility = visibility,
    prompt_height = prompt_height,
    focus_prompt = focus_prompt,
    close = close,
    is_open = function()
      return open
    end,
  })
  return handle
end

return M
