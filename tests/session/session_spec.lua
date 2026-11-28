-- The session controller (roadmap R5): one conversation with an ACP agent —
-- owns the store, the live client + session id, and the turn/queue/steer/
-- cancel logic. Ported from agentic's reactive/session.lua; its semantics are
-- this spec. The client is injected (opts.get_instance) so everything runs
-- against a scripted fake.

local Session = require("weave.session")

--- Pump the main loop so vim.schedule'd continuations run.
local function pump()
  vim.wait(50, function()
    return false
  end, 5)
end

--- A scripted ACP client double: records calls, lets the spec fire turn ends.
local function fake_client(session_response)
  local client = {
    state = "connected",
    agent_info = { name = "fake-agent", version = "1.0" },
    -- advertises ACP session listing, so SessionSource routes discovery through
    -- session/list (real listing providers set this; Kiro doesn't — see
    -- session_source_spec for the filesystem fallback)
    agent_capabilities = { sessionCapabilities = { list = true } },
    calls = { prompts = {}, cancel_turns = 0, cancel_sessions = 0, set_model = {}, set_mode = {}, set_config = {} },
    _prompt_cbs = {},
  }
  function client:create_session(handlers, callback, _mcp)
    self.handlers = handlers
    self.calls.create_sessions = (self.calls.create_sessions or 0) + 1
    callback(session_response or { sessionId = "s1" }, nil)
  end
  function client:send_prompt(_session_id, prompt, callback)
    self.calls.prompts[#self.calls.prompts + 1] = prompt[1].text
    -- the whole block list too: attachments and the steering note ride here
    self.calls.blocks = self.calls.blocks or {}
    self.calls.blocks[#self.calls.blocks + 1] = prompt
    self._prompt_cbs[#self._prompt_cbs + 1] = callback
  end
  --- Complete the OLDEST in-flight turn (like the agent's stopReason arriving).
  function client:end_turn(err)
    local cb = table.remove(self._prompt_cbs, 1)
    assert(cb, "no turn in flight")
    cb(nil, err)
  end
  function client:cancel_turn(_session_id)
    self.calls.cancel_turns = self.calls.cancel_turns + 1
  end
  function client:cancel_session(_session_id)
    self.calls.cancel_sessions = self.calls.cancel_sessions + 1
  end
  function client:set_model(_session_id, id, cb)
    self.calls.set_model[#self.calls.set_model + 1] = id
    cb({}, nil)
  end
  function client:set_mode(_session_id, id, cb)
    self.calls.set_mode[#self.calls.set_mode + 1] = id
    cb({}, nil)
  end
  function client:set_config_option(_session_id, config_id, value, cb)
    self.calls.set_config[#self.calls.set_config + 1] = { config_id, value }
    cb({}, nil)
  end
  --- session/list: scripted via client.saved_sessions / client.list_err.
  function client:list_sessions(cwd, callback)
    self.calls.list_cwd = cwd
    if self.list_err then
      callback(nil, self.list_err)
    else
      callback({ sessions = self.saved_sessions or {} }, nil)
    end
  end
  --- session/load: replays client.replay through the handlers (the provider
  --- streams history as ordinary session updates DURING the request), then
  --- completes with client.load_err / client.load_result.
  function client:load_session(session_id, _cwd, _mcp, handlers, on_complete)
    self.calls.loads = self.calls.loads or {}
    self.calls.loads[#self.calls.loads + 1] = session_id
    self.handlers = handlers
    for _, update in ipairs(self.replay or {}) do
      handlers.on_session_update(update)
    end
    on_complete(self.load_err, self.load_err == nil and (self.load_result or {}) or nil)
  end
  return client
end

local function started(session_response)
  local client = fake_client(session_response)
  local session = Session:new({
    provider = "test-agent",
    get_instance = function(_name, on_ready)
      on_ready(client)
      return client
    end,
  })
  session:start()
  pump()
  return session, client, session:get_store()
end

describe("session start", function()
  it("creates the ACP session and publishes meta", function()
    local session, _, store = started({
      sessionId = "s1",
      models = {
        currentModelId = "sonnet",
        availableModels = { { modelId = "sonnet", name = "Sonnet" }, { modelId = "opus", name = "Opus" } },
      },
      modes = {
        currentModeId = "dev",
        availableModes = { { id = "dev", name = "Dev" } },
      },
    })
    assert.equal("idle", store.state.status)
    assert.equal("test-agent", store.state.meta.provider)
    assert.equal("fake-agent v1.0", store.state.meta.agent)
    assert.equal("sonnet", store.state.meta.model)
    assert.equal("dev", store.state.meta.mode)
    assert.equal("s1", store.state.meta.session_id)
    assert.is_true(session:is_ready())
  end)

  it("captures ACP-standard configOptions too", function()
    local session = started({
      sessionId = "s1",
      configOptions = {
        {
          id = "model-opt",
          category = "model",
          currentValue = "m1",
          options = { { value = "m1", name = "One" } },
        },
      },
    })
    assert.equal("m1", session:get_store().state.meta.model)
  end)

  it("recaptures agent-side config_option_update changes", function()
    local session, client = started({
      sessionId = "s1",
      configOptions = {
        {
          id = "model-opt",
          category = "model",
          name = "Model",
          currentValue = "m1",
          options = {
            { value = "m1", name = "One" },
            { value = "m2", name = "Two" },
          },
        },
        {
          id = "effort-opt",
          category = "thought_level",
          name = "Thinking effort",
          currentValue = "low",
          options = {
            { value = "low", name = "Low" },
            { value = "high", name = "High" },
          },
        },
      },
    })

    client.handlers.on_session_update({
      sessionUpdate = "config_option_update",
      configOptions = {
        {
          id = "model-opt",
          category = "model",
          name = "Model",
          currentValue = "m2",
          options = {
            { value = "m1", name = "One" },
            { value = "m2", name = "Two" },
          },
        },
        {
          id = "effort-opt",
          category = "thought_level",
          name = "Thinking effort",
          currentValue = "high",
          options = {
            { value = "low", name = "Low" },
            { value = "high", name = "High" },
          },
        },
      },
    })

    local kinds = session:config_kinds()
    assert.equal(2, #kinds)
    assert.equal("model", kinds[1].key)
    assert.equal("m2", kinds[1].current)
    assert.equal("thought_level", kinds[2].key)
    assert.equal("high", kinds[2].current)
    assert.equal("m2", session:get_store().state.meta.model)
  end)

  it("survives a config option that omits category (keys on id)", function()
    -- Some agents send configOptions without the spec's `category` field. That
    -- used to nil-index config[key] inside the scheduled create_session
    -- callback, aborting before _publish_meta so the sidebar stayed
    -- "(connecting)" and no config kinds were captured.
    local session = started({
      sessionId = "s1",
      configOptions = {
        {
          id = "reasoning",
          name = "Reasoning",
          currentValue = "high",
          options = { { value = "high", name = "High" }, { value = "low", name = "Low" } },
        },
      },
    })
    local store = session:get_store()
    -- meta published (session not stranded), and the kind is captured under its id
    assert.equal("s1", store.state.meta.session_id)
    local kinds = session:config_kinds()
    assert.equal(1, #kinds)
    assert.equal("reasoning", kinds[1].key)
    assert.equal("Reasoning", kinds[1].label)
    assert.equal("high", kinds[1].current)
    assert.is_true(session:is_ready())
  end)

  it("captures a category-bearing option even without a name (title-cased key)", function()
    local session = started({
      sessionId = "s1",
      configOptions = {
        {
          id = "tl-opt",
          category = "thought_level",
          currentValue = "med",
          options = { { value = "med", name = "Medium" } },
        },
      },
    })
    local kinds = session:config_kinds()
    assert.equal("thought_level", kinds[1].key)
    assert.equal("Thought level", kinds[1].label)
  end)

  it("skips a config option with neither category nor id", function()
    local session = started({
      sessionId = "s1",
      configOptions = {
        { currentValue = "x", options = { { value = "x", name = "X" } } },
      },
    })
    assert.equal("s1", session:get_store().state.meta.session_id)
    assert.equal(0, #session:config_kinds())
    assert.is_true(session:is_ready())
  end)

  it("reports a failed connection in the transcript", function()
    local client = fake_client()
    client.state = "error"
    local session = Session:new({
      provider = "test-agent",
      get_instance = function(_name, on_ready)
        on_ready(client)
        return client
      end,
    })
    session:start()
    pump()
    local store = session:get_store()
    assert.equal("idle", store.state.status)
    assert.truthy(store.state.entries[1].text:find("Failed to connect", 1, true))
    assert.is_false(session:is_ready())
  end)
end)

describe("session turns", function()
  it("submit echoes the user entry and drives a turn", function()
    local session, client, store = started()
    session:submit("run the tests")
    assert.same({ "run the tests" }, client.calls.prompts)
    assert.equal("user", store.state.entries[1].kind)
    assert.equal("thinking", store.state.status)

    client:end_turn()
    pump()
    assert.equal("idle", store.state.status)
  end)

  it("a prompt sent mid-turn is queued and drained on turn end", function()
    local session, client, store = started()
    session:submit("first")
    session:submit("second")
    assert.same({ "first" }, client.calls.prompts)
    assert.same({ "second" }, store:queued_texts())

    client:end_turn()
    pump()
    assert.same({ "first", "second" }, client.calls.prompts)
    assert.same({}, store:queued_texts())
  end)

  it("a queued prompt being edited is NOT sent from under the user (requests.md)", function()
    local session, client, store = started()
    session:submit("first")
    session:submit("second")
    -- the prompt box is sitting on "second" when the turn ends
    store:set_editing_queued(store.state.queued[1].id)

    client:end_turn()
    pump()
    assert.same({ "first" }, client.calls.prompts)
    assert.same({ "second" }, store:queued_texts())
    assert.equal("idle", store.state.status)

    -- editing finishes (box drops back to compose) → the held prompt drains
    store:set_editing_queued(nil)
    pump()
    assert.same({ "first", "second" }, client.calls.prompts)
    assert.same({}, store:queued_texts())
  end)

  it("a turn error lands in the transcript", function()
    local session, client, store = started()
    session:submit("boom")
    client:end_turn({ message = "exploded" })
    pump()
    local last = store.state.entries[#store.state.entries]
    assert.truthy(last.text:find("Turn failed: exploded", 1, true))
  end)

  it("steer cancels the turn and resends once it ends", function()
    local session, client = started()
    session:submit("original")
    session:steer("do this instead")
    assert.equal(1, client.calls.cancel_turns)
    assert.same({ "original" }, client.calls.prompts)

    client:end_turn() -- the cancelled turn's stop arrives
    pump()
    assert.same({ "original", "do this instead" }, client.calls.prompts)
  end)

  it("steer with no turn in flight is a plain submit", function()
    local session, client = started()
    session:steer("just send it")
    assert.same({ "just send it" }, client.calls.prompts)
    assert.equal(0, client.calls.cancel_turns)
  end)

  it("cancel stops the turn but KEEPS the queue; permissions answered cancelled", function()
    local session, client, store = started()
    session:submit("work")
    session:submit("queued")
    local answered = "UNSET"
    store:enqueue_permission({
      request = { toolCall = { toolCallId = "t1" }, options = {} },
      respond = function(option_id)
        answered = option_id
      end,
    })

    session:cancel()
    assert.equal(1, client.calls.cancel_turns)
    assert.equal("thinking", store.state.status) -- the provider still owns this turn
    -- the queue survives (requests.md: <C-c> cancels the turn, keeps the queue)…
    assert.same({ "queued" }, store:queued_texts())
    -- …but pending permissions are still answered cancelled (ACP requirement)
    assert.is_nil(answered) -- respond(nil) was called
    assert.equal(0, store.state.permission_count)

    -- the cancelled turn ends → the queue drains, moving straight on to the next
    client:end_turn()
    pump()
    assert.same({ "work", "queued" }, client.calls.prompts)
  end)

  it("sent prompts accumulate in the recall history", function()
    local session, client, store = started()
    session:submit("first") -- sent now
    session:submit("second") -- queued (turn in flight)
    assert.same({ "first" }, store.state.history) -- only the sent one so far

    client:end_turn()
    pump() -- "second" drains and is sent
    assert.same({ "first", "second" }, store.state.history)
  end)
end)

describe("session permissions and /new", function()
  it("respond_permission answers the head by index and pops it", function()
    local session, _, store = started()
    local answered
    store:enqueue_permission({
      request = {
        toolCall = { toolCallId = "t1" },
        options = { { optionId = "allow", name = "Allow" }, { optionId = "reject", name = "Reject" } },
      },
      respond = function(option_id)
        answered = option_id
      end,
    })
    session:respond_permission(2)
    assert.equal("reject", answered)
    assert.equal(0, store.state.permission_count)
  end)

  it("restore replaces the conversation: history replays without status flapping", function()
    local session, client, store = started()
    session:submit("stale prompt")
    client:end_turn()
    pump()

    client.replay = {
      { sessionUpdate = "user_message_chunk", content = { type = "text", text = "old question" } },
      { sessionUpdate = "agent_message_chunk", content = { text = "old answer" } },
    }
    client.load_result = {
      models = {
        currentModelId = "opus",
        availableModels = { { modelId = "opus", name = "Opus" } },
      },
    }
    local statuses = {}
    store:subscribe(function(state)
      statuses[#statuses + 1] = state.status
    end)

    session:restore("old-1")
    pump()

    -- The stale transcript is gone; the replayed history IS the transcript.
    assert.equal(2, #store.state.entries)
    assert.equal("old question", store.state.entries[1].text)
    assert.equal("old answer", store.state.entries[2].text)
    -- The replay never flaps the spinner: no generating/thinking seen.
    for _, s in ipairs(statuses) do
      assert.is_true(s ~= "generating" and s ~= "thinking", "status flapped to " .. s)
    end
    assert.equal("idle", store.state.status)
    -- The restored session is live: id adopted, config recaptured, usable.
    assert.is_true(session:is_ready())
    assert.equal("old-1", store.state.meta.session_id)
    assert.equal("opus", store.state.meta.model)
    session:submit("follow-up")
    assert.same({ "stale prompt", "follow-up" }, client.calls.prompts)
  end)

  it("a failed restore lands in the transcript and leaves the session not-ready", function()
    local session, client, store = started()
    client.load_err = { message = "no such session" }

    session:restore("gone")
    pump()

    local last = store.state.entries[#store.state.entries]
    assert.truthy(last.text:find("no such session", 1, true))
    assert.is_false(session:is_ready())
  end)

  it("start with restore loads the saved session instead of creating one", function()
    local client = fake_client()
    client.replay = {
      { sessionUpdate = "user_message_chunk", content = { type = "text", text = "old question" } },
    }
    local session = Session:new({
      provider = "test-agent",
      get_instance = function(_name, on_ready)
        on_ready(client)
        return client
      end,
    })
    session:start({ restore = "saved-1" })
    pump()

    assert.is_nil(client.calls.create_sessions)
    assert.same({ "saved-1" }, client.calls.loads)
    local store = session:get_store()
    assert.equal("old question", store.state.entries[1].text)
    assert.equal("saved-1", store.state.meta.session_id)
    assert.is_true(session:is_ready())
  end)

  it("/new resets the store and creates a fresh session", function()
    local session, client, store = started()
    session:submit("hello")
    store:set_meta({ provider = "kept" })

    session:submit("/new")
    pump()
    assert.equal(1, client.calls.cancel_sessions)
    assert.equal(2, client.calls.create_sessions)
    assert.same({}, store.state.entries)
    assert.equal("kept", store.state.meta.provider)
    assert.is_true(session:is_ready())
  end)
end)

describe("session config kinds", function()
  --- A session response carrying model AND a non-model/mode category
  --- (thought_level), the shape the details window consumes.
  local function response()
    return {
      sessionId = "s1",
      configOptions = {
        {
          id = "opt-model",
          category = "model",
          name = "Model",
          currentValue = "m1",
          options = { { value = "m1", name = "One" }, { value = "m2", name = "Two" } },
        },
        {
          id = "opt-effort",
          category = "thought_level",
          name = "Thinking effort",
          currentValue = "high",
          options = { { value = "low", name = "Low" }, { value = "high", name = "High" } },
        },
      },
    }
  end

  it("captures EVERY configOption category, in response order", function()
    local session = started(response())
    local kinds = session:config_kinds()
    assert.equal(2, #kinds)
    assert.equal("model", kinds[1].key)
    assert.equal("Model", kinds[1].label)
    assert.equal("m1", kinds[1].current)
    assert.same({ { id = "m1", label = "One" }, { id = "m2", label = "Two" } }, kinds[1].available)
    assert.equal("thought_level", kinds[2].key)
    assert.equal("Thinking effort", kinds[2].label)
    assert.equal("high", kinds[2].current)
  end)

  it("legacy models/modes surface as config kinds too", function()
    local session = started({
      sessionId = "s1",
      models = {
        currentModelId = "sonnet",
        availableModels = { { modelId = "sonnet", name = "Sonnet" }, { modelId = "opus", name = "Opus" } },
      },
      modes = {
        currentModeId = "dev",
        availableModes = { { id = "dev", name = "Dev" } },
      },
    })
    local kinds = session:config_kinds()
    assert.equal(2, #kinds)
    assert.equal("model", kinds[1].key)
    assert.equal("Model", kinds[1].label)
    assert.equal("sonnet", kinds[1].current)
    assert.equal("mode", kinds[2].key)
    assert.equal("Mode", kinds[2].label)
    assert.equal("dev", kinds[2].current)
  end)

  it("set_config applies via the client and updates current + meta label", function()
    local session, client, store = started(response())
    local applied
    session:set_config("thought_level", "low", function(ok)
      applied = ok
    end)
    pump()
    assert.same({ { "opt-effort", "low" } }, client.calls.set_config)
    assert.is_true(applied)
    assert.equal("low", session:config_kinds()[2].current)
    assert.equal("Low", store.state.meta.thought_level)
  end)

  it("set_config on an unknown kind or option is a no-op failure", function()
    local session, client = started(response())
    local results = {}
    session:set_config("nope", "x", function(ok)
      results[#results + 1] = ok
    end)
    session:set_config("model", "not-a-model", function(ok)
      results[#results + 1] = ok
    end)
    pump()
    assert.same({}, client.calls.set_config)
    assert.same({ false, false }, results)
  end)
end)

describe("session restore picker", function()
  local real_select

  before_each(function()
    real_select = vim.ui.select
  end)

  after_each(function()
    vim.ui.select = real_select
  end)

  --- Stub vim.ui.select: records each prompt's items and answers from
  --- `answers` in call order (nil = dismiss).
  --- @param answers (integer|nil)[] 1-based index to pick per select call
  --- @return table[] prompts { prompt = string, items = any[] } per call
  local function select_script(answers)
    local prompts = {}
    vim.ui.select = function(items, select_opts, on_choice)
      prompts[#prompts + 1] = { prompt = select_opts.prompt, items = items, format = select_opts.format_item }
      local pick = answers[#prompts]
      on_choice(pick and items[pick] or nil)
    end
    return prompts
  end

  it("lists saved sessions and restores the pick", function()
    local session, client = started()
    client.saved_sessions = {
      { sessionId = "old-1", title = "Fix the bug", updatedAt = "2026-07-04T10:30:00Z" },
      { sessionId = "old-2", title = nil, updatedAt = nil },
    }
    local prompts = select_script({ 1 })

    session:show_restore_picker()
    pump()

    assert.equal(1, #prompts)
    assert.equal(2, #prompts[1].items)
    assert.equal("2026-07-04 10:30 - Fix the bug", prompts[1].format(prompts[1].items[1]))
    assert.equal("unknown date - (no title)", prompts[1].format(prompts[1].items[2]))
    assert.same({ "old-1" }, client.calls.loads)
  end)

  it("a non-empty transcript needs confirmation — Cancel restores nothing", function()
    local session, client = started()
    session:submit("in progress")
    client.saved_sessions = { { sessionId = "old-1", title = "t", updatedAt = "2026-07-04T10:30:00Z" } }
    local prompts = select_script({ 1, 1 }) -- pick the session, then "Cancel"

    session:show_restore_picker()
    pump()

    assert.equal(2, #prompts)
    assert.equal("Cancel", prompts[2].items[1])
    assert.is_nil(client.calls.loads)

    -- Confirming does restore.
    select_script({ 1, 2 })
    session:show_restore_picker()
    pump()
    assert.same({ "old-1" }, client.calls.loads)
  end)

  it("no saved sessions → no picker", function()
    local session, client = started()
    client.saved_sessions = {}
    local prompts = select_script({})

    session:show_restore_picker()
    pump()

    assert.equal(0, #prompts)
    assert.is_nil(client.calls.loads)
  end)

  it("a list error → no picker", function()
    local session, client = started()
    client.list_err = { message = "unsupported" }
    local prompts = select_script({})

    session:show_restore_picker()
    pump()

    assert.equal(0, #prompts)
    assert.is_nil(client.calls.loads)
  end)
end)

-- Under sandbox mode on the agent wakes up in an empty read-only stand-in for
-- the project. Its builtin WRITES fail loudly there, but its READS succeed
-- against the emptiness — so without being told, an agent concludes the
-- project is empty and reports that as fact (observed against a live
-- opencode session). The note is how it learns where the real project is.
describe("session sandbox steering", function()
  --- a started session whose client claims mode on, recording FULL prompts
  local function sandboxed(mode)
    local session, client, store = started()
    client.sandbox_mode = mode
    client.sent = {}
    function client:send_prompt(_sid, prompt, callback)
      self.sent[#self.sent + 1] = prompt
      self._prompt_cbs[#self._prompt_cbs + 1] = callback
    end
    return session, client, store
  end

  it("rides on the first prompt of a mode-on session, ahead of the user's text", function()
    local session, client, store = sandboxed("on")
    session:submit("what does this project do?")
    pump()

    assert.equal(2, #client.sent[1])
    assert.truthy(client.sent[1][1].text:find("weave_request_access", 1, true))
    assert.equal("what does this project do?", client.sent[1][2].text)
    -- a separate block, so the transcript still echoes only what was typed
    assert.equal("what does this project do?", store.state.entries[1].text)
  end)

  it("only the first prompt carries it", function()
    local session, client = sandboxed("on")
    session:submit("one")
    pump()
    client:end_turn()
    pump()
    session:submit("two")
    pump()

    assert.equal(1, #client.sent[2])
    assert.equal("two", client.sent[2][1].text)
  end)

  it("an unsandboxed session sends the prompt untouched", function()
    local session, client = sandboxed("off")
    session:submit("hello")
    pump()

    assert.equal(1, #client.sent[1])
    assert.equal("hello", client.sent[1][1].text)
  end)
end)

describe("session attachments", function()
  local Attachments = require("weave.attachments")
  local saved_runtime

  --- A staged attachment (the file itself is irrelevant here — only that the
  --- path is one the sandbox binds).
  local function staged(name, mime_bytes)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local path = dir .. "/" .. name
    local f = assert(io.open(path, "wb"))
    f:write(mime_bytes or "PNGDATA")
    f:close()
    return assert(Attachments.stage(path))
  end

  before_each(function()
    saved_runtime = vim.env.XDG_RUNTIME_DIR
    vim.env.XDG_RUNTIME_DIR = vim.fn.tempname()
    vim.fn.mkdir(vim.env.XDG_RUNTIME_DIR, "p")
    Attachments._reset()
  end)

  after_each(function()
    Attachments.clear()
    vim.env.XDG_RUNTIME_DIR = saved_runtime
    Attachments._reset()
  end)

  it("sends a resource_link to the STAGED path — what the agent can open", function()
    local session, client, store = started()
    local att = staged("shot.png")
    store:add_attachment(att)
    session:submit("what is in this?")
    pump()

    local blocks = client.calls.blocks[1]
    assert.equal("what is in this?", blocks[1].text)
    local link = blocks[#blocks]
    assert.equal("resource_link", link.type)
    assert.equal(att.uri, link.uri)
    assert.equal("shot.png", link.name)
    assert.equal("image/png", link.mimeType)
  end)

  it("adds the bytes as an image block when the provider takes them", function()
    local session, client, store = started()
    client.agent_capabilities = { promptCapabilities = { image = true } }
    store:add_attachment(staged("shot.png"))
    session:submit("look")
    pump()

    local blocks = client.calls.blocks[1]
    assert.equal("image", blocks[2].type)
    assert.equal("image/png", blocks[2].mimeType)
    assert.equal(vim.base64.encode("PNGDATA"), blocks[2].data)
    -- ...and the link is still there, for an agent that would rather read it
    assert.equal("resource_link", blocks[3].type)
  end)

  it("belongs to ONE message: cleared on send, echoed on the entry", function()
    local session, client, store = started()
    store:add_attachment(staged("a.png"))
    session:submit("first")
    pump()
    assert.same({}, store.state.attachments)
    assert.equal("a.png", store.state.entries[1].attachments[1].name)

    client:end_turn()
    pump()
    session:submit("second")
    pump()
    -- the second prompt carries text only
    assert.equal(1, #client.calls.blocks[2])
  end)

  it("can be dropped before it is sent", function()
    local _, _, store = started()
    store:add_attachment(staged("a.png"))
    store:add_attachment(staged("b.png"))
    store:remove_attachment(1)
    assert.equal(1, #store.state.attachments)
    assert.equal("b.png", store.state.attachments[1].name)
  end)
end)

-- Steering is cancel-then-resend, so whatever is waiting to be resent has to
-- survive a SECOND interruption arriving before the turn has finished dying.
-- It used to be one slot, which silently dropped one of them — and tutor mode
-- steers on a timer, so the collision stops being hypothetical.
describe("session steer queue", function()
  for event, status in pairs({ agent_thought_chunk = "thinking", agent_message_chunk = "generating" }) do
    it("steers immediately while " .. status .. " with no active tool", function()
      local session, client, store = started()
      session:submit("work")
      client.handlers.on_session_update({ sessionUpdate = event, content = { type = "text", text = "streaming" } })
      assert.equal(status, store.state.status)
      session:view_handlers().on_steer("change course")
      assert.equal(1, client.calls.cancel_turns)
      assert.equal(1, #client.calls.prompts)
      client:end_turn(); pump()
      assert.equal("change course", client.calls.prompts[2])
    end)
  end

  it("waits for every live tool, then batches steers ahead of normal sends", function()
    local s, c, store = started()
    s:submit("working")
    local function tool(id, status)
      c.handlers.on_tool_call_update({ tool_call_id = id, status = status })
    end
    tool("a", "in_progress"); tool("b", "pending")
    s:submit("later"); s:steer("one"); s:steer("two")
    assert.same({ "one", "two", "later" }, store:queued_texts())
    tool("a", "failed"); pump()
    assert.equal(0, c.calls.cancel_turns)
    tool("b", "completed"); tool("c", "pending"); pump()
    assert.equal(0, c.calls.cancel_turns)
    tool("c", "completed"); pump()
    assert.equal(1, c.calls.cancel_turns)
    c:end_turn(); pump()
    assert.equal("one", c.calls.blocks[2][1].text)
    assert.equal("two", c.calls.blocks[2][2].text)
    assert.same({ "later" }, store:queued_texts())
  end)

  it("interrupt and send bypasses an unfinished tool and carries waiting steers", function()
    local s, c = started()
    s:submit("working")
    c.handlers.on_tool_call({ tool_call_id = "a", status = "in_progress" })
    s:steer("one"); s:interrupt_and_send("now")
    assert.equal(1, c.calls.cancel_turns)
    c:end_turn(); pump()
    assert.equal("one", c.calls.blocks[2][1].text)
    assert.equal("now", c.calls.blocks[2][2].text)
  end)

  it("binds feedback to the submitted row, not to whichever sends next", function()
    local s, c, store = started()
    local feedback = require("weave.feedback_store")
    local function note(body)
      return feedback.add({ bufnr = vim.api.nvim_get_current_buf(), range = { lnum = 1 }, body = body })
    end
    s:submit("working")
    local id = note("only on normal").id
    s:view_handlers().on_submit("normal")
    note("only on steer")
    local formatted = require("weave.feedback_format").format(feedback.item_for(s))
    s:view_handlers().on_steer("steer first")
    c:end_turn(); pump()
    local wire = vim.inspect(c.calls.blocks[2])
    assert.truthy(wire:find("only on steer", 1, true))
    assert.is_nil(wire:find("only on normal", 1, true))
    assert.equal("normal", store.state.queued[1].text)
    store:remove_queued(store.state.queued[1].id)
    assert.equal(id, feedback.item_for(s).comments[1].id)
    assert.same({ "working", "steer first" }, store.state.history)
    feedback._reset()
    local expected = "steer first\n\n" .. formatted
    assert.same({ { type = "text", text = expected } }, c.calls.blocks[2])
    assert.equal(2, #store.state.entries)
    assert.equal("user", store.state.entries[2].kind)
    assert.equal(expected, store.state.entries[2].text)
    assert.equal("steer first", store:transcript():prompt_before(3))
  end)

  it("keeps each comment with its own batched steer and edit diffs separate", function()
    local session, client, store = started()
    session:submit("working")
    store:enqueue_prompt("first", "steer", {
      { kind = "tutor", text = "a diff", label = "Changed files" },
      { kind = "user", text = "first comment" },
    })
    store:enqueue_prompt("second", "steer", { { kind = "user", text = "second comment" } })
    client:end_turn(); pump()
    local entries, blocks = store.state.entries, client.calls.blocks[2]
    assert.equal(3, #blocks)
    assert.equal(4, #entries)
    assert.equal("first\n\nfirst comment", blocks[1].text)
    assert.equal("a diff", blocks[2].text)
    assert.equal("second\n\nsecond comment", blocks[3].text)
    assert.equal(blocks[1].text, entries[2].text)
    assert.equal("tutor", entries[3].kind)
    assert.equal(blocks[2].text, entries[3].payload)
    assert.equal(blocks[3].text, entries[4].text)
    assert.same({ "working", "first", "second" }, store.state.history)
  end)

  it("keeps an earlier system flush before a later steer in the same batch", function()
    local s, c = started()
    s:submit("work")
    s:send_system({ text = "already waiting", interrupt = true })
    s:steer("my steer")
    c:end_turn(); pump()
    assert.equal("already waiting", c.calls.blocks[2][1].text)
    assert.equal("my steer", c.calls.blocks[2][2].text)
  end)

  it("does not capture disabled feedback or change a row when the setting flips", function()
    local s, c = started()
    local settings = require("weave.settings").for_session(s)
    local notes = require("weave.feedback_store")
    local note = notes.add({ bufnr = vim.api.nvim_get_current_buf(), range = { lnum = 1 }, body = "for later" })
    settings:set("flush_with_next_message", false)
    s:submit("work")
    s:view_handlers().on_submit("without")
    settings:set("flush_with_next_message", true)
    c:end_turn(); pump()
    assert.equal(1, #c.calls.blocks[2])
    assert.equal(note.id, notes.item_for(s).comments[1].id)
    s:view_handlers().on_submit("with")
    settings:set("flush_with_next_message", false)
    c:end_turn(); pump()
    assert.equal(1, #c.calls.blocks[3])
    assert.truthy(c.calls.blocks[3][1].text:find("for later", 1, true))
    assert.is_nil(notes.item_for(s))
  end)

  it("delivers two steers that land during one dying turn, in order", function()
    local session, client = started()
    session:submit("go")
    pump()
    session:steer("wait")
    session:steer("actually this")
    pump()

    -- one cancel, not two: the turn is already dying
    assert.equal(1, client.calls.cancel_turns)
    client:end_turn()
    pump()

    local blocks = client.calls.blocks[2]
    assert.equal(2, #blocks)
    assert.equal("wait", blocks[1].text)
    assert.equal("actually this", blocks[2].text)
  end)

  it("still drains the ordinary queue after the steers", function()
    local session, client, store = started()
    session:submit("go")
    pump()
    session:submit("queued")
    session:steer("first")
    pump()
    client:end_turn()
    pump()

    assert.equal("first", client.calls.blocks[2][1].text)
    client:end_turn()
    pump()
    assert.equal("queued", client.calls.prompts[3])
    assert.equal(0, #store.state.queued)
  end)

  it("cancel drops queued steers", function()
    local session, client = started()
    session:submit("go")
    pump()
    session:steer("never mind")
    session:cancel()
    pump()
    client:end_turn()
    pump()
    assert.equal(1, #client.calls.prompts)
  end)
end)

-- Tutor mode sends diffs, not messages the user typed. They must not read as
-- the user's words in the transcript, and must not join the prompt recall
-- history — <Up> is for prompts, and a diff blob there is unusable.
describe("session system sends", function()
  it("appends its own entry kind carrying the payload, and no user entry", function()
    local session, client, store = started()
    session:send_system({ label = "3 files changed", text = "--- a/x\n+++ b/x\n" })
    pump()

    local entry = store.state.entries[1]
    assert.equal("tutor", entry.kind)
    assert.equal("3 files changed", entry.text)
    assert.equal("--- a/x\n+++ b/x\n", entry.payload)
    assert.equal("--- a/x\n+++ b/x\n", client.calls.blocks[1][1].text)
  end)

  it("stays out of the prompt recall history", function()
    local session, _, store = started()
    session:submit("a real prompt")
    pump()
    session:send_system({ label = "edits", text = "diff" })
    pump()
    assert.same({ "a real prompt" }, store.state.history)
  end)

  it("interrupts the turn in flight when asked to", function()
    local session, client = started()
    session:submit("go")
    pump()
    session:send_system({ label = "edits", text = "diff", interrupt = true })
    pump()
    assert.equal(1, client.calls.cancel_turns)

    client:end_turn()
    pump()
    assert.equal("diff", client.calls.blocks[2][1].text)
  end)

  it("queues behind the turn in flight when not asked to interrupt", function()
    local session, client = started()
    session:submit("go")
    pump()
    session:send_system({ label = "edits", text = "diff" })
    pump()
    assert.equal(0, client.calls.cancel_turns)
    assert.equal(1, #client.calls.prompts)

    client:end_turn()
    pump()
    assert.equal("diff", client.calls.blocks[2][1].text)
  end)

  -- A user steer and a tutor flush racing for the same dying turn both land,
  -- each rendered as what it is.
  it("rides the same queue as a user steer without displacing it", function()
    local session, client, store = started()
    session:submit("go")
    pump()
    session:steer("hold on")
    session:send_system({ label = "edits", text = "diff", interrupt = true })
    pump()
    client:end_turn()
    pump()

    local blocks = client.calls.blocks[2]
    assert.equal(2, #blocks)
    assert.equal("hold on", blocks[1].text)
    assert.equal("diff", blocks[2].text)
    assert.equal("user", store.state.entries[2].kind)
    assert.equal("tutor", store.state.entries[3].kind)
  end)

  -- The delivery contract tutor mode's revision cursor rides on: ACCEPTED is
  -- not DELIVERED. on_sent fires when the message actually reaches the wire,
  -- on_dropped when a queue wipe kills it first, and a not-ready session
  -- refuses outright with a false return.
  it("reports acceptance and fires on_sent immediately on an idle session", function()
    local session = started()
    local sent = 0
    local accepted = session:send_system({
      label = "edits",
      text = "diff",
      on_sent = function()
        sent = sent + 1
      end,
    })
    pump()
    assert.is_true(accepted)
    assert.equal(1, sent)
  end)

  it("fires on_sent only once a parked message goes out with the next turn", function()
    local session, client = started()
    session:submit("go")
    pump()
    local sent = 0
    local accepted = session:send_system({
      label = "edits",
      text = "diff",
      on_sent = function()
        sent = sent + 1
      end,
    })
    pump()
    assert.is_true(accepted)
    assert.equal(0, sent) -- parked behind the active turn

    client:end_turn()
    pump()
    assert.equal(1, sent)
  end)

  it("fires on_dropped, never on_sent, when cancel wipes the parked message", function()
    local session, client = started()
    session:submit("go")
    pump()
    local sent, dropped = 0, 0
    session:send_system({
      label = "edits",
      text = "diff",
      on_sent = function()
        sent = sent + 1
      end,
      on_dropped = function()
        dropped = dropped + 1
      end,
    })
    pump()
    session:cancel()
    pump()
    client:end_turn()
    pump()

    assert.equal(0, sent)
    assert.equal(1, dropped)
    assert.equal(1, #client.calls.prompts) -- the diff never reached the wire
  end)

  it("refuses outright when the session is not ready", function()
    local session = Session:new({
      provider = "test-agent",
      get_instance = function()
        return nil
      end,
    })
    local dropped = 0
    local accepted = session:send_system({
      label = "edits",
      text = "diff",
      on_dropped = function()
        dropped = dropped + 1
      end,
    })
    assert.is_false(accepted)
    assert.equal(0, dropped) -- a refusal is the return value, not a drop event
  end)

  it("does not consume pending attachments, which belong to the user's message", function()
    local session, _, store = started()
    store:add_attachment({
      name = "a.png",
      path = "/tmp/a.png",
      uri = "file:///tmp/a.png",
      mime = "image/png",
      size = 7,
    })
    session:send_system({ label = "edits", text = "diff" })
    pump()
    assert.equal(1, #store.state.attachments)
  end)
end)
