local Fibrous = require("fibrous")
local Logger = require("weave.utils.logger")
local McpIdent = require("weave.acp.mcp_ident")
local transport_module = require("weave.acp.acp_transport")

--- Known ACP protocol tool call kinds.
--- Used to detect unknown kinds from providers we don't use daily.
local KNOWN_ACP_KINDS = {
  read = true,
  edit = true,
  delete = true,
  move = true,
  search = true,
  execute = true,
  think = true,
  fetch = true,
  other = true,
  create = true,
  write = true,
  switch_mode = true,
}

--- @param client weave.acp.ACPClient
--- @param reason string
--- @param message any
local function log_unrecognized(client, reason, message)
  local provider = client.provider_config
    and (client.provider_config.name or client.provider_config.command)
    or nil
  Logger.unrecognized_acp(reason, message, provider)
end

--- Data fields set in the constructor. Separated from the full class
--- so LuaLS validates instance fields without requiring methods that
--- live on the prototype via __index.
--- @class weave.acp.ACPClientData
--- @field provider_config weave.acp.ACPProviderConfig
--- @field id_counter number
--- @field state weave.acp.ClientConnectionState
--- @field protocol_version number
--- @field client_info weave.acp.ClientInfo
--- @field capabilities weave.acp.ClientCapabilities
--- @field agent_capabilities? weave.acp.AgentCapabilities
--- @field agent_info? weave.acp.AgentInfo
--- @field auth_methods weave.acp.AuthMethod[]
--- @field auth_status? weave.acp.AuthStatus
--- @field _auth_listeners? table<fun(status?: weave.acp.AuthStatus), boolean>
--- @field _auth_query_id? integer
--- @field callbacks table<number, fun(result: table|nil, err: weave.acp.ACPError|nil)>
--- @field transport? weave.acp.ACPTransportInstance
--- @field ready_listeners fun(client: weave.acp.ACPClient)[]
--- @field subscribers table<string, weave.acp.ClientHandlers>

--- @class weave.acp.ACPClient : weave.acp.ACPClientData
--- @field _on_ready fun(client: weave.acp.ACPClient)
local ACPClient = {}
ACPClient.__index = ACPClient

--- ACP Error codes
ACPClient.ERROR_CODES = {
  TRANSPORT_ERROR = -32000,
  PROTOCOL_ERROR = -32001,
  TIMEOUT_ERROR = -32002,
  AUTH_REQUIRED = -32003,
  SESSION_NOT_FOUND = -32004,
  PERMISSION_DENIED = -32005,
  INVALID_REQUEST = -32006,
}

--- @param config weave.acp.ACPProviderConfig
--- @param on_ready fun(client: weave.acp.ACPClient)
--- @return weave.acp.ACPClient client
function ACPClient:new(config, on_ready)
  --- @type weave.acp.ACPClientData
  local instance = {
    provider_config = config,
    subscribers = {},
    id_counter = 0,
    protocol_version = 1,
    client_info = {
      name = "Weave.nvim",
      version = "0.0.1",
    },
    capabilities = {
      fs = {
        readTextFile = false,
        writeTextFile = false,
      },
      terminal = false,
    },
    auth_methods = {},
    ready_listeners = {},
    callbacks = {},
    transport = nil,
    state = "disconnected",
    reconnect_count = 0,
    -- Wire messages waiting for the main loop; see _handle_message.
    _inbox = {},
    _draining = false,
  }

  local client = setmetatable(instance, self) --[[@as weave.acp.ACPClient]]
  client._on_ready = function(c)
    on_ready(c)
    for _, listener in ipairs(c.ready_listeners) do
      vim.schedule(function()
        listener(c)
      end)
    end
    c.ready_listeners = {}
  end

  client:_setup_transport()
  client:_connect()
  return client
end

--- @param callback fun(client: weave.acp.ACPClient)
function ACPClient:when_ready(callback)
  if self.state == "ready" then
    vim.schedule(function()
      callback(self)
    end)
  else
    self.ready_listeners[#self.ready_listeners + 1] = callback
  end
end

--- @param session_id string
--- @param handlers weave.acp.ClientHandlers
function ACPClient:_subscribe(session_id, handlers)
  self.subscribers[session_id] = handlers
end

--- @protected
--- @param session_id string
--- @param callback fun(sub: weave.acp.ClientHandlers): nil
function ACPClient:__with_subscriber(session_id, callback)
  local subscriber = self.subscribers[session_id]

  if not subscriber then
    Logger.debug("No subscriber found for session_id: " .. session_id)
    return
  end

  -- No deferral here: every path into this function already runs on the
  -- inbox drain, which IS the main loop (see _handle_message).
  callback(subscriber)
end

function ACPClient:_setup_transport()
  local transport_type = self.provider_config.transport_type or "stdio"

  if transport_type == "stdio" then
    -- THE sandbox touch point: rewrite the provider argv per the resolved
    -- mode (weave.sandbox). Everything below spawns whatever comes back.
    local Sandbox = require("weave.sandbox")
    local sandbox = Sandbox.resolve(self.provider_config.sandbox)
    local command, args = Sandbox.wrap(self.provider_config.command, self.provider_config.args, sandbox)

    -- The mode is frozen into the argv from here on, so this is also where
    -- the permission engine learns which one the LIVE agent is confined by.
    -- Reading it back off the config later would claim a confinement the
    -- running process may not have.
    require("weave.permissions").set_mode(sandbox.mode)
    self.sandbox_mode = sandbox.mode

    --- @type weave.acp.StdioTransportConfig
    local transport_config = {
      command = command,
      args = args,
      env = self.provider_config.env,
      env_allowlist = sandbox.env_allowlist,
      enable_reconnect = self.provider_config.reconnect,
      max_reconnect_attempts = self.provider_config.max_reconnect_attempts,
    }

    --- @type weave.acp.TransportCallbacks
    local callbacks = {
      on_state_change = function(state)
        self:_set_state(state)
      end,
      on_message = function(message)
        self:_handle_message(message)
      end,
      on_reconnect = function()
        if self.state == "disconnected" then
          self:_connect()
        end
      end,
      get_reconnect_count = function()
        return self.reconnect_count
      end,
      increment_reconnect_count = function()
        self.reconnect_count = self.reconnect_count + 1
      end,
    }

    self.transport = transport_module.create_stdio_transport(transport_config, callbacks)
  else
    error("Unsupported transport type: " .. transport_type)
  end
end

--- Observe the whole connection, including clients attached after initialize.
--- @param fn fun(status?: weave.acp.AuthStatus)
--- @return fun() unsubscribe
function ACPClient:subscribe_auth_status(fn)
  self._auth_listeners = self._auth_listeners or {}
  self._auth_listeners[fn] = true
  fn(self.auth_status)
  return function() self._auth_listeners[fn] = nil end
end

--- @param status? weave.acp.AuthStatus
function ACPClient:_set_auth_status(status)
  local previous = self.auth_status
  if vim.deep_equal(previous, status) then return end
  self.auth_status = status
  if previous and previous.state == "authenticated" and status and status.state == "unauthenticated" then
    Logger.notify((self.provider_config.name or self.provider_config.command or "ACP agent") .. ": Sign-in required")
  end
  -- A transport disconnect can arrive inside a libuv callback.
  local function publish()
    if self.auth_status ~= status then return end
    for fn in pairs(self._auth_listeners or {}) do fn(status) end
  end
  if vim.in_fast_event() then vim.schedule(publish) else publish() end
end

local function display_field(value)
  if type(value) ~= "string" then return end
  local text = vim.trim((value:gsub("%c+", " ")))
  if text ~= "" then return text end
end

-- Accounts are display-only. Never infer sign-in state from their presence.
local function auth_snapshot(params)
  if type(params) ~= "table" or type(params.state) ~= "string" then return end
  local state = params.state
  if state ~= "authenticated" and state ~= "unauthenticated" and state ~= "not_required" then
    state = "unknown"
  end
  local accounts = {}
  if type(params.accounts) == "table" then
    for _, raw in ipairs(params.accounts) do
      local label = type(raw) == "table" and display_field(raw.label)
      if label then
        accounts[#accounts + 1] = {
          label = label, active = raw.active == true or nil,
          description = display_field(raw.description), name = display_field(raw.name),
          email = display_field(raw.email), organization = display_field(raw.organization),
        }
      end
    end
  end
  return { state = state, accounts = accounts }
end

--- @param state weave.acp.ClientConnectionState
function ACPClient:_set_state(state)
  self.state = state

  if state == "disconnected" or state == "error" then
    self:_set_auth_status(nil)
    self:_drain_pending_callbacks(state)
  end
end

--- Reject all pending RPC callbacks when the connection drops.
--- @protected
--- @param reason string
function ACPClient:_drain_pending_callbacks(reason)
  local pending = self.callbacks
  self.callbacks = {}

  local err = self:__create_error(self.ERROR_CODES.TRANSPORT_ERROR, reason)

  for _, callback in pairs(pending) do
    vim.schedule(function()
      pcall(callback, nil, err)
    end)
  end
end

--- @protected
--- @param code number
--- @param message string
--- @param data any|nil
--- @return weave.acp.ACPError error
function ACPClient:__create_error(code, message, data)
  return {
    code = code,
    message = message,
    data = data,
  }
end

--- @return number id
function ACPClient:_next_id()
  self.id_counter = self.id_counter + 1
  return self.id_counter
end

--- @param method string
--- @param params table|nil
--- @param callback fun(result: table|nil, err: weave.acp.ACPError|nil)
--- @return integer id
function ACPClient:_send_request(method, params, callback)
  local id = self:_next_id()
  local message = {
    jsonrpc = "2.0",
    id = id,
    method = method,
    params = params or {},
  }

  self.callbacks[id] = callback

  local data = vim.json.encode(message)

  Logger.debug_to_file("request: ", message)

  self.transport:send(data)
  return id
end

--- @param method string
--- @param params table|nil
function ACPClient:_send_notification(method, params)
  local message = {
    jsonrpc = "2.0",
    method = method,
    params = params or {},
  }

  local data = vim.json.encode(message)

  Logger.debug_to_file("notification: ", message, "\n\n")

  self.transport:send(data)
end

--- @protected
--- @param id number
--- @param result table | string | vim.NIL | nil
function ACPClient:__send_result(id, result)
  local message = { jsonrpc = "2.0", id = id, result = result }

  local data = vim.json.encode(message)
  Logger.debug_to_file("request:", message)

  self.transport:send(data)
end

--- Queue a decoded wire message for the main loop, and make sure a drain is
--- coming.
---
--- The transport decodes inside a libuv read callback — a FAST event context,
--- where touching a buffer is illegal — so every message has to cross to the
--- main loop before it can reach the store. It used to cross ONE AT A TIME
--- (a vim.schedule per message, down in __with_subscriber), and that is what
--- made a long restore look like a hang.
---
--- Handling a message is not cheap: a store mutation notifies the panel
--- synchronously, which re-renders and re-commits its whole tree, and a
--- streamed chunk does that twice (the append, then the tail-window slide).
--- Measured at ~1.7ms per update against a full 30-entry window. Invisible
--- while a turn trickles in at reading speed; ruinous on a session/load
--- replay, where the provider dumps an entire conversation as fast as the
--- pipe allows: thousands of renders back to back, the main loop never idle,
--- and no repaint until the user's next keystroke shoves one through — which
--- reads exactly like the replay having stopped.
---
--- So: ONE drain per tick, with every handler inside a single fibrous batch,
--- where the queued .set calls collapse into one render + commit per root.
--- Same 500 updates: 852ms → 8.4ms.
---
--- Order is FIFO across notifications AND responses, which is what the wire
--- promised and what the old per-message schedule happened to give us.
--- @param message weave.acp.ResponseRaw
function ACPClient:_handle_message(message)
  local inbox = self._inbox
  inbox[#inbox + 1] = message
  if self._draining or #inbox > 1 then
    return -- a drain is already scheduled (or running) and will take this one
  end
  vim.schedule(function()
    self:_drain_inbox()
  end)
end

--- Handle every queued message as one batched dispatch.
---
--- Each message is pcall'd on its own: a malformed update from one provider
--- must not swallow the rest of the queue, which on a restore would be the
--- remainder of the conversation.
--- @protected
function ACPClient:_drain_inbox()
  local inbox = self._inbox
  self._inbox = {}
  self._draining = true
  local ok, err = pcall(Fibrous.batch, function()
    for _, message in ipairs(inbox) do
      local handled, herr = pcall(self._dispatch_message, self, message)
      if not handled then
        Logger.notify("ACP message handler error: " .. tostring(herr))
      end
    end
  end)
  self._draining = false
  -- Messages that arrived DURING the drain (a handler that pumps the loop)
  -- queued behind it and need a drain of their own.
  if self._inbox[1] then
    vim.schedule(function()
      self:_drain_inbox()
    end)
  end
  if not ok then
    Logger.notify("ACP batch error: " .. tostring(err))
  end
end

--- Handles one raw JSON-RPC message. Always called from the drain, so the
--- full editor API is available.
--- @protected
--- @param message weave.acp.ResponseRaw
function ACPClient:_dispatch_message(message)
  -- Ignore custom notifications before any logging. They can contain private
  -- provider data, including legacy account status. Requests still need a reply.
  if not message.id and type(message.method) == "string" and message.method:sub(1, 1) == "_" then return end

  local auth_reply = message.id and message.id == self._auth_query_id and not message.method
  if auth_reply then
    self._auth_query_id = nil
    -- A disconnect may have drained the callback while this reply was queued.
    -- Keep even that reply out of unmatched-response diagnostics.
    if not self.callbacks[message.id] then return end
  end
  local update = type(message.params) == "table" and message.params.update
  local kind = type(update) == "table" and update.sessionUpdate
  -- Skip streaming chunks and both paths that can carry account details.
  if not auth_reply and message.method ~= "auth/status_update"
    and kind ~= "agent_message_chunk" and kind ~= "agent_thought_chunk" then
    Logger.debug_to_file(self.provider_config.name, "response: ", message)
  end

  -- Check if this is a notification (has method but no id, or has both method and id for notifications)
  if message.method and not message.result and not message.error then
    -- This is a notification
    self:_handle_notification(message.id, message.method, message.params, message)
  elseif message.id and (message.result or message.error) then
    local callback = self.callbacks[message.id]
    if callback then
      self.callbacks[message.id] = nil
      callback(message.result, message.error)
    else
      log_unrecognized(self, "unmatched_response_id", message)
      Logger.notify("No callback found for response id: " .. tostring(message.id) .. "\n\n" .. vim.inspect(message))
    end
  else
    log_unrecognized(self, "unknown_message_type", message)
    Logger.notify("Unknown message type: " .. vim.inspect(message))
  end
end

--- @param message_id number
--- @param method string
--- @param params table
--- @param raw_message? weave.acp.ResponseRaw
function ACPClient:_handle_notification(message_id, method, params, raw_message)
  if method == "auth/status_update" then
    local status = auth_snapshot(params)
    if status and self.state ~= "disconnected" and self.state ~= "error" then self:_set_auth_status(status) end
  elseif method == "session/update" then
    self:__handle_session_update(params)
  elseif method == "session/request_permission" then
    --- @diagnostic disable-next-line: param-type-mismatch
    self:__handle_request_permission(message_id, params)
  elseif method == "fs/read_text_file" or method == "fs/write_text_file" then
    Logger.debug(string.format("Received '%s' notification, ignoring it", method))
  else
    log_unrecognized(self, "unknown_notification_method", raw_message or {
      id = message_id,
      method = method,
      params = params,
    })
    Logger.notify("Unknown notification method: " .. method)
  end
end

--- @protected
--- @param params table
function ACPClient:__handle_session_update(params)
  local session_id = params.sessionId
  local update = params.update

  if not session_id then
    log_unrecognized(self, "invalid_session_update", params)
    Logger.notify("Received session/update without sessionId")
    return
  end

  if not update then
    log_unrecognized(self, "invalid_session_update", params)
    Logger.notify("Received session/update without update data")
    return
  end

  local session_update_type = update.sessionUpdate

  if session_update_type == "tool_call" then
    if update.kind and not KNOWN_ACP_KINDS[update.kind] then
      -- Using notify intentionally so unknown kinds from providers we don't
      -- use daily surface loudly enough to get support added. Log before adding
      -- defaults so the diagnostic record remains the raw provider payload.
      log_unrecognized(self, "unknown_tool_call_kind", params)
      Logger.notify("Unknown ACP tool call kind: " .. tostring(update.kind), vim.log.levels.WARN)
    end

    update.kind = update.kind or "other"
    update.status = update.status or "pending"
    self:__handle_tool_call(session_id, update)
  elseif session_update_type == "tool_call_update" then
    self:__handle_tool_call_update(session_id, update)
  else
    self:__with_subscriber(session_id, function(subscriber)
      subscriber.on_session_update(update)
    end)
  end
end

--- Safely split a string into an array of lines
--- Some agents send `nil` other send `vim.NIL` for empty content
--- @param possible_string string|nil|vim.NIL
--- @return string[] lines
function ACPClient:safe_split(possible_string)
  if type(possible_string) == "string" then
    return vim.split(possible_string, "\n")
  end

  return {}
end

--- Build the message for a tool_call. it's usually the first update received for a tool call
--- @protected
--- @param update weave.acp.ToolCallBase
--- @return weave.acp.ToolCallBlock message
function ACPClient:__build_tool_call_message(update)
  --- @type weave.acp.ToolCallBlock
  local message = {
    tool_call_id = update.toolCallId,
  }

  if update.kind then
    message.kind = update.kind
  end

  if update.status then
    message.status = update.status
  end

  if update.title and update.title ~= "" then
    message.argument = update.title
  end

  -- Carry raw input/output verbatim for ALL kinds so the UI has full tool
  -- detail (args + results), notably for MCP/other tools that send no
  -- `content`. The kind-specific parsing below (diffs, body) still runs; this
  -- just preserves what would otherwise be dropped. The UI decides what to
  -- render. vim.NIL (JSON null) is not a table, so it's skipped.
  -- Providers disagree about what rawInput holds for an MCP call. Most report
  -- the agent's call VERBATIM — the tool's own arguments and nothing else —
  -- which is what everything downstream assumes: renderers duck-type on
  -- argument shape, and weave.tool_ident correlates a block back to the weave
  -- tool that made it by hashing those arguments. Codex sends an envelope
  -- { server, tool, arguments }; Kiro sends { tool_id = "server::tool",
  -- arguments }. Without unwrapping, argument-shaped matches miss and Weave's
  -- own calls render as generic MCP endpoint rows.
  --
  -- Unwrapping it here, at the provider boundary, is what keeps that
  -- disagreement from leaking into the UI: downstream sees one shape. And the
  -- envelope carries something the ACP wire format otherwise never does — a
  -- real TOOL NAME — so it is kept beside the arguments rather than dropped.
  if type(update.rawInput) == "table" then
    local envelope = McpIdent.envelope(update.rawInput)
    if envelope then
      message.input = envelope.arguments
      message.mcp = { server = envelope.server, tool = envelope.tool }
    else
      message.input = update.rawInput
    end
  end
  -- The other channel a provider names an MCP tool through: the title IS the
  -- endpoint name (Claude, Codex, Kiro). The shared weave.acp.mcp_ident parser
  -- serves both rendering and permissions; they must agree about what a
  -- provider named or a call rendered as Weave's own can be denied as a builtin.
  if not message.mcp then
    message.mcp = McpIdent.from_title(update.title)
  end

  if type(update.rawOutput) == "table" then
    message.output = update.rawOutput
  end

  -- Preserve provider extensions alongside normalized arguments and identity.
  -- Kiro's server metadata is useful for inspection, but not proof on its own
  -- that a builtin call should be treated as brokered MCP.
  if type(update._meta) == "table" then
    message.meta = update._meta
  end

  if type(update.content) == "table" then
    local body_parts = {}
    for _, content in ipairs(update.content) do
      if content then
        if content.type == "content" and content.content and content.content.text then
          table.insert(body_parts, self:safe_split(content.content.text))
        elseif content.type == "diff" then
          local new_string = content.newText
          local old_string = content.oldText

          message.diff = {
            new = self:safe_split(new_string),
            old = self:safe_split(old_string),
            all = false,
          }

          if content.path then
            message.file_path = content.path
          end
        end
      end
    end

    if #body_parts > 0 then
      local merged = body_parts[1]
      for i = 2, #body_parts do
        table.insert(merged, "---")
        vim.list_extend(merged, body_parts[i])
      end
      message.body = merged
    end
  end

  -- Fallback: build diff from rawInput when content is missing (e.g. OpenCode)
  local raw_input = type(update.rawInput) == "table" and update.rawInput or nil

  if not message.diff and update.kind == "edit" and raw_input then
    local new_string = raw_input.new_string or raw_input.newString
    local old_string = raw_input.old_string or raw_input.oldString

    if new_string then
      message.diff = {
        new = self:safe_split(new_string),
        old = self:safe_split(old_string),
        all = raw_input.replace_all or false,
      }
    end
  end

  if not message.file_path and raw_input then
    message.file_path = raw_input.file_path or raw_input.filePath
  end

  if not message.file_path and type(update.locations) == "table" then
    local first_location = update.locations[1]
    if first_location and first_location.path then
      message.file_path = first_location.path
    end
  end

  return message
end

--- Default handler for tool_call session updates.
--- Builds a generic ToolCallBlock from standard ACP fields.
--- @protected
--- @param session_id string
--- @param update weave.acp.ToolCallMessage
function ACPClient:__handle_tool_call(session_id, update)
  local message = self:__build_tool_call_message(update)

  self:__with_subscriber(session_id, function(subscriber)
    subscriber.on_tool_call(message)
  end)
end

--- Default handler for tool_call_update session updates.
--- @protected
--- @param session_id string
--- @param update weave.acp.ToolCallUpdate
function ACPClient:__handle_tool_call_update(session_id, update)
  local message = self:__build_tool_call_message(update)

  self:__with_subscriber(session_id, function(subscriber)
    subscriber.on_tool_call_update(message)
  end)
end

--- @protected
--- @param message_id number
--- @param request weave.acp.RequestPermission
function ACPClient:__handle_request_permission(message_id, request)
  if not request.sessionId or not request.toolCall then
    error("Invalid request_permission")
    return
  end

  local session_id = request.sessionId

  self:__with_subscriber(session_id, function(subscriber)
    local message = self:__build_tool_call_message(request.toolCall)
    subscriber.on_tool_call_update(message)

    subscriber.on_request_permission(request, function(option_id)
      --- A nil option_id means the request was cancelled (e.g. the turn
      --- was steered/cancelled). The ACP prompt-turn spec requires the
      --- client to answer pending permission requests with the
      --- `cancelled` outcome rather than a selection.
      --- @type weave.acp.RequestPermissionOutcome
      local outcome = option_id == nil and { outcome = "cancelled" } or { outcome = "selected", optionId = option_id }

      self:__send_result(message_id, {
        outcome = outcome,
      })
    end)
  end)
end

function ACPClient:stop()
  self.transport:stop()
end

function ACPClient:_connect()
  if self.state ~= "disconnected" then
    return
  end

  self.transport:start()

  if self.state ~= "connected" then
    local error = self:__create_error(self.ERROR_CODES.PROTOCOL_ERROR, "Cannot initialize: client not connected")
    return error
  end

  self:_set_state("initializing")

  --- @type weave.acp.InitializeParams
  local init_params = {
    protocolVersion = self.protocol_version,
    clientInfo = self.client_info,
    clientCapabilities = self.capabilities,
  }

  self:_send_request("initialize", init_params, function(result, err)
    if not result or err then
      self:_set_state("error")
      Logger.notify("Failed to initialize\n\n" .. vim.inspect(err), vim.log.levels.ERROR)
      return
    end

    --- @cast result weave.acp.InitializeResponse
    self.protocol_version = result.protocolVersion
    self.agent_capabilities = result.agentCapabilities
    self.agent_info = result.agentInfo

    local auth_methods = result.authMethods
    if type(auth_methods) ~= "table" or auth_methods == vim.NIL then
      auth_methods = {}
    end
    self.auth_methods = auth_methods

    -- Status is optional and never blocks readiness. A push received while
    -- the query is pending supersedes the potentially older query result.
    local caps = self.agent_capabilities
    local auth = type(caps) == "table" and caps.auth
    if type(auth) == "table" and type(auth.status) == "table" then
      self._auth_query_id = self:_send_request("auth/status", vim.empty_dict(), function(snapshot, query_err)
        if not query_err and not self.auth_status then self:_set_auth_status(auth_snapshot(snapshot)) end
      end)
    end

    -- Check if we need to authenticate
    local auth_method = self.provider_config.auth_method

    -- FIXIT: auth_method should be validated against available methods from the agent message
    -- Claude reports auth methods but it returns no-implemented error when trying to authenticate with any method
    if auth_method then
      Logger.debug("Authenticating with method ", auth_method)
      self:_authenticate(auth_method)
    else
      Logger.debug("No authentication method found or specified")
      self:_set_state("ready")
      self._on_ready(self)
    end
  end)
end

--- TODO: Authentication is NOT implemented properly yet by the ACP providers, revisit this later
---
--- @param method_id string
function ACPClient:_authenticate(method_id)
  self:_send_request("authenticate", {
    methodId = method_id,
  }, function()
    self:_set_state("ready")
    self._on_ready(self)
  end)
end

--- Everything a failed request left behind, as one report. Adapters answer
--- with a stock JSON-RPC message ("Internal error") and hide the actual
--- cause in the error's `data` slot and/or on their stderr — a report built
--- from `err.message` alone says nothing a user can act on (a sandboxed
--- corporate box refusing session/new was undiagnosable until the data and
--- stderr came along).
--- @param err weave.acp.ACPError
--- @return string
function ACPClient:_describe_error(err)
  local parts = { err.message or vim.inspect(err) }
  if err.data ~= nil and err.data ~= vim.NIL then
    parts[#parts + 1] = type(err.data) == "string" and err.data or vim.inspect(err.data)
  end
  local tail = self.transport and self.transport.stderr_tail and self.transport:stderr_tail() or {}
  if #tail > 0 then
    parts[#parts + 1] = "agent stderr:\n  " .. table.concat(tail, "\n  ")
  end
  return table.concat(parts, "\n")
end

--- @param handlers weave.acp.ClientHandlers
--- @param callback fun(result: weave.acp.SessionCreationResponse|nil, err: weave.acp.ACPError|nil)
--- @param mcp_servers? weave.acp.McpServer[] MCP servers for the agent to spawn (session/new mcpServers). Defaults to none.
function ACPClient:create_session(handlers, callback, mcp_servers)
  local cwd = vim.fn.getcwd()
  -- The session's cwd is what ${project} means in permission rules, pinned
  -- here so a later :cd cannot silently move the boundary a grant was made
  -- against.
  require("weave.permissions").set_project_root(cwd)

  self:_send_request("session/new", {
    cwd = cwd,
    mcpServers = mcp_servers or {},
  }, function(result, err)
    if err then
      err.detail = self:_describe_error(err)
      Logger.notify("Failed to create session: " .. err.detail, vim.log.levels.ERROR, {
        title = "🐞 Session creation error",
      })

      callback(nil, err)
      return
    end

    if not result then
      err = self:__create_error(self.ERROR_CODES.PROTOCOL_ERROR, "Failed to create session: missing result")

      callback(nil, err)
      return
    end

    if result.sessionId then
      self:_subscribe(result.sessionId, handlers)
    end

    --- @cast result weave.acp.SessionCreationResponse
    callback(result, nil)
  end)
end

--- @param session_id string
--- @param cwd string
--- @param mcp_servers table[]|nil
--- @param handlers weave.acp.ClientHandlers
--- @param on_load_complete fun(err: weave.acp.ACPError|nil, result?: weave.acp.SessionCreationResponse)|nil
function ACPClient:load_session(session_id, cwd, mcp_servers, handlers, on_load_complete)
  if not self.agent_capabilities or not self.agent_capabilities.loadSession then
    Logger.notify("Agent does not support loading sessions")
    if on_load_complete then
      on_load_complete(self:__create_error(-1, "Agent does not support loading sessions"))
    end
    return
  end

  self:_subscribe(session_id, handlers)

  self:_send_request("session/load", {
    sessionId = session_id,
    cwd = cwd,
    mcpServers = mcp_servers or {},
  }, function(result, err)
    if err then
      -- Avoid dangling subscribers if there are errors
      self.subscribers[session_id] = nil
    end

    if on_load_complete then
      -- `result` is forwarded as a 2nd arg so callers can capture session
      -- config (models/modes) that session/load may return, like
      -- session/new. Positional, so existing function(err) callers are
      -- unaffected.
      on_load_complete(err, result)
    end
  end)
end

--- @param cwd string
--- @param callback fun(result: weave.acp.SessionListResponse|nil, err: weave.acp.ACPError|nil)
function ACPClient:list_sessions(cwd, callback)
  local caps = self.agent_capabilities
  if not caps or not caps.sessionCapabilities or not caps.sessionCapabilities.list then
    callback(nil, self:__create_error(self.ERROR_CODES.PROTOCOL_ERROR, "Agent does not support listing sessions"))
    return
  end

  self:_send_request("session/list", {
    cwd = cwd,
  }, function(result, err)
    if err then
      callback(nil, err)
      return
    end

    if type(result) ~= "table" or not result.sessions then
      callback(
        nil,
        self:__create_error(self.ERROR_CODES.PROTOCOL_ERROR, "Malformed session/list response: missing sessions field")
      )
      return
    end

    --- @cast result weave.acp.SessionListResponse
    callback(result, nil)
  end)
end

--- @param session_id string
--- @param prompt weave.acp.Content[]
--- @param callback fun(result: table|nil, err: weave.acp.ACPError|nil)
function ACPClient:send_prompt(session_id, prompt, callback)
  local params = {
    sessionId = session_id,
    prompt = prompt,
  }

  self:_send_request("session/prompt", params, callback)
end

--- Set the agent mode for a session
--- @param session_id string
--- @param mode_id string
--- @param callback fun(result: table|nil, err: weave.acp.ACPError|nil)
function ACPClient:set_mode(session_id, mode_id, callback)
  local params = {
    sessionId = session_id,
    modeId = mode_id,
  }

  self:_send_request("session/set_mode", params, callback)
end

--- Set a config option value for a session
--- @param session_id string
--- @param config_id string
--- @param config_value string
--- @param callback fun(result: table|nil, err: weave.acp.ACPError|nil)
function ACPClient:set_config_option(session_id, config_id, config_value, callback)
  local params = {
    sessionId = session_id,
    configId = config_id,
    value = config_value,
  }

  self:_send_request("session/set_config_option", params, callback)
end

--- Set the provided model to the session
--- @param session_id string
--- @param model_id string
--- @param callback fun(result: table|nil, err: weave.acp.ACPError|nil)
function ACPClient:set_model(session_id, model_id, callback)
  local params = {
    sessionId = session_id,
    modelId = model_id,
  }

  self:_send_request("session/set_model", params, callback)
end

--- Stops current generation/tool execution, keeps session active for the next prompt
--- @param session_id string
function ACPClient:stop_generation(session_id)
  if not session_id then
    return
  end

  self:_send_notification("session/cancel", {
    sessionId = session_id,
  })
end

--- Cancels and destroys session (cleanup)
--- Either to create a new session or if the tabpage is closed
--- @param session_id string
function ACPClient:cancel_session(session_id)
  if not session_id then
    return
  end

  -- remove subscriber first to avoid handling any further messages
  self.subscribers[session_id] = nil

  self:_send_notification("session/cancel", {
    sessionId = session_id,
  })
end

--- Cancel only the IN-FLIGHT TURN, keeping the session and its subscriber alive
--- so a subsequent prompt on the same session still streams to the UI. This is
--- the "steer" / interrupt primitive, distinct from cancel_session (teardown).
---
--- Per the ACP prompt-turn spec, after sending session/cancel the agent stops
--- work and responds to the original session/prompt with the `cancelled` stop
--- reason; the caller resends once that arrives. The caller is responsible for
--- resolving any pending session/request_permission with the cancelled outcome.
--- @param session_id string
function ACPClient:cancel_turn(session_id)
  if not session_id then
    return
  end

  self:_send_notification("session/cancel", {
    sessionId = session_id,
  })
end

--- @return boolean connected
function ACPClient:is_connected()
  return self.state ~= "disconnected" and self.state ~= "error"
end

return ACPClient
