-- Public entrypoint: setup() + the panel/session lifecycle. Active sessions
-- live in the registry — editor-global, several at once, possibly on
-- DIFFERENT providers. Each TABPAGE has its own selected session and its own
-- panel; toggle shows the tab's selection (starting a session on first use).
-- Sessions outlive panels: closing the dock keeps the conversation running,
-- reopening binds the same store. stop() is the full shutdown.

local AgentInstance = require("weave.acp.agent_instance")
local Config = require("weave.config")
local Logger = require("weave.utils.logger")
local Panel = require("weave.view.panel")
local Registry = require("weave.registry")
local SessionDetails = require("weave.view.session_details")
local SessionModal = require("weave.view.session_modal")
local SessionSource = require("weave.session_source")

local M = {}

--- Open panels by tabpage handle. `opts` keeps the geometry the panel was
--- opened with, so a session swap in the same tab reopens at the same size.
--- @type table<integer, { handle: weave.view.PanelHandle, key: integer, opts: table }>
local panels = {}

--- The get_instance injection last handed to open(), reused by the modal's
--- new-session/load-saved flows — specs and the demo script the agent ONCE
--- and every later session stays scripted. nil = the real AgentInstance.
--- @type function|nil
local injected_get_instance = nil

--- The current tab's open panel, pruning a stale record (dock closed via :q).
--- @return { handle: weave.view.PanelHandle, key: integer, opts: table }|nil
local function tab_panel()
  local tab = vim.api.nvim_get_current_tabpage()
  local p = panels[tab]
  if p and p.handle.is_open() then
    return p
  end
  panels[tab] = nil
  return nil
end

--- Bind `entry` to a panel in the current tab.
--- @param entry weave.registry.Entry
--- @param opts { width?: integer, sidebar_width?: integer, prompt_height?: integer }
local function open_panel(entry, opts)
  local panel_opts = entry.session:view_handlers()
  panel_opts.store = entry.session:get_store()
  panel_opts.prefs = entry.prefs
  -- The sidebar's Pending-flush section reads this session's unsent-edits
  -- window and flushes to it, so the panel carries the session itself, not
  -- just its projections.
  panel_opts.session = entry.session
  panel_opts.session_settings = require("weave.settings").for_session(entry.session)
  panel_opts.width = opts.width
  panel_opts.sidebar_width = opts.sidebar_width
  panel_opts.prompt_height = opts.prompt_height
  panel_opts.on_sessions = function()
    M.sessions()
  end
  panel_opts.on_session_details = function()
    SessionDetails.open({ session = entry.session })
  end
  panels[vim.api.nvim_get_current_tabpage()] = {
    handle = Panel.open(panel_opts),
    key = entry.key,
    opts = opts,
  }
end

--- Make `entry` the current tab's session: select it and (re)bind the tab's
--- panel to it, keeping the geometry the panel was opened with.
--- @param entry weave.registry.Entry
local function select_session(entry)
  local tab = vim.api.nvim_get_current_tabpage()
  local p = tab_panel()
  local opts = p and p.opts or {}
  Registry.select(entry.key)
  if p then
    if p.key == entry.key then
      return
    end
    p.handle.close()
    panels[tab] = nil
  end
  open_panel(entry, opts)
end

--- Open an already-managed Session without creating or restarting it.
--- @param key integer
--- @return boolean
function M.open_session(key)
  local entry = Registry.get(key)
  if not entry or entry.closing then return false end
  select_session(entry)
  return true
end

--- vim.ui.select over the configured providers (● marks the default).
--- @param on_picked fun(provider: string)
local function pick_provider(on_picked)
  local names = vim.tbl_keys(Config.acp_providers)
  table.sort(names)
  vim.ui.select(names, {
    prompt = "Provider:",
    format_item = function(name)
      local cfg = Config.acp_providers[name]
      local marker = name == Config.provider and "● " or "  "
      return marker .. (cfg and cfg.name or name) .. " (" .. name .. ")"
    end,
  }, function(choice)
    if choice then
      on_picked(choice)
    end
  end)
end

--- vim.ui.select over the sandbox modes (● marks the one this provider
--- resolves to today). Offered at session START because that is the one
--- moment the mode is genuinely free: nothing has spawned, so there is no
--- restart to pay and no conversation to lose. If picking a mode is a
--- normal part of starting a session, most users never need a mid-session
--- toggle in either direction.
--- @param provider string
--- @param on_picked fun(mode: string)
local function pick_mode(provider, on_picked)
  local Sandbox = require("weave.sandbox")
  local cfg = Config.acp_providers[provider]
  local current = Sandbox.resolve(cfg and cfg.sandbox).mode
  local labels = {
    off = "off — no sandbox",
    on = "on — fully confined (weave tools only, sandboxed per preset)",
  }
  vim.ui.select({ "off", "on" }, {
    prompt = "Sandbox:",
    format_item = function(name)
      return (name == current and "● " or "  ") .. labels[name]
    end,
  }, function(choice)
    on_picked(choice or current)
  end)
end

--- The load-saved flow: pick a provider, list ITS saved sessions for this
--- cwd, and activate the pick into a FRESH registry entry (unlike ;;r, which
--- restores in place over the current conversation).
--- @param get_instance function|nil spec injection; defaults to AgentInstance
--- @param config_defaults? table<string, string>
local function load_saved_flow(get_instance, config_defaults)
  pick_provider(function(provider)
    local get = get_instance or AgentInstance.get_instance
    get(provider, function(client)
      vim.schedule(function()
        -- Provider-aware discovery (ACP session/list, or the Kiro filesystem
        -- fallback for providers that support loadSession but not listing);
        -- normalised and never-erroring — see SessionSource.
        SessionSource.list(client, provider, vim.fn.getcwd(), function(sessions)
          vim.schedule(function()
            if #sessions == 0 then
              Logger.notify("No saved sessions found.", vim.log.levels.INFO)
              return
            end
            local items = {}
            for _, s in ipairs(sessions) do
              local date = s.updatedAt and s.updatedAt:sub(1, 16):gsub("T", " ") or "unknown date"
              items[#items + 1] = {
                session_id = s.sessionId,
                display = string.format("%s - %s", date, s.title or "(no title)"),
              }
            end
            vim.ui.select(items, {
              prompt = "Activate saved session:",
              format_item = function(item)
                return item.display
              end,
            }, function(choice)
              if not choice then
                return
              end
              select_session(Registry.add({
                provider = provider,
                restore = choice.session_id,
                config_defaults = config_defaults,
                get_instance = get_instance,
              }))
            end)
          end)
        end)
      end)
    end)
  end)
end

-- A session closed anywhere (the modal's ✕, stop()) tears down every panel
-- showing it, in whatever tab.
Registry.on_close(function(entry)
  for tab, p in pairs(panels) do
    if p.key == entry.key then
      p.handle.close()
      panels[tab] = nil
    end
  end
end)

--- Merge user config. Config is a LIVE table other modules hold references
--- to, so merge in place — never reassign it.
--- @param opts table|nil weave.UserConfig overrides
function M.setup(opts)
  for k, v in pairs(vim.tbl_deep_extend("force", Config, opts or {})) do
    Config[k] = v
  end
  -- Plant weave's MCP tool suite into clankbox (soft dependency). Sessions
  -- also ensure this lazily, but setup-time registration makes the tools
  -- visible to shims connected before any weave session exists.
  if not (Config.tools and Config.tools.enabled == false) then
    require("weave.tools").ensure_registered()
  end
  -- Seed the permission engine: setup-source presets + the active one.
  require("weave.permissions").setup(Config.permissions)
  -- weave's own fs tools reach the agent over MCP, which strips the tool name
  -- and the "edit" kind the builtin diff rendering keys on. Register before
  -- the config-file overrides so a user spec can still replace these by name.
  require("weave.view.renderers.fs_diff").install()
  require("weave.view.renderers.diagnostics").install()
  require("weave.view.renderers.read").install()
  require("weave.view.renderers.search").install()
  require("weave.view.renderers.lsp").install()
  require("weave.view.renderers.subagent").install()
  require("weave.view.renderers.task").install()
  -- Tool-call rendering overrides. This is the config-file door onto the same
  -- registry plugins call directly (weave.view.tool_call.register), so a
  -- plugin loaded after setup can still register. Re-running setup replaces
  -- these by name rather than stacking them.
  for _, spec in ipairs(Config.tool_renderers or {}) do
    require("weave.view.tool_call").register(spec)
  end
  -- The track_edits effect (revision-log collection) must react to the
  -- global settings store even before any session exists.
  require("weave.edit_sync").init()
  vim.api.nvim_create_user_command("Weave", function(cmd)
    local sub, rest = cmd.args:match("^(%S*)%s*(.*)$")
    if sub == "sessions" then
      M.sessions()
    elseif sub == "review" then
      require("weave.review.async").action(M.review)()
    elseif sub == "checkpoint" then
      require("weave.review.async").action(M.checkpoint)()
    elseif sub == "attach" then
      M.attach(rest ~= "" and rest or nil)
    elseif sub == "flush" then
      M.flush()
    else
      M.toggle()
    end
  end, {
    desc = "Open Weave or run a session, review, checkpoint, attach or flush action",
    nargs = "*",
    complete = function(arg_lead, line)
      -- after `attach`, complete FILES; the subcommands otherwise
      if line:match("^%s*Weave%s+attach%s") then
        return vim.fn.getcompletion(arg_lead, "file")
      end
      return vim.tbl_filter(function(name)
        return vim.startswith(name, arg_lead)
      end, { "sessions", "attach", "flush", "review", "checkpoint" })
    end,
  })
end

--- Open this conversation's workspace review in its own tab.
function M.review()
  local ok, result = pcall(function()
    local view = require("weave.view.review")
    if view.current() then return view.current() end
    local source = vim.api.nvim_get_current_tabpage()
    local state = require("weave.review").for_session(Registry.selected())
    if source == vim.api.nvim_get_current_tabpage() then return view.open(state) end
  end)
  if ok then return result end
  vim.notify("weave: " .. tostring(result), vim.log.levels.ERROR)
end

--- Start a new workspace comparison at the current file and buffer contents.
function M.checkpoint()
  local review = require("weave.review")
  local ok, err = pcall(function()
    local current = require("weave.view.review").current()
    local state = current and current.state or review.for_session(Registry.selected())
    review.checkpoint(state)
    if state.view then state.view.refresh() end
  end)
  if not ok then vim.notify("weave: " .. tostring(err), vim.log.levels.ERROR); return end
  vim.notify("weave: workspace checkpoint captured")
end

--- The session selected in the current tab (nil when none is).
--- @return weave.Session|nil
function M.get_session()
  local entry = Registry.selected()
  return entry and entry.session or nil
end

--- Attach a file (an image, usually) to the NEXT prompt of the selected
--- session. With no path, asks for one.
---
--- The file is COPIED into weave's staging directory, which is bound
--- read-only into the agent sandbox — so the `file://` URI the agent receives
--- is a path it can actually open, which is the whole point under mode on
--- (see weave.attachments). Attachments belong to one message: sending clears
--- them.
--- @param path? string
function M.attach(path)
  if not path then
    vim.ui.input({ prompt = "Attach file: ", completion = "file" }, function(input)
      if input and input ~= "" then
        M.attach(input)
      end
    end)
    return
  end
  local session = M.get_session()
  if not session then
    Logger.notify("No weave session to attach to — open the panel first.", vim.log.levels.WARN)
    return
  end
  local attachment, err = require("weave.attachments").stage(path)
  if not attachment then
    Logger.notify(err or "attach failed", vim.log.levels.ERROR)
    return
  end
  session:get_store():add_attachment(attachment)
  Logger.notify(("attached %s — it rides the next prompt"):format(attachment.name), vim.log.levels.INFO)
end

--- Send everything you have pending to the current conversation, as ONE turn:
--- the edits the agent has not seen yet, and the inline comments you have
--- written but not sent. This is the flush command — bind it and stop waiting
--- for the debounce (which tutor mode no longer runs by default anyway):
---
---   vim.keymap.set("n", ";;F", require("weave").flush, { desc = "weave: flush" })
---
--- One turn, not two: the edits and the comments about them are one thought,
--- and delivering them separately makes the agent answer the diff before it
--- has read the question. Each half keeps its own delivery hook, so a wiped
--- send re-arms the edits and keeps the comments in the draft.
---
--- Comments go to weave's own session sink; a user who has REPLACED that sink
--- (`feedback.register_sink`) meant it, so they are dispatched through it
--- separately rather than being quietly rerouted into this turn.
--- @param opts { session?: table }|nil session is spec injection
--- @return boolean sent
function M.flush(opts)
  opts = opts or {}
  local session = opts.session or M.get_session()
  if not session then
    Logger.notify("No weave session to flush to — open the panel first.", vim.log.levels.WARN)
    return false
  end

  local Feedback = require("weave.feedback")
  local msgs = {}
  local edits = require("weave.edit_sync").pending_message(session)
  if edits then
    msgs[#msgs + 1] = edits
  end

  local sent_elsewhere = false
  if not require("weave.feedback_sinks").default_is_builtin() then
    local draft = Feedback.draft()
    if draft and #draft.comments > 0 then
      sent_elsewhere = Feedback.send() == true
    end
  else
    local comments = Feedback.pending_message(session)
    if comments then
      msgs[#msgs + 1] = comments
    end
  end

  if #msgs == 0 then
    if not sent_elsewhere then
      Logger.notify("weave: nothing to flush — no unsent edits or comments", vim.log.levels.INFO)
    end
    return sent_elsewhere
  end

  if not session:send_batch(msgs) then
    -- Not ready: hand every half back its window (the edits re-arm, the
    -- comments stay in the draft) instead of dropping them on the floor.
    for _, msg in ipairs(msgs) do
      if msg.on_dropped then
        pcall(msg.on_dropped)
      end
    end
    Logger.notify("weave: the session is not ready yet — nothing was sent", vim.log.levels.WARN)
    return false
  end
  return true
end

--- Dismiss the agent's annotation under the cursor — "read it, done with it".
--- With nothing under the cursor, says so rather than guessing at which of
--- them you meant.
---
--- Bind it yourself; weave sets no global keymaps of its own:
---   vim.keymap.set("n", ";;x", require("weave").dismiss_annotation)
--- @return boolean dismissed
function M.dismiss_annotation()
  local Annotations = require("weave.annotations")
  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  if not Annotations.dismiss_at(bufnr, lnum) then
    Logger.notify("no agent annotation here", vim.log.levels.INFO)
    return false
  end
  return true
end

--- Dismiss every annotation, or every one on the current file.
--- @param opts { buffer?: boolean }|nil
function M.dismiss_annotations(opts)
  opts = opts or {}
  local Annotations = require("weave.annotations")
  local path = opts.buffer and vim.api.nvim_buf_get_name(0) or nil
  local n = #Annotations.list({ path = path })
  Annotations.clear({ path = path })
  Logger.notify(("dismissed %d annotation(s)"):format(n), vim.log.levels.INFO)
end

--- Whether the current tab has an open panel.
--- @return boolean
function M.is_open()
  return tab_panel() ~= nil
end

--- Create, register and asynchronously start a Session. Background by default:
--- no selection, panel or provider picker. With open=true, select it for this
--- tab and open/rebind its panel. Closing the panel does not stop the session.
--- @param opts { provider?: string, config_defaults?: table<string, string>, permissions?: table, parent?: weave.Session, agent_sandbox_mode?: string, restore?: string, open?: boolean, get_instance?: function }|nil
--- @return weave.Session session
function M.new_session(opts)
  opts = opts or {}
  local parent = opts.parent and Registry.entry_for(opts.parent)
  if opts.parent and not parent then error("parent session is not managed", 0) end
  injected_get_instance = opts.get_instance or injected_get_instance
  local entry = Registry.add({
    parent_key = parent and parent.key, permissions = opts.permissions,
    provider = opts.provider, config_defaults = opts.config_defaults,
    get_instance = opts.get_instance, restore = opts.restore,
    agent_sandbox_mode = opts.agent_sandbox_mode,
  })
  if opts.open then select_session(entry) end
  return entry.session
end

--- Open the panel for the current tab's selected session (starting and
--- selecting a new one when the tab has none); focuses the prompt if already
--- open.
--- @param opts { provider?: string, config_defaults?: table<string, string>, permissions?: table, agent_sandbox_mode?: string, get_instance?: function, width?: integer, sidebar_width?: integer, prompt_height?: integer }|nil
---   provider/config_defaults/get_instance apply only when a session is created.
function M.open(opts)
  opts = opts or {}
  local p = tab_panel()
  if p then
    p.handle.focus_prompt()
    return
  end

  injected_get_instance = opts.get_instance or injected_get_instance

  local entry = Registry.selected()
  if not entry then
    entry = Registry.add({
      provider = opts.provider, config_defaults = opts.config_defaults, get_instance = opts.get_instance,
      permissions = opts.permissions, agent_sandbox_mode = opts.agent_sandbox_mode,
    })
    Registry.select(entry.key)
  end
  open_panel(entry, opts)
end

--- Close the current tab's panel; the session keeps running.
function M.close()
  local p = tab_panel()
  if p then
    p.handle.close()
    panels[vim.api.nvim_get_current_tabpage()] = nil
  end
end

--- @param opts table|nil see open()
function M.toggle(opts)
  if M.is_open() then
    M.close()
  else
    M.open(opts)
  end
end

--- Open the session modal for the current tab: every active session, this
--- tab's selection, per-row close, and the new/load-saved flows.
--- @param opts { config_defaults?: table<string, string>, get_instance?: function }|nil get_instance is spec injection
---   for the new-session and load-saved flows.
--- @return weave.view.SessionModalHandle handle
function M.sessions(opts)
  opts = opts or {}
  local get_instance = opts.get_instance or injected_get_instance
  return SessionModal.open({
    on_select = select_session,
    -- a row's ⓘ: full details for THAT session, current or not; its Open in
    -- panel action is the same selection the row's <CR> performs
    on_details = function(entry)
      SessionDetails.open({
        session = entry.session,
        on_open = function()
          select_session(entry)
        end,
      })
    end,
    on_new = function()
      pick_provider(function(provider)
        pick_mode(provider, function(mode)
          M.new_session({
            provider = provider, config_defaults = opts.config_defaults, get_instance = get_instance, open = true,
            permissions = opts.permissions, agent_sandbox_mode = mode,
          })
        end)
      end)
    end,
    on_load_saved = function()
      load_saved_flow(get_instance, opts.config_defaults)
    end,
  })
end

--- Full shutdown: close every session — the on_close hook takes each
--- session's panels (in every tab) down with it.
function M.stop()
  for _, entry in ipairs(Registry.list()) do
    Registry.close(entry.key)
  end
end

return M
