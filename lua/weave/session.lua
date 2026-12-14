-- A Session: one conversation with an ACP agent. Owns the store, the live
-- ACP client + session id, and all turn/queue/steer/cancel/config logic —
-- ported from agentic's reactive/session.lua. It does NOT own a view: the
-- panel binds to this session's store and forwards user actions through
-- view_handlers().
--
--   AgentInstance (spawn/reuse client)
--     → create_session(bridge handlers)        -- agent → store
--     → store is the single source of truth    -- store → panel projections
--     → submit/steer/cancel                    -- user (via the panel) → agent
--
-- Session restore is ACP-native only (session/list + session/load), matching
-- upstream agentic's final shape: providers without listing support get a
-- notify from the client's capability check — there is no local persistence
-- fallback to fall back to.

local AcpBridge = require("weave.acp_bridge")
local AgentInstance = require("weave.acp.agent_instance")
local Config = require("weave.config")
local FileSystem = require("weave.utils.file_system")
local Logger = require("weave.utils.logger")
local SessionConfig = require("weave.session_config")
local SessionSource = require("weave.session_source")
local SessionStore = require("weave.session_store")

--- A selectable session option (model or mode), normalised across the Kiro
--- legacy shape (models/modes) and the ACP standard (configOptions).
--- @class weave.session.Option
--- @field id string Value sent to the agent
--- @field label string Human label for the picker
--- @field description? string Provider description of this value

--- One selectable config kind captured at session creation: the Kiro legacy
--- pair (model/mode) or ANY ACP configOption category (model, mode,
--- thought_level, ...). `set(id)` knows whether to call set_model/set_mode
--- (Kiro) or set_config_option (ACP).
--- @class weave.session.ConfigKind
--- @field id string Provider field id (legacy: "model" or "mode")
--- @field category? string ACP category, used to order dependent defaults
--- @field key string UI key: unique category or provider field id
--- @field label string human label for the kind ("Model", "Thinking effort")
--- @field description? string Provider description of this field
--- @field current? string
--- @field available weave.session.Option[]
--- @field set fun(id: string, cb: fun(ok: boolean, response?: table)): nil

--- @class weave.Session
--- @field _store weave.store.SessionStore
--- @field _client? table ACPClient (or an injected double)
--- @field _unsubscribe_auth? fun()
--- @field _session_id? string
--- @field _provider_name string
--- @field _config_defaults table<string, string> Per-session overrides of provider session_defaults
--- @field _get_instance fun(provider: string, on_ready: fun(client: table)): table|nil
--- @field _turn_active boolean Whether a prompt turn is currently in flight
--- @field _steer_queue weave.session.Message[] Messages to send once a steered turn ends as cancelled, in arrival order (never a scalar slot: two interruptions can land on one dying turn)
--- @field _active_tools table<string, boolean> Outstanding ACP calls in this turn only
--- @field _delivery_order integer Arrival order shared by priority prompts and internal sends
--- @field _cancelling boolean A cancel is already in flight for the current turn
--- @field _restoring boolean Whether a session/load history replay is in flight
--- @field _steered_session? string ACP session id already given the mode-on steering note
--- @field _config table<string, weave.session.ConfigKind> by category key
--- @field _config_order string[] category keys in capture order
local Session = {}
Session.__index = Session

--- @param opts { provider?: string, config_defaults?: table<string, string>, permissions?: table, permission_base?: table, agent_sandbox_mode?: string, get_instance?: function }|nil
---   get_instance is injectable so specs can script the client; defaults to
---   AgentInstance.get_instance (spawn or reuse the provider process).
--- @return weave.Session session
function Session:new(opts)
  opts = opts or {}
  local session = setmetatable({
    _store = SessionStore:new(),
    _event_listeners = {},
    _client = nil,
    _session_id = nil,
    _provider_name = opts.provider or Config.provider,
    _config_defaults = vim.deepcopy(opts.config_defaults or {}),
    _permissions = require("weave.permissions").new(opts.permissions, opts.permission_base),
    _get_instance = opts.get_instance or AgentInstance.get_instance,
    _agent_sandbox_mode = opts.agent_sandbox_mode,
    _turn_active = false,
    _steer_queue = {},
    _active_tools = {},
    _delivery_order = 0,
    _cancelling = false,
    _restoring = false,
    _config = {},
    _config_order = {},
  }, Session)
  require("weave.permissions").bind(session._store, session._permissions)
  -- A drain held back by an in-progress edit (dequeue_prompt refuses while
  -- the edited entry is at the head) resumes here: when the box releases (or
  -- moves to another entry), pick the queue back up. Deferred so the drain
  -- never runs inside another mutation's notify.
  local prev_editing
  session._store:subscribe(function(state)
    local now = state.editing_queued
    if now ~= prev_editing then
      prev_editing = now
      vim.schedule(function()
        session:_maybe_steer()
        session:_drain_queue()
      end)
    end
  end)
  return session
end

--- Observe lifecycle boundaries independently of UI activity status.
function Session:subscribe_events(fn)
  self._event_listeners[#self._event_listeners + 1] = fn
  return function()
    for i, value in ipairs(self._event_listeners) do
      if value == fn then table.remove(self._event_listeners, i); break end
    end
  end
end

function Session:_emit(kind, payload)
  payload = payload or {}
  payload.kind, payload.session = kind, self
  for _, fn in ipairs({ unpack(self._event_listeners) }) do
    local ok, err = pcall(fn, payload)
    if not ok then Logger.debug("session event listener failed", err) end
  end
end

--- This session's permission engine (preset, overrides and grants).
function Session:permissions()
  return self._permissions
end

--- The store backing this session; the panel binds to it.
--- @return weave.store.SessionStore
function Session:get_store()
  return self._store
end

--- Whether the ACP session is up (client connected + session created).
--- @return boolean
function Session:is_ready()
  return self._client ~= nil and self._session_id ~= nil
end

--- The ACP client behind this session, for callers that need to read the
--- provider's capabilities (e.g. loadSession before an agent restart).
--- @return weave.acp.ACPClient|nil
function Session:client()
  return self._client
end

--- The live ACP session id, or nil before session/new has answered.
--- @return string|nil
function Session:session_id()
  return self._session_id
end

--- The callback table wiring a panel's user actions to this session.
--- @return table callbacks panel.open-compatible
function Session:view_handlers()
  return {
    on_submit = function(text)
      return self:submit(text, true)
    end,
    on_steer = function(text, entry)
      return self:steer(text, true, entry)
    end,
    on_interrupt_and_send = function(text, entry)
      return self:interrupt_and_send(text, true, entry)
    end,
    on_cancel = function()
      self:cancel()
    end,
    on_permission = function(index)
      self:respond_permission(index)
    end,
    on_cycle_permission_mode = function()
      self:cycle_permission_mode()
    end,
    on_pick_model = function()
      self:show_config_picker("model")
    end,
    on_pick_mode = function()
      self:show_config_picker("mode")
    end,
    on_restore_picker = function()
      self:show_restore_picker()
    end,
  }
end

--- Cycle the active permission preset (editor-global, weave.permissions) and
--- notify. Kept under the historical action name: ;;p used to cycle the
--- session-level permission MODE, which the presets re-encode.
function Session:cycle_permission_mode()
  local preset = self._permissions.cycle()
  Logger.notify("Permission preset: " .. (preset.label or preset.name), vim.log.levels.INFO)
end

--- Connect to the provider and create the ACP session — or, with
--- opts.restore, LOAD that saved session instead (activating a saved
--- conversation into a fresh Session: same connect, session/load in place of
--- session/new). Status is "busy" until the session is ready.
--- @param opts { restore?: string }|nil restore = saved ACP session id
function Session:start(opts)
  local restore = opts and opts.restore
  local config = self:_reset_config_session(not restore)
  self._store:set_status("busy")

  local client = self._get_instance(self._provider_name, function(c)
    vim.schedule(function()
      if self._config_session == config and not config.closed then self:_on_client_ready(c, restore) end
    end)
  end, { sandbox_mode = self._agent_sandbox_mode })

  if not client then
    self._store:set_status("idle")
    self._store:append_entry({
      kind = "agent",
      text = "⚠️ Could not start provider '" .. self._provider_name .. "'.",
    })
    return
  end

  self._client = client
  -- Sign-in may be required before session/new can succeed. Listen for the
  -- lifetime of this connection, across conversation resets and restores.
  if self._unsubscribe_auth then self._unsubscribe_auth() end
  if client.subscribe_auth_status then
    self._unsubscribe_auth = client:subscribe_auth_status(function(status)
      self._store:set_auth_status(status)
    end)
  end
end

--- @private
--- @param client table
--- @param restore string|nil saved session id to load instead of creating
function Session:_on_client_ready(client, restore)
  if client.sandbox_mode then self._permissions.set_mode(client.sandbox_mode) end
  if client.state == "error" or client.state == "disconnected" then
    self._store:set_status("idle")
    self._store:append_entry({
      kind = "agent",
      text = "⚠️ Failed to connect to " .. self._provider_name .. ".",
    })
    return
  end

  -- Activating a saved session: _client is already set (start() assigned it
  -- before this scheduled callback ran), so restore() has all it needs.
  if restore then
    return self:restore(restore)
  end

  local config = self._config_session
  client:create_session(self:_build_handlers(), function(response, err)
    vim.schedule(function()
      if self._config_session ~= config or config.closed then return end
      self._store:set_status("idle")

      if err or not response then
        self._store:append_entry({
          kind = "agent",
          text = "⚠️ Session creation failed: " .. (err and (err.detail or err.message) or "unknown"),
        })
        return
      end

      self._session_id = response.sessionId
      Logger.debug("session ready " .. response.sessionId)
      self:_adopt_config(response)
      self:_publish_meta()
      config:activate()
      self:_conversation_ready()
    end)
  end, self:_resolve_mcp_servers())
end

--- A conversation just became ready — first start, /new, or restore. The
--- briefs layer re-establishes what THIS conversation should be told (a
--- non-default agent brief is words in a conversation, and this one has
--- heard none of them). Soft: bare Session-shaped doubles in specs need no
--- briefs machinery behind them.
--- @private
function Session:_conversation_ready()
  self:_emit("ready")
  pcall(function()
    require("weave.briefs").on_conversation_ready(self)
  end)
end

--- Surface session metadata in the sidebar: provider display name from
--- config, agent name+version from the client, model/mode from the captured
--- config.
--- @private
function Session:_publish_meta()
  local provider_cfg = Config.acp_providers[self._provider_name]
  local agent_info = self._client.agent_info
  local agent = agent_info and agent_info.name or self._provider_name
  if agent_info and agent_info.version then
    agent = agent .. " v" .. agent_info.version
  end
  self._store:set_meta({
    provider = provider_cfg and provider_cfg.name or self._provider_name,
    agent = agent,
    model = self._config.model and self._config.model.current,
    mode = self._config.mode and self._config.mode.current,
    session_id = self._session_id,
  })
end

--- The selectable config kinds captured from the session, in capture order —
--- the details window's editable fields. Live ConfigKind references: `current`
--- tracks set_config successes.
--- @return weave.session.ConfigKind[]
function Session:config_kinds()
  local out = {}
  for _, key in ipairs(self._config_order) do
    out[#out + 1] = self._config[key]
  end
  return out
end

--- Detached, JSON-safe provider config, defaults and manual/pending intent.
--- Returns nil until start() initializes the conversation's config controller.
--- @return table|nil
function Session:config_snapshot()
  return self._config_session and self._config_session:snapshot() or nil
end

--- Apply a manual choice through the conversation's serialized config queue.
--- @param key string UI key or provider field id
--- @param id string option id to select
--- @param cb? fun(ok: boolean)
function Session:set_config(key, id, cb)
  local cfg = self._config[key] or self._config_by_id and self._config_by_id[key]
  if not cfg or not self._config_session then
    if cb then cb(false) end
    return
  end
  self._config_session:set(cfg.id, id, cb)
end

--- Reset intent and pending config writes at an ACP conversation boundary.
--- @private
--- @param defaults_enabled boolean
--- @param force_defaults? boolean Explicitly send each configured default once after restore
function Session:_reset_config_session(defaults_enabled, force_defaults)
  require("weave.tool_context").revoke(self)
  if self._on_registry_reset then self._on_registry_reset() end
  self:_emit("reset")
  if self._config_session then self._config_session:close() end
  self._config, self._config_order, self._config_by_id = {}, {}, {}
  self._config_snapshot, self._early_config_options = {}, nil
  local provider = Config.acp_providers[self._provider_name] or {}
  local config = SessionConfig.new({
    provider_defaults = provider.session_defaults,
    session_defaults = self._config_defaults,
    defaults = vim.tbl_extend("force", provider.session_defaults or {}, self._config_defaults),
    enabled = defaults_enabled,
    force_defaults = force_defaults,
    on_idle = function() self:_emit("config") end,
    on_snapshot = function(response)
      self:_capture_config(response)
      self:_publish_meta()
    end,
    on_applied = function(kind, selected)
      self:_remember_config_value(kind)
      self._store:set_meta({ [kind.key] = selected.label })
    end,
    on_error = function(kind, automatic)
      local message = "Failed to set " .. kind.label .. (automatic and " default." or ".")
      Logger.notify(message, vim.log.levels.ERROR)
    end,
  })
  self._config_session = config
  return config
end

--- Keep cached partial snapshots consistent with acknowledged writes.
--- @private
function Session:_remember_config_value(kind)
  local snapshot = self._config_snapshot
  for _, opt in ipairs(snapshot.configOptions or {}) do
    if opt.id == kind.id then opt.currentValue = kind.current end
  end
  if kind.id == "model" and snapshot.models then snapshot.models.currentModelId = kind.current end
  if kind.id == "mode" and snapshot.modes then snapshot.modes.currentModeId = kind.current end
end

--- Initial responses can be followed by notifications before our scheduled
--- creation callback runs. The latest notification wins over that response.
--- @private
function Session:_adopt_config(response)
  self:_capture_config(response)
  if self._early_config_options then
    self:_capture_config({ configOptions = self._early_config_options })
    self._early_config_options = nil
  end
end

--- Show a picker for a config kind ("model" | "mode") and apply the choice
--- via set_config.
--- @param kind "model" | "mode"
function Session:show_config_picker(kind)
  local cfg = self._config[kind]
  if not cfg or #cfg.available == 0 then
    Logger.notify("No selectable " .. kind .. " for this provider/session.", vim.log.levels.INFO)
    return
  end

  vim.ui.select(cfg.available, {
    prompt = "Select " .. kind .. ":",
    format_item = function(item)
      local marker = item.id == cfg.current and "● " or "  "
      return marker .. item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    self:set_config(kind, choice.id)
  end)
end

--- Capture provider config snapshots. Standard updates replace their field
--- list, while legacy model/mode data survives unrelated standard updates.
--- @private
function Session:_capture_config(response)
  local snapshot = self._config_snapshot
  for _, key in ipairs({ "models", "modes", "configOptions" }) do
    if response[key] ~= nil then snapshot[key] = vim.deepcopy(response[key]) end
  end
  local config, order, by_id = {}, {}, {}
  local function capture(key, kind)
    if not config[key] then order[#order + 1] = key end
    kind.key = key
    config[key], by_id[kind.id] = kind, kind
  end

  if snapshot.models then
    local available = {}
    for _, m in ipairs(snapshot.models.availableModels or {}) do
      available[#available + 1] = { id = m.modelId, label = m.name, description = m.description }
    end
    capture("model", {
      id = "model", category = "model", label = "Model",
      current = snapshot.models.currentModelId, available = available,
      set = function(id, cb)
        self._client:set_model(self._session_id, id, function(result, err) cb(not err, result) end)
      end,
    })
  end
  if snapshot.modes then
    local available = {}
    for _, m in ipairs(snapshot.modes.availableModes or {}) do
      available[#available + 1] = { id = m.id, label = m.name, description = m.description }
    end
    capture("mode", {
      id = "mode", category = "mode", label = "Mode",
      current = snapshot.modes.currentModeId, available = available,
      set = function(id, cb)
        self._client:set_mode(self._session_id, id, function(result, err) cb(not err, result) end)
      end,
    })
  end

  local counts, ids = {}, {}
  for _, opt in ipairs(snapshot.configOptions or {}) do
    if opt.id then ids[opt.id] = true end
    if opt.category then counts[opt.category] = (counts[opt.category] or 0) + 1 end
  end
  for _, opt in ipairs(snapshot.configOptions or {}) do
    local config_id = opt.id
    if type(config_id) ~= "string" then
      Logger.debug("skipping config option with no id")
    else
      -- Keep convenient category keys for model/mode pickers, but never
      -- collapse multiple independent fields that share a category.
      local key = opt.category
      if not key or key == "other" or counts[key] > 1 or (ids[key] and key ~= config_id) then key = config_id end
      local available = {}
      for _, o in ipairs(opt.options or {}) do
        available[#available + 1] = { id = o.value, label = o.name, description = o.description }
      end
      local label = opt.name
      if not label and type(opt.category) == "string" then
        label = opt.category:sub(1, 1):upper() .. opt.category:sub(2):gsub("_", " ")
      end
      capture(key, {
        id = config_id, category = opt.category, label = label or key,
        description = opt.description,
        current = opt.currentValue, available = available,
        set = function(id, cb)
          self._client:set_config_option(self._session_id, config_id, id, function(result, err) cb(not err, result) end)
        end,
      })
    end
  end
  self._config, self._config_order, self._config_by_id = config, order, by_id
  self._config_session:update(self:config_kinds())
end

--- @private
--- @return table handlers weave.acp.ClientHandlers
function Session:_build_handlers()
  local config = self._config_session
  return AcpBridge.build_handlers(self._store, {
    is_restoring = function() return self._restoring end,
    permissions = self._permissions,
    on_tool_activity = function(id, status)
      if self._config_session ~= config or config.closed or self._restoring or not self._turn_active then return end
      if status == "completed" or status == "failed" or status == "cancelled" then
        self._active_tools[id] = nil
        -- Sibling calls may already be in the same burst of ACP updates.
        local turn = self._turn_messages
        if self._store.state.queued[1] and self._store.state.queued[1].mode == "steer" then
          vim.schedule(function() if self._turn_messages == turn then self:_maybe_steer() end end)
        end
      else
        self._active_tools[id] = true
      end
    end,
    is_live = function() return self._config_session == config and not config.closed end,
    on_config_options_update = function(config_options)
      if self._config_session ~= config or config.closed then return end
      if not self._session_id then
        self._early_config_options = config_options
        return
      end
      self:_capture_config({ configOptions = config_options })
      self:_publish_meta()
    end,
  })
end

-- What the agent is told, once, when it wakes up inside the mode-on sandbox.
-- Without it the confinement is silently misleading rather than merely
-- restrictive: under bwrap, builtin WRITES fail loudly (EROFS on the
-- read-only project tmpfs) but builtin READS succeed against the empty decoy,
-- so an unsteered agent concludes the project is empty and says so with
-- confidence. Observed against a live opencode session, not hypothesised.
-- Worded to cover the seatbelt backend too, where the same reads are DENIED
-- rather than answered with nothing — a note that promised one shape would be
-- wrong on the other platform.
--
-- The words are in prompts/sandbox_steering.md (weave.prompts), read per
-- conversation rather than at require time, so editing them takes effect on
-- the next session instead of the next restart.
--- @return string|nil
local function steering_note()
  return require("weave.prompts").get("sandbox_steering")
end

--- THIS session's frozen spawn confinement — the client's, never the
--- globally selected session's.
--- @private
--- @return "on"|"off"|nil
function Session:_sandbox_mode()
  return self._client and self._client.sandbox_mode or nil
end

--- Resolve the MCP servers to hand the agent at session creation. A
--- provider's own `mcpServers` OVERRIDES the global `config.mcp_servers`
--- (not merged). Each server's env gets $NVIM (this editor's socket)
--- injected — per-server, NOT on the agent's process env (Kiro treats a set
--- $NVIM as "inside a Neovim terminal" and exits). A server already carrying
--- a socket of its own is left alone: weave's clankbox entry rides the
--- broker ($CLANKBOX_SOCKET), and handing it $NVIM too would put the raw
--- RPC socket back within the agent's reach — the exact thing the broker
--- exists to prevent.
--- @private
--- @return table[] servers
function Session:_resolve_mcp_servers()
  local provider_cfg = Config.acp_providers[self._provider_name]
  local servers = (provider_cfg and provider_cfg.mcpServers) or Config.mcp_servers or {}

  -- weave's own tool suite rides along as a clankbox entry (weave.tools),
  -- unless disabled or the user already lists a clankbox server. Appended on
  -- a copy: `servers` may be the live config table.
  if not (Config.tools and Config.tools.enabled == false) then
    local has_clankbox = false
    for _, srv in ipairs(servers) do
      if srv.name == "clankbox" then
        has_clankbox = true
        break
      end
    end
    if not has_clankbox then
      local Tools = require("weave.tools")
      Tools.ensure_registered()
      local entry = Tools.clankbox_server_entry(self)
      if entry then
        local merged = {}
        for i, srv in ipairs(servers) do
          merged[i] = srv
        end
        merged[#merged + 1] = entry
        servers = merged
      end
    end
  end

  local socket = vim.v.servername

  local resolved = {}
  for _, srv in ipairs(servers) do
    local env = {}
    local has_socket = false
    for _, e in ipairs(srv.env or {}) do
      env[#env + 1] = e
      if e.name == "NVIM" or e.name == "CLANKBOX_SOCKET" then
        has_socket = true
      end
    end
    if has_socket or srv.name == "clankbox" then
      -- already socket-bearing (weave's broker entry, or a user who wired a
      -- socket explicitly) — or the clankbox entry itself, which IS the
      -- tool suite and must never be proxied. Legacy $NVIM injection only
      -- for a socket-less clankbox (broker-less checkout, unsandboxed use).
      if not has_socket and socket and socket ~= "" then
        env[#env + 1] = { name = "NVIM", value = socket }
      end
      resolved[#resolved + 1] = { name = srv.name, command = srv.command, args = srv.args, env = env }
    else
      -- v2 phase G: every other server is WRAPPED — the real process runs
      -- clientside, weave-owned (optionally sandboxed per its own config),
      -- and the agent gets the shim against the proxy socket. The gate then
      -- mediates its tools/call frames as mcp:<tool>. Fallback (no clankbox
      -- shim to run): the legacy in-sandbox spawn with $NVIM injected.
      local wrapped = require("weave.mcp_proxy").entry_for(srv, self)
      if wrapped then
        resolved[#resolved + 1] = wrapped
      else
        if socket and socket ~= "" then
          env[#env + 1] = { name = "NVIM", value = socket }
        end
        resolved[#resolved + 1] = { name = srv.name, command = srv.command, args = srv.args, env = env }
      end
    end
  end
  return resolved
end

--- Submit prompt text. ACP turns are sequential per session, so a prompt sent
--- while a turn is in flight is QUEUED (shown in the transcript) and sent
--- automatically when the current turn ends. To interrupt instead, steer().
--- @param text string
function Session:submit(text, from_prompt)
  -- Intercept /new BEFORE the readiness/turn guards so the user can always
  -- start fresh, even mid-generation.
  if text:match("^/new%s*$") then
    self:new_conversation()
    return true
  end

  if not self:is_ready() then
    Logger.notify("Session not ready yet — wait for the agent to connect.", vim.log.levels.WARN)
    return false
  end
  local bundle = from_prompt and require("weave.prompt_feedback").capture(self) or nil
  if not self._turn_active and #self._store.state.queued == 0 and #self._steer_queue == 0 then
    self:_send_now(text, bundle)
  else
    self._store:enqueue_prompt(text, nil, bundle)
    self:_drain_queue()
  end
  return true
end

function Session:_maybe_steer()
  local queue = self._store.state.queued
  if not self._turn_active or self._cancelling or not queue[1] or queue[1].mode ~= "steer" then return end
  if next(self._active_tools) or self._store:get_permission() then return end
  for _, entry in ipairs(queue) do
    if entry.mode ~= "steer" then break end
    if self._store.state.editing_queued == entry.id then return end
  end
  self._cancelling = true
  self:_cancel_turn()
end

local function next_order(self)
  self._delivery_order = self._delivery_order + 1
  return self._delivery_order
end

local function submit_priority(self, text, from_prompt, entry, force)
  if not self:is_ready() then return self:submit(text) end
  local bundle
  if entry then bundle = entry.bundle
  elseif from_prompt then bundle = require("weave.prompt_feedback").capture(self) end
  self._store:enqueue_prompt(text, "steer", bundle, entry and entry.id, next_order(self))
  if not self._turn_active then self:_drain_queue()
  elseif force then self:_steer_messages({})
  else self:_maybe_steer() end
  return true
end

function Session:steer(text, from_prompt, entry)
  return submit_priority(self, text, from_prompt, entry, false)
end

function Session:interrupt_and_send(text, from_prompt, entry)
  return submit_priority(self, text, from_prompt, entry, true)
end

--- Interrupt with a list of messages. The cancel and the resend are separated
--- by a round trip, so a SECOND interruption can arrive while the first turn is
--- still dying — the user hitting <C-x> as a tutor-mode flush fires, say. This
--- is the store's own documented discipline applied to steering: never hold an
--- in-flight obligation in a scalar slot (see the queue-pattern note in
--- weave.session_store), because the second one silently overwrites the first.
--- @private
--- @param msgs weave.session.Message[]
function Session:_steer_messages(msgs)
  if not self._turn_active then
    return self:_send_messages(msgs)
  end
  for _, msg in ipairs(msgs) do msg.order = next_order(self) end
  vim.list_extend(self._steer_queue, msgs)
  -- Cancel once per turn: this turn is already on its way out, and a second
  -- cancel_turn for it is noise on the wire. The flag tracks THAT rather than
  -- an empty queue, so a user steer still interrupts a turn that a
  -- non-interrupting tutor send is merely waiting behind.
  if not self._cancelling then
    self._cancelling = true
    self:_cancel_turn()
  end
end

--- Send something that is NOT the user's words — tutor-mode edit batches, mode
--- announcements. It reaches the agent as an ordinary prompt block, but in the
--- transcript it is its own entry kind carrying `label` (the payload is there
--- to peek at, not to read inline), and it never joins the prompt recall
--- history: `<Up>` is for prompts the user typed, and a diff blob there is
--- unusable.
---
--- ACCEPTED is not DELIVERED: a message parked behind an active turn still
--- dies if the steer queue is wiped (cancel, /new, restore). `on_sent` fires
--- when the message actually goes out on the wire; `on_dropped` when a wipe
--- kills it first. Edit sync advances its revision cursor only on on_sent —
--- that is what makes a wiped diff resendable instead of silently lost.
--- @param opts { text: string, label?: string, interrupt?: boolean, on_sent?: fun(), on_dropped?: fun() }
--- @return boolean accepted false when the session cannot take it (not ready)
function Session:send_system(opts)
  if not self:is_ready() or type(opts.text) ~= "string" or opts.text == "" then
    return false
  end
  local msg = {
    kind = "tutor",
    text = opts.text,
    label = opts.label or "(system message)",
    on_sent = opts.on_sent,
    on_dropped = opts.on_dropped,
    run_id = opts.run_id,
  }
  if opts.interrupt then
    self:_steer_messages({ msg })
    return true
  end
  if self._turn_active then
    msg.order = next_order(self)
    self._steer_queue[#self._steer_queue + 1] = msg
    return true
  end
  self:_send_messages({ msg })
  return true
end

--- Send several messages as ONE turn, interrupting whatever is in flight.
---
--- The primitive behind the flush command (weave.flush): the edits you made
--- and the comments you wrote about them are one thought, and delivering them
--- as two turns makes the agent answer the first before it has read the
--- second. Each message keeps its own on_sent/on_dropped, so a mixed batch
--- can advance the edit cursor and clear the comment draft independently.
--- @param msgs weave.session.Message[] `kind` decides how each is echoed
--- @return boolean accepted false when the session cannot take them (not ready)
function Session:send_batch(msgs)
  if type(msgs) ~= "table" or #msgs == 0 or not self:is_ready() then
    return false
  end
  self:_steer_messages(msgs)
  return true
end

--- Wipe the steer queue, telling the owners that care. A queued message is an
--- ACCEPTED send that never made the wire; firing its on_dropped here is what
--- lets tutor mode re-arm and resend the edits it carried instead of losing
--- them (its cursor only advances on on_sent).
--- @private
function Session:_drop_steered()
  local dropped = self._steer_queue
  self._steer_queue = {}
  for _, msg in ipairs(dropped) do
    if msg.on_dropped then
      pcall(msg.on_dropped)
    end
  end
end

--- Cancel the in-flight turn with no resend, KEEPING any queued prompts: the
--- cancelled turn ends, and _on_turn_end drains the next queued prompt so we
--- move straight on to it (requests.md). Clear queued prompts individually (the
--- prompt-box `✕`) to drop them. Resolves pending permissions as cancelled (ACP).
function Session:cancel()
  self._cancel_requested = true
  self:_emit("cancel_requested")
  self:_drop_steered()
  for _, entry in ipairs(self._store.state.queued) do
    if entry.mode == "steer" then self._store:remove_queued(entry.id) end
  end
  if self._turn_active and not self._cancelling then
    self._cancelling = true
    self:_cancel_turn()
  end
end

--- Respond to the HEAD permission by 1-based option index (as numbered in
--- the sidebar). Pops the head, promoting the next queued request.
--- @param index integer
function Session:respond_permission(index)
  local pending = self._store:get_permission()
  if not pending then
    return
  end
  local option = pending.request.options[index]
  if not option then
    Logger.notify("No permission option #" .. index .. ".", vim.log.levels.WARN)
    return
  end
  self._store:pop_permission()
  pending.respond(option.optionId)
end

--- Cancel the current turn while keeping the session subscribed. Per the ACP
--- spec, ALL pending permission requests must be answered `cancelled` on
--- cancel — drain the whole queue, not just the head.
--- @private
function Session:_cancel_turn()
  self._store:drain_permissions()
  -- The turn remains active until the provider responds to send_prompt.
  self._client:cancel_turn(self._session_id)
end

--- The content blocks one prompt's attachments contribute, per file:
---
---   * an `image` / `audio` block carrying the bytes, when the provider says
---     it takes them (promptCapabilities) — the direct route, and the only
---     one that works for a model with no filesystem at all;
---   * a `resource_link` to the STAGED path, always. Under mode on that path
---     is real inside the sandbox (weave binds the staging dir read-only), so
---     an agent that would rather open the file with its own read tool can —
---     which is the only thing that works for providers that ignore image
---     blocks. The sandboxed presets allow exactly that read (${attachments}).
---
--- Both together are cheap: the link is a URI, not a copy of the bytes.
--- @private
--- @param attachments weave.Attachment[]
--- @return table[] blocks
function Session:_attachment_blocks(attachments)
  local agent_caps = (self._client and self._client.agent_capabilities) or {}
  local caps = agent_caps.promptCapabilities or {}
  local blocks = {}
  for _, att in ipairs(attachments) do
    local kind = att.mime and (att.mime:match("^image/") and "image" or att.mime:match("^audio/") and "audio") or nil
    if kind and caps[kind] then
      blocks[#blocks + 1] = {
        type = kind,
        mimeType = att.mime,
        uri = att.uri,
        data = FileSystem.read_file_base64(att.path),
      }
    end
    blocks[#blocks + 1] = { type = "resource_link", uri = att.uri, name = att.name, mimeType = att.mime }
  end
  return blocks
end

--- Echo a user message and drive a turn via send_prompt. Marks the turn
--- active; the send_prompt callback (turn end / stopReason) clears it and
--- drains the queue or fires a pending steer.
--- @private
--- @param text string
function Session:_send_now(text, bundle)
  return self:_send_messages({ { kind = "user", text = text, bundle = bundle } })
end

--- @class weave.session.Message One prompt block and how the transcript shows it
--- @field bundle? weave.session.Message[] Feedback reserved for this human prompt
--- @field comments? integer
--- @field files? integer
--- @field order? integer
--- @field kind "user"|"tutor"
--- @field text string what the agent receives
--- @field label? string what the transcript shows for a non-user message
--- @field on_sent? fun() fired when this block actually reaches the wire
--- @field on_dropped? fun() fired when a queue wipe kills it first (see send_system)

--- Drive one turn from a list of messages. Usually that list is a single user
--- prompt; it is longer when several interruptions landed on the same dying
--- turn, and they go out TOGETHER rather than as N sequential turns.
--- @private
--- @param msgs weave.session.Message[]
function Session:_send_messages(msgs)
  -- Attachments belong to the user's message, so a send with none in it must
  -- leave them pending for whenever the user does speak.
  local carries_user = false
  for _, msg in ipairs(msgs) do
    carries_user = carries_user or msg.kind ~= "tutor"
  end
  -- Taken (not copied) so the next prompt starts clean, and echoed on the user
  -- entry so the transcript shows what was handed over.
  local attachments = carries_user and self._store:take_attachments() or {}

  local prompt = {}
  local attached = false
  for _, msg in ipairs(msgs) do
    -- Comments are the user's words. Build one body for both ACP and the
    -- transcript; recall still uses just the text the user typed.
    local body = msg.text
    for _, part in ipairs(msg.bundle or {}) do
      if part.kind == "user" then body = body .. "\n\n" .. part.text end
    end
    if msg.kind == "tutor" then
      self._store:append_entry({ kind = "tutor", text = msg.label, payload = msg.text })
    else
      self._store:append_entry({
        kind = "user",
        text = body,
        attachments = not attached and attachments or nil,
      }, msg.text)
      self._store:push_history(msg.text) -- a sent prompt joins the recall history
      attached = true
    end
    prompt[#prompt + 1] = { type = "text", text = body }
    for _, part in ipairs(msg.bundle or {}) do
      if part.kind == "tutor" then
        prompt[#prompt + 1] = { type = "text", text = part.text }
        self._store:append_entry({ kind = "tutor", text = part.label, payload = part.text })
      end
    end
  end

  self._store:set_status("thinking")
  self._active_tools = {}
  self._turn_active = true
  self._turn_messages, self._cancel_requested = msgs, false
  self:_emit("turn_started", { messages = msgs })

  local session_id = self._session_id

  -- The steering note rides on the FIRST prompt of a sandboxed conversation,
  -- as a separate content block ahead of the user's text: prepending it to
  -- `text` itself would put words in the user's mouth in the transcript
  -- echo (already appended above) and in the agent's own history.
  vim.list_extend(prompt, self:_attachment_blocks(attachments))
  if self:_sandbox_mode() == "on" and self._steered_session ~= session_id then
    local note = steering_note()
    -- Mark it steered either way: a note that will not load is a warning
    -- (weave.prompts) and a slightly worse-informed agent, not a reason to
    -- re-read the missing file on every prompt of the conversation.
    self._steered_session = session_id
    if note then
      table.insert(prompt, 1, { type = "text", text = note })
    end
  end

  self._client:send_prompt(session_id, prompt, function(_response, err)
    vim.schedule(function()
      -- Ignore stale turns from a previous session (e.g. after /new).
      if self._session_id ~= session_id then
        return
      end
      self:_on_turn_end(err, _response)
    end)
  end)

  -- The prompt is on the wire: fire the delivery signal for owners that track
  -- it (tutor mode's revision cursor rides on this).
  for _, msg in ipairs(msgs) do
    for _, part in ipairs(msg.bundle or {}) do if part.on_sent then part.on_sent() end end
    if msg.on_sent then
      pcall(msg.on_sent)
    end
  end
end

--- Turn-end handler: clears the active flag, reports errors, rotates the
--- sidebar hint, then either resends a steered prompt or drains the queue.
--- @private
--- @param err table|nil ACPError
function Session:_on_turn_end(err, response)
  self._turn_active = false
  self._store:set_status("idle")
  self._store:rotate_hint()

  if err then
    self._store:append_entry({
      kind = "agent",
      text = "🐞 Turn failed: " .. (err.message or vim.inspect(err)),
    })
  end

  local messages, cancelled = self._turn_messages, self._cancel_requested
  self._turn_messages, self._cancel_requested = nil, false
  self._active_tools = {}
  self._cancelling = false
  self:_emit("turn_finished", { messages = messages, error = err, response = response, cancelled = cancelled })

  -- Steered messages take priority over the queue: something interrupted to
  -- send THESE now. They go out as one turn, in arrival order, so a user steer
  -- and a tutor-mode flush racing for the same dying turn both land. Then fall
  -- through to draining queued prompts in order.
  self:_drain_queue()
end

-- Steers are the FIFO prefix. Hold the batch if one of its rows is being
-- edited, then send it in one ACP turn. Ordinary prompts drain individually.
function Session:_drain_queue()
  if self._turn_active or not self:is_ready() then return end
  local store, batch = self._store, {}
  local queue = store.state.queued
  for _, entry in ipairs(queue) do
    if entry.mode ~= "steer" then break end
    if entry.id == store.state.editing_queued then return end
    batch[#batch + 1] = entry
  end
  if #batch == 0 and #self._steer_queue == 0 and queue[1] and queue[1].id ~= store.state.editing_queued then
    batch[1] = queue[1]
  end
  local messages = {}
  for _, entry in ipairs(batch) do
    store:take_queued(entry.id)
    messages[#messages + 1] = { kind = "user", text = entry.text, bundle = entry.bundle, order = entry.order }
  end
  vim.list_extend(messages, self._steer_queue)
  if #batch > 0 and #self._steer_queue > 0 then
    table.sort(messages, function(a, b) return (a.order or 0) < (b.order or 0) end)
  end
  self._steer_queue = {}
  if #messages > 0 then self:_send_messages(messages) end
end

--- Stop the conversation: cancel the ACP session. Does NOT touch views.
function Session:stop()
  if self._unsubscribe_auth then
    self._unsubscribe_auth()
    self._unsubscribe_auth = nil
    self._store:set_auth_status(nil)
  end
  self:_drop_steered()
  self._store:clear_queue()
  require("weave.tool_context").revoke(self)
  if self._on_registry_reset then self._on_registry_reset() end
  if self._config_session then self._config_session:close() end
  if self._client and self._session_id then
    self._client:cancel_session(self._session_id)
  end
  self._session_id = nil
  self._turn_active = false
  self._store:drain_permissions()
  self:_emit("stopped")
end

--- Start a fresh conversation in place (the `/new` command): cancel the
--- current ACP session, clear the transcript (meta persists — it belongs to
--- the client), and create a new ACP session on the same client.
function Session:new_conversation()
  if not self._client then
    Logger.notify("Provider not ready yet — try again in a moment.", vim.log.levels.WARN)
    return
  end

  if self._session_id then
    self._client:cancel_session(self._session_id)
  end
  self._session_id = nil
  self._turn_active = false
  self:_drop_steered()
  self._cancelling = false
  self._store:reset()
  local config = self:_reset_config_session(true)
  self._store:set_status("busy")

  self._client:create_session(self:_build_handlers(), function(response, err)
    vim.schedule(function()
      if self._config_session ~= config or config.closed then return end
      self._store:set_status("idle")
      if err or not response then
        self._store:append_entry({
          kind = "agent",
          text = "⚠️ New session failed: " .. (err and err.message or "unknown"),
        })
        return
      end
      self._session_id = response.sessionId
      self:_adopt_config(response)
      self._store:set_meta({ session_id = response.sessionId })
      config:activate()
      self:_conversation_ready()
    end)
  end, self:_resolve_mcp_servers())
end

--- Replace the conversation with a saved ACP session (session/load). The
--- provider replays the whole history through the ordinary update handlers
--- DURING the request; `_restoring` keeps the replay from flapping the
--- spinner (see acp_bridge). Like /new: the previous ACP session is
--- cancelled and the store reset first, meta persists.
--- @param session_id string
function Session:restore(session_id)
  if not self._client then
    Logger.notify("Provider not ready yet — try again in a moment.", vim.log.levels.WARN)
    return
  end

  if self._session_id then
    self._client:cancel_session(self._session_id)
  end
  self._session_id = nil
  self._turn_active = false
  self:_drop_steered()
  self._cancelling = false
  self._store:reset()
  -- Enable defaults after restore and explicitly send each valid value once,
  -- since provider-reported restored values may not reflect actual settings.
  local config = self:_reset_config_session(true, true)
  self._store:set_status("busy")
  self._restoring = true

  self._client:load_session(
    session_id,
    vim.fn.getcwd(),
    self:_resolve_mcp_servers(),
    self:_build_handlers(),
    function(err, result)
      vim.schedule(function()
        if self._config_session ~= config or config.closed then return end
        self._restoring = false
        self._store:set_status("idle")

        if err then
          self._store:append_entry({
            kind = "agent",
            text = "⚠️ Session restore failed: " .. (err.message or vim.inspect(err)),
          })
          return
        end

        -- session/load may return session config (models/modes) like
        -- session/new does — recapture so the pickers track the restored
        -- session, and republish the sidebar meta.
        self._session_id = session_id
        self:_adopt_config(result or {})
        self:_publish_meta()
        config:activate()
        self:_conversation_ready()
      end)
    end
  )
end

--- List the provider's saved sessions for this cwd (session/list) and
--- restore the pick. A non-empty transcript asks before being clobbered.
--- Discovery is provider-aware — ACP session/list, or a filesystem fallback for
--- providers (Kiro) that support loadSession but NOT listing — via
--- SessionSource, which normalises both and never errors (an empty result just
--- means nothing is restorable for this cwd).
function Session:show_restore_picker()
  if not self._client then
    Logger.notify("Provider not ready yet — try again in a moment.", vim.log.levels.WARN)
    return
  end

  SessionSource.list(self._client, self._provider_name, vim.fn.getcwd(), function(sessions)
    vim.schedule(function()
      if #sessions == 0 then
        Logger.notify("No restorable sessions found for this directory.", vim.log.levels.INFO)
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
        prompt = "Restore session:",
        format_item = function(item)
          return item.display
        end,
      }, function(choice)
        if not choice then
          return
        end
        self:_confirm_clobber(function()
          self:restore(choice.session_id)
        end)
      end)
    end)
  end)
end

--- Run `on_confirmed` immediately when the transcript is empty; otherwise
--- ask first — restore resets the store, discarding the conversation.
--- @private
--- @param on_confirmed fun()
function Session:_confirm_clobber(on_confirmed)
  if #self._store.state.entries == 0 then
    return on_confirmed()
  end

  local discard = "Discard current conversation and restore"
  vim.ui.select({ "Cancel", discard }, {
    prompt = "The current conversation is not empty. Restore anyway?",
  }, function(choice)
    if choice == discard then
      on_confirmed()
    end
  end)
end

return Session
