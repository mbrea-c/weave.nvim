local ACPClient = require("weave.acp.acp_client")
local Logger = require("weave.utils.logger")
local Session = require("weave.session")

-- Exercise the wire dispatcher, with just the transport replaced.
local function connect(capabilities)
  local sent = {}
  local client = setmetatable({
    provider_config = { name = "Test agent" }, state = "disconnected",
    callbacks = {}, subscribers = {}, id_counter = 0, protocol_version = 1,
    _on_ready = function() end,
  }, ACPClient)
  client.transport = {
    start = function() client:_set_state("connected") end,
    send = function(_, data) sent[#sent + 1] = vim.json.decode(data) end,
  }
  client:_connect()
  client:_dispatch_message({ id = sent[1].id, result = { protocolVersion = 1, agentCapabilities = capabilities } })
  return client, sent
end

local function update(client, params)
  client:_dispatch_message({ method = "auth/status_update", params = params })
end

local function attach(client)
  local session = Session:new({ get_instance = function() return client end })
  session:start()
  return session, session:get_store()
end

describe("ACP authentication status", function()
  local notify, debug, unrecognized, warnings, logs
  before_each(function()
    notify, debug, unrecognized = Logger.notify, Logger.debug_to_file, Logger.unrecognized_acp
    warnings, logs = {}, {}
    Logger.notify = function(msg) warnings[#warnings + 1] = msg end
    local function capture(...) logs[#logs + 1] = vim.inspect({ ... }) end
    Logger.debug_to_file, Logger.unrecognized_acp = capture, capture
  end)
  after_each(function()
    Logger.notify, Logger.debug_to_file, Logger.unrecognized_acp = notify, debug, unrecognized
  end)

  it("queries only an advertised capability without blocking readiness", function()
    for _, caps in ipairs({ {}, { auth = vim.NIL }, { auth = { status = vim.NIL } } }) do
      local client, sent = connect(caps)
      assert.equal(1, #sent)
      assert.equal("ready", client.state)
    end
    local client, sent = connect({ auth = { status = {} } })
    assert.equal("ready", client.state)
    assert.equal(2, #sent)
    assert.equal("auth/status", sent[2].method)
    assert.same(vim.empty_dict(), sent[2].params)
    client:_dispatch_message({ id = sent[2].id, result = { state = "authenticated", accounts = {
      { label = "Work", email = "private@example.org", active = true, vendor = "ignored" },
    } } })
    local session, store = attach(client)
    assert.same({ state = "authenticated", accounts = {
      { label = "Work", email = "private@example.org", active = true },
    } }, store.state.auth_status)
    assert.equal(0, #warnings)
    assert.falsy(table.concat(logs):find("private@example.org", 1, true))
    session:stop()
  end)

  it("shares full snapshots across sessions and warns once per sign-out per connection", function()
    local client, sent = connect({ auth = { status = {} } })
    local first, a = attach(client)
    update(client, { state = "authenticated", accounts = { { label = "private account" } } })
    local second, b = attach(client)
    client:_dispatch_message({ id = sent[2].id, result = { state = "unauthenticated" } })
    assert.equal("authenticated", a.state.auth_status.state)
    assert.equal(a.state.auth_status, b.state.auth_status)
    assert.equal(0, #warnings)
    update(client, { state = "unauthenticated" })
    local previous = a.state.auth_status
    update(client, { state = "unauthenticated", accounts = {} })
    assert.equal(previous, a.state.auth_status)
    assert.same({ state = "unauthenticated", accounts = {} }, b.state.auth_status)
    assert.equal(1, #warnings)
    assert.truthy(warnings[1]:find("Test agent", 1, true))
    assert.falsy(table.concat(logs):find("private account", 1, true))
    assert.equal(0, #a.state.entries)
    first:stop()
    update(client, { state = "authenticated" })
    assert.is_nil(a.state.auth_status)
    assert.equal("authenticated", b.state.auth_status.state)
    client:_set_state("disconnected")
    assert.is_nil(b.state.auth_status)
    second:stop()
  end)

  it("tolerates query errors, malformed accounts and future auth states", function()
    local client, sent = connect({ auth = { status = {} } })
    local session, store = attach(client)
    client:_dispatch_message({ id = sent[2].id, error = { message = "private error" } })
    assert.equal("ready", client.state)
    assert.is_nil(store.state.auth_status)
    update(client, { state = "unauthenticated" })
    update(client, { state = "_future", accounts = { vim.NIL, {}, { label = "One\nline", email = vim.NIL } } })
    assert.same({ state = "unknown", accounts = { { label = "One line" } } }, store.state.auth_status)
    update(client, { state = "not_required", accounts = vim.NIL })
    assert.same({ state = "not_required", accounts = {} }, store.state.auth_status)
    assert.falsy(table.concat(logs):find("private error", 1, true))
    assert.equal(0, #warnings)
    session:stop()
  end)

  it("keeps late status replies private after disconnect drains the callback", function()
    local client, sent = connect({ auth = { status = {} } })
    client:_set_state("disconnected")
    logs = {}
    client:_dispatch_message({ id = sent[2].id, result = { state = "authenticated", accounts = {
      { label = "Private account" },
    } } })
    assert.equal(0, #logs)
    assert.equal(0, #warnings)
    assert.is_nil(client.auth_status)
  end)

  it("ignores unknown extension notifications before logging but reports unknown standard methods", function()
    local client = connect({})
    logs = {}
    client:_dispatch_message({ method = "_auth/status_update", params = { authStatus = { label = "private" } } })
    client:_dispatch_message({ method = "_example/event", params = {} })
    assert.equal(0, #logs)
    assert.equal(0, #warnings)
    client:_dispatch_message({ method = "future/event", params = {} })
    assert.equal(1, #warnings)
    assert.truthy(table.concat(logs):find("unknown_notification_method", 1, true))
  end)
end)
