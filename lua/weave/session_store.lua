-- The session state container: a plain-Lua single source of truth. The ACP
-- bridge mutates this store; the fibrous view subscribes and re-renders as a
-- pure projection of `state`. Contract carried over from agentic's
-- reactive/session_store.lua, with nui-components signals replaced by plain
-- snapshots + a subscriber list.
--
-- ── The reassign discipline ─────────────────────────────────────────────────
--
-- Every mutation REASSIGNS `store.state` (a shallow copy with the changed
-- fields replaced by fresh tables); nothing reachable from a published
-- snapshot is ever mutated in place. Consequences the view relies on:
--   * old snapshots stay valid — a subscriber can diff prev vs next by
--     reference (`prev.entries ~= next.entries` means the transcript changed).
--   * UNCHANGED values keep their identity, down to individual entry objects.
--     fibrous's `memo = true` bailout shallow-compares props, so a transcript
--     of N entries where one streamed re-renders exactly one component — but
--     only if the other N-1 entry tables are the same references as last
--     frame. The specs assert this with rawequal.
-- Subscribers fire synchronously, once per mutation, with the new state;
-- coalescing bursts (streaming!) into frames is the view's job, not ours.

local History = require("weave.transcript_history")

--- A chat entry as rendered by the view. Tool calls keep their data in the
--- parallel keyed `tool_calls` table (so live updates are O(1)), but appear
--- in this ordered list as a lightweight `tool_call` marker so they render at
--- the point in the conversation where they occurred — not bunched at the end.
--- @class weave.store.ChatEntry
--- @field kind "user" | "agent" | "thought" | "tool_call" | "tutor"
--- @field text? string Present for user/agent/thought entries
--- @field payload? string Tutor payload hidden behind its summary
--- @field attachments? weave.Attachment[] Files sent with a user entry
--- @field tool_call_id? string Present for tool_call markers; key into tool_calls

--- @class weave.store.QueuedPrompt
--- @field id integer
--- @field text string
--- @field mode? "steer"
--- @field order? integer
--- @field bundle? weave.session.Message[]

--- @class weave.store.State
--- @field entries weave.store.ChatEntry[] Ordered chat transcript
--- @field awaiting_tool_calls table<string, boolean> All calls with an outstanding permission request
--- @field awaiting_inputs? table[]|boolean[] Inputs of client-side approvals, or true for an unknown input
--- @field fold_all_request? {expanded: boolean} Last explicit expand/collapse-all action
--- @field tool_calls table<string, table> Tool call blocks keyed by tool_call_id
--- @field tool_call_order string[] Insertion order for stable rendering
--- @field expanded table<string, boolean> Per-tool-call expansion, keyed by tool_call_id (absent/false = collapsed)
--- @field plan table[] Latest plan snapshot (ACP PlanEntry[])
--- @field status "idle" | "thinking" | "generating" | "busy" Spinner/activity state
--- @field permission weave.store.PendingPermission|nil HEAD of the permission queue (the one shown); nil when none pending
--- @field permission_count integer Pending permission requests (head + waiting), for "1 of N" display
--- @field attachments weave.Attachment[] Files staged for the NEXT prompt (cleared when it is sent)
--- @field queued weave.store.QueuedPrompt[] Editable human prompts; steers form a FIFO prefix.
--- @field editing_queued integer|nil Id of the queued prompt the box is currently editing; the drain HOLDS while it is at the head (a prompt is never sent from under the user)
--- @field history string[] Sent prompts, oldest -> newest, for prompt-box recall (consecutive dups collapsed)
--- @field meta weave.store.SessionMeta Provider/agent/model/mode metadata
--- @field auth_status? weave.acp.AuthStatus Live connection snapshot, never part of conversation metadata
--- @field hint string Rotating UI hint shown in the sidebar (rotated each turn)
--- @field commands table[] Slash-command completion items (always includes /new)
--- @field usage weave.store.Usage|nil Session usage (context tokens + cost) from usage_update; nil until first reported
--- @field window_start integer First rendered entry
--- @field reveal_request? {sequence: integer} Most recent explicit source navigation
--- @field window_end? integer Last rendered entry when showing an older bounded window
--- @field transcript_sources? boolean Enable per-byte render provenance after the first comment

--- @class weave.store.SessionMeta
--- @field title? string Agent-provided session title
--- @field updated_at? string Agent-provided session update timestamp
--- @field provider? string Provider display name (e.g. "Kiro ACP")
--- @field agent? string Agent name + version
--- @field model? string Current model id
--- @field mode? string Current mode / agent id
--- @field session_id? string

--- @class weave.store.Usage
--- @field used? integer Context tokens used
--- @field size? integer Context window size (total tokens)
--- @field percentage? number Context window percentage when token totals are unavailable
--- @field breakdown? table Provider-specific context composition details
--- @field cost? { amount: number, currency: string } Session cost so far, when the agent reports it

--- @class weave.store.PendingPermission
--- @field request table The ACP session/request_permission params
--- @field respond fun(option_id: string|nil): nil

--- Rotating sidebar hints: short, keybind-oriented tips; one shown at a time,
--- rotated on each turn end (see rotate_hint / the session's turn-end handler).
local HINTS = {
  "za toggles a tool call · zR expand all · zM collapse all",
  "<CR> on [+]/[-] toggles a tool call; za works anywhere in the entry",
  "<C-s> queues · <C-x> steers after tools finish · <C-S-x> interrupts now",
  "<C-c> cancels the running turn",
  ";;t thinking · ;;d edit diffs · ;;c prettify markdown · ;;f lock scrolling",
  "Prompts sent mid-turn are queued and run when the turn ends",
  ";;1..;;9 answer a permission prompt by its option number",
  ";;p cycles permission presets",
  "/new starts a fresh conversation",
}

--- A random hint from HINTS. Varying by call (not deterministic) is intended —
--- this is UI flavour, not workflow logic.
--- @return string hint
local function random_hint()
  return HINTS[math.random(#HINTS)]
end

--- The always-present `/new` command, in Neovim completion-item shape. Agents
--- may also send `new`; to_completion_items dedupes so it appears once.
local NEW_COMMAND = {
  word = "new",
  menu = "Start a new session",
  info = "Start a new session",
  kind = "/",
  icase = 1,
}

--- Normalise ACP available-commands into Neovim completion items: require
--- name+description, skip names with spaces and the agent-internal `clear`,
--- and guarantee `/new` is present.
--- @param available table[] ACP AvailableCommand[]
--- @return table[] items
local function to_completion_items(available)
  local items = {}
  local has_new = false
  for _, cmd in ipairs(available or {}) do
    if cmd.name and cmd.description and not cmd.name:match("%s") and cmd.name ~= "clear" then
      if cmd.name == "new" then
        has_new = true
      end
      items[#items + 1] = {
        word = cmd.name,
        menu = cmd.description,
        info = cmd.description,
        kind = "/",
        icase = 1,
      }
    end
  end
  if not has_new then
    items[#items + 1] = NEW_COMMAND
  end
  return items
end

-- ── Response-bearing requests: the queue pattern ────────────────────────────
--
-- Some agent→client ACP requests REQUIRE a response: the agent blocks on its
-- JSON-RPC id until we answer. `session/request_permission` is the only one
-- the UI mediates (fs/read|write are answered directly in ACPClient). The
-- agent can fire MANY at once — a read tool without trusted permission
-- reading 5 files spawns 5 concurrent permission requests.
--
-- THE BUG THIS PREVENTS: a single-slot `permission` field made each new
-- request overwrite the previous one. The overwritten request's `respond`
-- closure was lost, so its agent-side id was never answered → that tool call
-- hung in `pending` forever, and the prompt for it never reached the user.
--
-- THE PATTERN: hold ALL unanswered requests in a FIFO queue. Each carries its
-- own `respond` closure (which closes over the correct JSON-RPC id), so none
-- is ever dropped. Exactly one — the head — is surfaced at a time
-- (`state.permission`); answering it pops the head, fires that one's respond,
-- and promotes the next. Removal-by-id (terminal tool status) answers the
-- removed request `cancelled` so the agent is never left waiting.
--
-- This is the reusable shape for ANY future response-bearing request the UI
-- mediates: never store a single in-flight obligation in a scalar slot; queue
-- them, surface one, and guarantee every queued closure is eventually called
-- (answered or cancelled).

-- Permission POLICY (which requests are auto-answered, and how) lives in the
-- editor-global engine, weave.permissions — the bridge resolves every
-- request through the active preset there. This store only owns the QUEUE of
-- requests that resolution surfaced to the user.

--- Reorder a permission request's options so the ALLOW options come first —
--- the ;;1 slot always approves, whatever order the provider sent them in
--- (claude-agent-acp sometimes puts the reject first, betraying muscle memory).
--- allow_once before allow_always (the "approve once" slot, matching
--- auto_option_for's preference); everything else keeps its original relative
--- order. Pure + stable (the option tables are shared, only the array reorders),
--- so display numbering, the sidebar, and ;;n answering all stay consistent.
--- @param options table[]|nil ACP PermissionOption[]
--- @return table[] reordered
local function order_permission_options(options)
  local once, always, rest = {}, {}, {}
  for _, opt in ipairs(options or {}) do
    if opt.kind == "allow_once" then
      once[#once + 1] = opt
    elseif opt.kind == "allow_always" then
      always[#always + 1] = opt
    else
      rest[#rest + 1] = opt
    end
  end
  local out = {}
  for _, list in ipairs({ once, always, rest }) do
    for _, opt in ipairs(list) do
      out[#out + 1] = opt
    end
  end
  return out
end

--- @class weave.store.SessionStore
--- @field state weave.store.State The current snapshot (never mutated in place)
--- @field _file_changes? table<string, { old?: string[], new: string[], path?: string, buffer?: integer }> Successful change snapshots retained with this conversation
--- @field _transcript weave.transcript.History Stable entry metadata over the canonical state
--- @field _subscribers fun(state: weave.store.State)[]
--- @field _permission_queue weave.store.PendingPermission[] FIFO of pending permission requests; state.permission mirrors the head
local SessionStore = {}
SessionStore.__index = SessionStore

--- @return weave.transcript.History
function SessionStore:transcript() return self._transcript end

--- Per-byte rendering provenance is only needed after the first comment.
function SessionStore:enable_transcript_sources()
  if self.state.transcript_sources then return end
  self:_commit(function(draft) draft.transcript_sources = true end)
end

-- Exposed for the view and unit tests.
SessionStore.order_permission_options = order_permission_options
SessionStore.HINTS = HINTS

-- Transcript tail-window size: the view renders only the last WINDOW entries by
-- default (entries[window_start .. #entries]); older ones collapse behind an
-- "older messages" expander. Bounds relayout/resize cost on monstrous sessions
-- (see open_tasks_and_issues.md — layout is O(rendered content), not O(history)).
SessionStore.WINDOW = 30

--- @return weave.store.SessionStore store
function SessionStore:new()
  local instance = {
    --- @type weave.store.State
    state = {
      entries = {},
      tool_calls = {},
      tool_call_order = {},
      expanded = {},
      plan = {},
      status = "idle",
      permission = nil,
      permission_count = 0,
      awaiting_tool_calls = {},
      queued = {},
      attachments = {},
      history = {},
      meta = {},
      hint = random_hint(),
      commands = to_completion_items({}),
      usage = nil,
      -- index of the oldest entry the transcript currently renders (tail window)
      window_start = 1,
    },
    _subscribers = {},
    _permission_queue = {},
    _transcript = History.new(),
  }
  return setmetatable(instance, self)
end

--- Subscribe to state changes. `fn(state)` fires synchronously after every
--- mutation with the new snapshot. Returns an unsubscribe function.
--- @param fn fun(state: weave.store.State)
--- @return fun() unsubscribe
function SessionStore:subscribe(fn)
  local subs = self._subscribers
  subs[#subs + 1] = fn
  return function()
    for i, f in ipairs(subs) do
      if f == fn then
        table.remove(subs, i)
        return
      end
    end
  end
end

--- Publish the next snapshot: shallow-copy the current state, let `mutate`
--- reassign fields on the draft (fresh tables only — never touch values the
--- old snapshot reaches), swap it in, notify. Every mutation funnels through
--- here, so "one mutation, one notify" holds by construction.
--- @private
--- @param mutate fun(draft: weave.store.State)
function SessionStore:_commit(mutate)
  local draft = {}
  for k, v in pairs(self.state) do
    draft[k] = v
  end
  mutate(draft)
  self.state = draft
  -- iterate a copy so subscribers may unsubscribe (themselves) mid-notify
  for _, fn in ipairs({ unpack(self._subscribers) }) do
    fn(draft)
  end
end

--- Advance the tail window forward so the transcript renders at most WINDOW
--- entries. The PANEL calls this on content growth ONLY while the view is
--- following (pinned to the bottom), so the entries that fall out the top are
--- off-screen and the collapse is invisible; scrolled-up (not following) the
--- panel leaves the window frozen so history the reader is on never shifts.
--- Forward-only + change-guarded: no spurious notifies.
function SessionStore:follow_window()
  local target = math.max(1, #self.state.entries - SessionStore.WINDOW + 1)
  if target <= self.state.window_start and not self.state.window_end then
    return
  end
  self:_commit(function(draft)
    draft.window_start = target
    draft.window_end = nil
    draft.reveal_request = nil
  end)
end

--- Reveal a bounded window around an exact canonical entry, not a quote match.
function SessionStore:reveal_entry(sequence)
  local first = math.max(1, sequence - 3)
  self:_commit(function(draft)
    draft.reveal_request = {sequence = sequence}
    draft.window_start = first
    draft.window_end = math.min(#draft.entries, first + SessionStore.WINDOW - 1)
  end)
end

--- Reveal the previous WINDOW older entries through the explicit expander.
--- @param first_visible? integer Canonical start of a group spanning the window boundary
function SessionStore:reveal_older(first_visible)
  local first = math.min(self.state.window_start, first_visible or self.state.window_start)
  local target = math.max(1, first - SessionStore.WINDOW)
  if target == self.state.window_start then
    return
  end
  self:_commit(function(draft)
    draft.window_start = target
  end)
end

--- Append a chat entry (reassigning the list — see the discipline note).
--- @param entry weave.store.ChatEntry
--- @param prompt_text? string Original user text when entry.text also includes bundled feedback
function SessionStore:append_entry(entry, prompt_text)
  self:_commit(function(draft)
    local entries = vim.list_extend({}, draft.entries)
    entries[#entries + 1] = entry
    self._transcript:append(entry, nil, prompt_text)
    draft.entries = entries
  end)
end

--- Append text to the last entry when it matches `kind`, else start a new
--- one. Agent/thought chunks stream token-by-token; coalescing avoids one
--- entry per token. The growing entry is REPLACED with a new object (its
--- siblings keep their identity), so a memo'd per-entry view re-renders
--- exactly the streaming component.
--- @param kind "agent" | "thought"
--- @param text string
function SessionStore:append_streaming_text(kind, text)
  if text == "" then
    return
  end
  self:_commit(function(draft)
    local entries = vim.list_extend({}, draft.entries)
    local last = entries[#entries]
    if last and last.kind == kind then
      entries[#entries] = { kind = kind, text = last.text .. text }
      self._transcript:replace(#entries, entries[#entries])
    else
      entries[#entries + 1] = { kind = kind, text = text }
      self._transcript:append(entries[#entries])
    end
    draft.entries = entries
  end)
end

--- Insert or update a tool call block by id, preserving first-seen order.
--- First sight also places a `tool_call` marker in the transcript timeline at
--- the point the call appeared, so it renders inline with surrounding
--- messages; subsequent updates only touch the keyed block.
--- @param block table Must carry `tool_call_id`
function SessionStore:upsert_tool_call(block)
  local id = block.tool_call_id
  self:_commit(function(draft)
    local calls = vim.tbl_extend("force", {}, draft.tool_calls)
    local existing = calls[id]
    if existing then
      calls[id] = vim.tbl_deep_extend("force", existing, block)
      local seq = self._transcript.by_tool[id]
      self._transcript:replace(seq, draft.entries[seq], calls[id])
    else
      calls[id] = block

      local order = vim.list_extend({}, draft.tool_call_order)
      order[#order + 1] = id
      draft.tool_call_order = order

      local entries = vim.list_extend({}, draft.entries)
      entries[#entries + 1] = { kind = "tool_call", tool_call_id = id }
      self._transcript:append(entries[#entries], block)
      draft.entries = entries
    end
    draft.tool_calls = calls
  end)
end

--- Flip one tool call's expansion.
--- @param tool_call_id string
function SessionStore:toggle_tool_call(tool_call_id)
  self:_commit(function(draft)
    local expanded = vim.tbl_extend("force", {}, draft.expanded)
    expanded[tool_call_id] = not expanded[tool_call_id] or nil
    draft.expanded = expanded
  end)
end

--- Expand or collapse every known tool call at once. Collapsing resets to an
--- empty table; expanding seeds every ordered id true.
--- @param value boolean
function SessionStore:set_all_expanded(value)
  self:_commit(function(draft)
    local expanded = {}
    if value then
      for _, id in ipairs(draft.tool_call_order) do
        expanded[id] = true
      end
    end
    draft.expanded = expanded
    draft.fold_all_request = { expanded = value }
  end)
end

--- Set the task/plan list, recording its SOURCE so two providers of plan data
--- don't clobber each other. The standard ACP plan channel ("acp") is
--- authoritative: once an agent has sent a real ACP plan, the Kiro tool-call
--- mirror ("tool") must NOT overwrite it. Same-source updates always replace
--- (ACP's contract is "send the full list each time").
--- @param entries table[] ACP PlanEntry[]
--- @param source "acp" | "tool" | nil Defaults to "acp" (the standard channel)
--- @return boolean applied false if a lower-priority source was ignored
function SessionStore:set_plan(entries, source)
  source = source or "acp"
  if source == "tool" and self._plan_source == "acp" then
    return false
  end
  self._plan_source = source
  self:_commit(function(draft)
    draft.plan = entries
  end)
  return true
end

-- ── Kiro task-list tool (stateful) ──────────────────────────────────────────
--
-- Kiro doesn't use ACP's plan channel; it drives a STATEFUL task-list tool
-- with commands. We keep the canonical task list here (id-ordered) and
-- re-project it into the plan (source "tool") after each command, so
-- completion deltas are applied against remembered state:
--   create   — input.tasks = [{ task_description, ... }]; (re)establishes the
--              list. ids are assigned 1..N (Kiro's output uses string ids).
--   complete — input.completed_task_ids = ["1","3"]; marks those done. Output
--              is EMPTY on this command, so it MUST be applied from input
--              against the remembered list (the bug this fixes).
--   update   — input.tasks may replace/extend; treated like create if present.
-- Unknown/!tool commands are ignored. Defers to an ACP plan via set_plan.

--- Apply a Kiro task-list tool-call input to the remembered task state and
--- re-project the plan. Returns true if this was a recognized task command.
--- @param input table The tool call's rawInput (.command, .tasks, .completed_task_ids)
--- @return boolean handled
function SessionStore:apply_kiro_task_command(input)
  if type(input) ~= "table" or type(input.command) ~= "string" then
    return false
  end
  local cmd = input.command

  if cmd == "create" or cmd == "update" then
    local tasks = input.tasks
    if type(tasks) ~= "table" then
      return false
    end
    -- (Re)build the id-ordered task list. Kiro numbers tasks "1".."N".
    local list = {}
    for i, t in ipairs(tasks) do
      list[#list + 1] = {
        id = tostring(i),
        content = t.task_description or t.content or "(task)",
        completed = t.completed == true,
      }
    end
    self._kiro_tasks = list
  elseif cmd == "complete" then
    local ids = input.completed_task_ids
    if type(ids) ~= "table" or not self._kiro_tasks then
      return false
    end
    local done = {}
    for _, id in ipairs(ids) do
      done[tostring(id)] = true
    end
    -- _kiro_tasks is private (never published), so in-place is fine here
    for _, t in ipairs(self._kiro_tasks) do
      if done[t.id] then
        t.completed = true
      end
    end
  else
    return false -- unrecognized command (e.g. delete/clear not yet modeled)
  end

  -- Project to PlanEntry[] and publish via the source-aware setter.
  local plan = {}
  for _, t in ipairs(self._kiro_tasks or {}) do
    plan[#plan + 1] = {
      content = t.content,
      status = t.completed and "completed" or "pending",
      priority = "medium",
    }
  end
  self:set_plan(plan, "tool")
  return true
end

--- @param status "idle" | "thinking" | "generating" | "busy"
function SessionStore:set_status(status)
  self:_commit(function(draft)
    draft.status = status
  end)
end

--- Merge fields into the session metadata (provider/agent/model/mode).
--- @param meta weave.store.SessionMeta
function SessionStore:set_meta(meta)
  self:_commit(function(draft)
    draft.meta = vim.tbl_extend("force", {}, draft.meta, meta)
  end)
end

--- @param status? weave.acp.AuthStatus
function SessionStore:set_auth_status(status)
  if self.state.auth_status == status then return end
  self:_commit(function(draft) draft.auth_status = status end)
end

--- Replace the session usage snapshot (from ACP usage_update). Replaced
--- wholesale, not merged — each usage_update carries the full current totals.
--- @param usage weave.store.Usage
function SessionStore:set_usage(usage)
  self:_commit(function(draft)
    draft.usage = usage
  end)
end

--- Mirror the head of the permission queue into the snapshot so the view
--- shows the current request + a "1 of N" count. Every queue mutation ends by
--- calling this. See the queue-pattern note above.
--- @private
function SessionStore:_publish_permission_head()
  self:_commit(function(draft)
    draft.permission = self._permission_queue[1]
    draft.permission_count = #self._permission_queue
    local awaiting, inputs = {}, {}
    for _, permission in ipairs(self._permission_queue) do
      local call = permission.request and permission.request.toolCall
      if call and call.toolCallId then awaiting[call.toolCallId] = true end
      -- A client-side MCP request has its own ID, separate from the ACP
      -- transcript. Keep its arguments for matching the in-flight call.
      if permission.client_side then inputs[#inputs + 1] = call and call.rawInput or true end
    end
    draft.awaiting_tool_calls = awaiting
    draft.awaiting_inputs = #inputs > 0 and inputs or nil
  end)
end

--- Enqueue a permission request (FIFO). Never overwrites an in-flight request
--- — that was the bug. The head is surfaced; the rest wait their turn.
--- @param permission weave.store.PendingPermission
function SessionStore:enqueue_permission(permission)
  -- Allow-first so ;;1 always approves (the single choke point: display,
  -- sidebar and ;;n answering all read request.options in this order).
  if permission.request then
    permission.request.options = order_permission_options(permission.request.options)
  end
  self._permission_queue[#self._permission_queue + 1] = permission
  self:_publish_permission_head()
end

--- The currently-shown (head) permission, or nil when the queue is empty.
--- @return weave.store.PendingPermission|nil
function SessionStore:get_permission()
  return self._permission_queue[1]
end

--- Remove the head permission (answered by the caller) and promote the next.
--- The caller is responsible for having invoked the head's `respond`; this
--- only manages the queue. Returns the removed head, or nil if empty.
--- @return weave.store.PendingPermission|nil removed
function SessionStore:pop_permission()
  if #self._permission_queue == 0 then
    return nil
  end
  local removed = table.remove(self._permission_queue, 1)
  self:_publish_permission_head()
  return removed
end

--- Remove (and return) the queued permission whose tool call matches `id`,
--- wherever it sits in the queue — used when a tool reaches a terminal status
--- before the user answered. The caller answers the removed request
--- `cancelled` so the agent is never left waiting. Returns nil if none matched.
--- @param tool_call_id string
--- @return weave.store.PendingPermission|nil removed
function SessionStore:remove_permission_for_tool_call(tool_call_id)
  for i, p in ipairs(self._permission_queue) do
    local tc = p.request and p.request.toolCall
    if tc and tc.toolCallId == tool_call_id then
      local removed = table.remove(self._permission_queue, i)
      self:_publish_permission_head()
      return removed
    end
  end
  return nil
end

--- Answer every queued permission `cancelled` and empty the queue. Used on
--- reset/teardown so no agent-side request is left waiting (its id would hang
--- forever). respond(nil) sends the cancelled outcome.
function SessionStore:drain_permissions()
  for _, p in ipairs(self._permission_queue) do
    pcall(p.respond, nil)
  end
  self._permission_queue = {}
  self:_publish_permission_head()
end

--- Index of the queued entry carrying `id`, or nil.
--- @param id integer
--- @return integer|nil
function SessionStore:_queued_index(id)
  for i, e in ipairs(self.state.queued) do
    if e.id == id then
      return i
    end
  end
  return nil
end

--- The queued prompt texts in order (ids dropped) — for rendering + assertions.
--- @return string[]
function SessionStore:queued_texts()
  local out = {}
  for i, e in ipairs(self.state.queued) do
    out[i] = e.text
  end
  return out
end

--- ── Attachments ─────────────────────────────────────────────────────────────
---
--- Files the user staged for the NEXT prompt (weave.attachments does the
--- staging; this only holds what is pending). They ride the prompt as content
--- blocks and are cleared when it is sent, so an attachment belongs to one
--- message and cannot silently follow the conversation around.

--- @param attachment weave.Attachment
function SessionStore:add_attachment(attachment)
  self:_commit(function(draft)
    local list = vim.list_extend({}, draft.attachments)
    list[#list + 1] = attachment
    draft.attachments = list
  end)
end

--- Take the pending attachments, leaving none. The caller owns them from here
--- — one list, one prompt.
--- @return weave.Attachment[]
function SessionStore:take_attachments()
  local taken = self.state.attachments
  if #taken > 0 then
    self:_commit(function(draft)
      draft.attachments = {}
    end)
  end
  return taken
end

--- @param index integer 1-based, as listed
function SessionStore:remove_attachment(index)
  if not self.state.attachments[index] then
    return
  end
  self:_commit(function(draft)
    local list = vim.list_extend({}, draft.attachments)
    table.remove(list, index)
    draft.attachments = list
  end)
end

--- Append a prompt to the queue (held while a turn is in flight). Each entry
--- gets a STABLE id so the prompt box can track the one it is editing by
--- IDENTITY as earlier prompts drain — you never get bumped onto a different
--- prompt mid-edit (requests.md).
--- @param text string
function SessionStore:enqueue_prompt(text, mode, bundle, existing_id, order)
  self._next_qid = (self._next_qid or 0) + 1
  local id = existing_id or self._next_qid
  self:_commit(function(draft)
    local queued = vim.list_extend({}, draft.queued)
    local index = #queued + 1
    if mode == "steer" then
      index = 1
      while queued[index] and queued[index].mode == "steer" do index = index + 1 end
    end
    table.insert(queued, index, { id = id, text = text, mode = mode, bundle = bundle, order = order })
    draft.queued = queued
  end)
end

--- Replace the text of the queued prompt with `id` (in-place editing: the
--- movable prompt box saving an edit). No-op if that id is no longer queued
--- (it drained or was removed).
--- @param id integer
--- @param text string
function SessionStore:update_queued(id, text)
  local idx = self:_queued_index(id)
  if not idx then
    return
  end
  self:_commit(function(draft)
    local queued = vim.list_extend({}, draft.queued)
    queued[idx] = vim.tbl_extend("force", queued[idx], { text = text })
    draft.queued = queued
  end)
end

--- Transfer ownership of the row and its reserved feedback without dropping either.
--- @param id integer
--- @return weave.store.QueuedPrompt|nil
function SessionStore:take_queued(id)
  local idx = self:_queued_index(id)
  if not idx then
    return nil
  end
  local removed = self.state.queued[idx]
  self:_commit(function(draft)
    local queued = vim.list_extend({}, draft.queued)
    table.remove(queued, idx)
    draft.queued = queued
  end)
  return removed
end

function SessionStore:remove_queued(id)
  local entry = self:take_queued(id)
  if entry and entry.bundle then
    for _, part in ipairs(entry.bundle) do
      if part.on_dropped then part.on_dropped() end
    end
  end
  return entry and entry.text
end

--- Mark the queued prompt with `id` as under edit (the movable prompt box sits
--- on it), or clear the mark with nil. While the EDITED entry is at the head,
--- dequeue_prompt holds — a turn ending never sends text out from under the
--- user's cursor (requests.md); the session drains it when the mark clears.
--- @param id integer|nil
function SessionStore:set_editing_queued(id)
  if self.state.editing_queued == id then
    return
  end
  self:_commit(function(draft)
    draft.editing_queued = id
  end)
end

--- Append a SENT prompt to the recall history (oldest -> newest). Consecutive
--- duplicates collapse (a resend of the same text does not stack up); empty is a
--- no-op. Non-consecutive repeats are kept, so recent order reads naturally.
--- @param text string
function SessionStore:push_history(text)
  if text == "" or self.state.history[#self.state.history] == text then
    return
  end
  self:_commit(function(draft)
    local history = vim.list_extend({}, draft.history)
    history[#history + 1] = text
    draft.history = history
  end)
end

--- Remove and return the oldest queued prompt; nil when the queue is empty OR
--- the head is being edited (the drain waits until the user finishes — order
--- is FIFO, so a held head holds everything behind it too).
--- @return string|nil text
function SessionStore:dequeue_prompt()
  local current = self.state.queued
  if #current == 0 or current[1].id == self.state.editing_queued then
    return nil
  end
  return self:remove_queued(current[1].id)
end

--- Pick a fresh random hint for the sidebar. Called on each turn end.
function SessionStore:rotate_hint()
  self:_commit(function(draft)
    draft.hint = random_hint()
  end)
end

--- Replace the slash-command list from an ACP available_commands_update.
--- Normalised + always includes /new (see to_completion_items).
--- @param available table[] ACP AvailableCommand[]
function SessionStore:set_commands(available)
  self:_commit(function(draft)
    draft.commands = to_completion_items(available)
  end)
end

--- Current completion items. Read synchronously by the prompt's completefunc.
--- @return table[] items
function SessionStore:get_commands()
  return self.state.commands
end

--- Drop all queued prompts (e.g. on explicit cancel / reset).
function SessionStore:clear_queue()
  for _, entry in ipairs(self.state.queued) do self:remove_queued(entry.id) end
end

--- Clear all session state back to the initial snapshot (e.g. on /new).
--- Provider/agent/config meta persists because it belongs to the client and is
--- re-applied on session creation; title/timestamp belong to one conversation.
function SessionStore:reset()
  self:clear_queue()
  self._transcript = History.new()
  local review = package.loaded["weave.review"]
  if review then review.reset(self) end
  self._file_changes = nil
  self._plan_source = nil -- forget which source owned the plan
  self._kiro_tasks = nil -- forget remembered Kiro task-list state
  self:_commit(function(draft)
    draft.entries = {}
    draft.tool_calls = {}
    draft.tool_call_order = {}
    draft.expanded = {}
    draft.fold_all_request = nil
    draft.plan = {}
    draft.status = "idle"
    draft.queued = {}
    local meta = {}
    for key, value in pairs(draft.meta) do
      if key ~= "title" and key ~= "updated_at" then
        meta[key] = value
      end
    end
    draft.meta = meta
    draft.history = {} -- prompt-recall history is per-conversation
    -- a fresh session re-announces its commands; back to just /new meanwhile
    draft.commands = to_completion_items({})
    draft.usage = nil -- forget the previous conversation's token/cost tally
    draft.window_start = 1 -- fresh session starts at the top of an empty transcript
    draft.window_end = nil
    draft.reveal_request = nil
    draft.transcript_sources = nil
  end)
  -- Cancel + clear pending permissions so the agent isn't left waiting; this
  -- also resets state.permission / permission_count via _publish.
  self:drain_permissions()
end

return SessionStore
