-- The session details window (requests.md): a floating fibrous modal over ONE
-- session — the full metadata the sidebar summarises, plus a ui.dropdown per
-- selectable config kind (model, mode, thinking effort, ... whatever the
-- agent advertised) that applies choices through Session:set_config. Reached
-- by activating the sidebar's Session section, or a row's ⓘ in the ;;s
-- sessions list; opened for a session that is not the tab's current one it
-- offers "Open in panel" (the caller supplies what opening means).
--
-- Metadata and config fields track the store live. Native dropdowns are keyed
-- by their provider value and options so late fields and defaults are visible.

local Float = require("weave.view.float")
local ui = require("fibrous.inline.components")
local use_permissions = require("weave.view.use_permissions")
local use_store = require("weave.view.use_store")

local M = {}

local FIELD_MIN_W = 16
local FIELD_MAX_W = 28

local function dim(text)
  return { comp = ui.label, props = { text = { { text, hl = "@comment" } } } }
end

local function blank()
  return { comp = ui.label, props = { text = "" } }
end

--- One config kind as an aligned "Label:  [dropdown]" row. The dropdown works
--- on option LABELS (what a human picks); the row maps the pick back to the
--- option id for Session:set_config.
--- @param kind weave.session.ConfigKind
--- @param label_w integer widest kind label, for column alignment
--- @param on_set fun(key: string, id: string)
local function kind_row(kind, label_w, on_set)
  local options, id_of, current_label = {}, {}, kind.current
  for _, o in ipairs(kind.available) do
    options[#options + 1] = o.label
    id_of[o.label] = o.id
    if o.id == kind.current then
      current_label = o.label
    end
  end
  local field_w = FIELD_MIN_W
  for _, label in ipairs(options) do
    field_w = math.max(field_w, vim.api.nvim_strwidth(label) + 2)
  end
  return {
    comp = ui.row,
    key = kind.id,
    props = { gap = 1 },
    children = {
      {
        comp = ui.label,
        props = { text = kind.label .. ":" .. (" "):rep(label_w - vim.api.nvim_strwidth(kind.label)) },
      },
      {
        comp = ui.dropdown,
        key = vim.json.encode({ kind.current or "", kind.available }),
        props = {
          options = options,
          value = current_label or "",
          width = math.min(field_w, FIELD_MAX_W),
          on_select = function(label)
            local id = id_of[label]
            if id then
              on_set(kind.key, id)
            end
          end,
        },
      },
    },
  }
end

--- @param ctx table
--- @param props { store: weave.store.SessionStore, get_kinds: fun(): weave.session.ConfigKind[], on_set: fun(key: string, id: string), on_open?: fun() }
local function Details(ctx, props)
  local state = use_store(ctx, props.store)
  local kinds = props.get_kinds()
  local preset = use_permissions(ctx, props.store)
  local meta = state.meta

  local rows = {
    { comp = ui.label, props = { text = { { "Session details", hl = "Title" } } } },
    blank(),
  }
  local facts = {
    { "Title", meta.title },
    { "Provider", meta.provider },
    { "Agent", meta.agent },
    { "Session", meta.session_id },
    { "Status", state.status },
    { "Permissions", preset.label or preset.name },
  }
  for _, pair in ipairs(facts) do
    if pair[2] then
      rows[#rows + 1] = { comp = ui.label, props = { text = pair[1] .. ": " .. pair[2] } }
    end
  end
  local usage = state.usage
  if usage and usage.used then
    local line = "Context: " .. usage.used .. (usage.size and (" / " .. usage.size) or "") .. " tokens"
    rows[#rows + 1] = { comp = ui.label, props = { text = line } }
  elseif usage and type(usage.percentage) == "number" then
    rows[#rows + 1] = {
      comp = ui.label,
      props = { text = string.format("Context: %g%%", usage.percentage) },
    }
  end

  local auth = state.auth_status
  if auth then
    rows[#rows + 1] = blank()
    rows[#rows + 1] = { comp = ui.label, props = { text = "Authentication", style = { text_hl = "Title" } } }
    local summary = {
      authenticated = "Credentials configured",
      unauthenticated = "Sign-in required",
      not_required = "Sign-in not required",
      unknown = "Status unknown",
    }
    if auth.state ~= "authenticated" or #auth.accounts == 0 then
      rows[#rows + 1] = { comp = ui.label, props = {
        text = summary[auth.state], style = { text_hl = auth.state == "unauthenticated" and "DiagnosticWarn" or "@comment" },
      } }
    end
    for _, account in ipairs(auth.accounts) do
      local marker = account.active and { "● ", hl = "DiagnosticOk" } or { "○ ", hl = "@comment" }
      rows[#rows + 1] = { comp = ui.paragraph, props = { text = { marker, account.label } } }
      local details = {}
      for _, field in ipairs({ "description", "name", "email", "organization" }) do
        if account[field] then details[#details + 1] = account[field] end
      end
      if #details > 0 then
        rows[#rows + 1] = { comp = ui.paragraph, props = {
          text = table.concat(details, " · "), style = { padding = { left = 2 }, text_hl = "@comment" },
        } }
      end
    end
  end

  rows[#rows + 1] = blank()
  if #kinds == 0 then
    rows[#rows + 1] = dim("(nothing configurable for this session)")
  else
    local label_w = 0
    for _, kind in ipairs(kinds) do
      label_w = math.max(label_w, vim.api.nvim_strwidth(kind.label))
    end
    for _, kind in ipairs(kinds) do
      rows[#rows + 1] = kind_row(kind, label_w, props.on_set)
    end
  end

  if props.on_open then
    rows[#rows + 1] = blank()
    rows[#rows + 1] = { comp = ui.button, props = { label = "Open in panel", on_press = props.on_open } }
  end
  rows[#rows + 1] = blank()
  rows[#rows + 1] = dim("<C-n>/<C-p> move · <CR>/<C-y> pick · q close")

  return { comp = ui.col, props = {}, children = rows }
end

--- @class weave.view.SessionDetailsHandle
--- @field bufnr integer
--- @field winid integer
--- @field close fun()
--- @field is_open fun(): boolean

--- Open the details modal for `opts.session`.
--- @param opts { session: weave.Session, on_open?: fun() } on_open, when
---   given, adds an "Open in panel" action; it runs AFTER the modal closes.
--- @return weave.view.SessionDetailsHandle handle
function M.open(opts)
  local session = opts.session
  local store = session:get_store()
  local open = true
  local app

  local function close()
    if not open then
      return
    end
    open = false
    app.unmount()
  end

  app = Float.mount(Details, {
    store = store,
    get_kinds = function() return session:config_kinds() end,
    on_set = function(key, id)
      session:set_config(key, id)
    end,
    on_open = opts.on_open and function()
      close()
      opts.on_open()
    end or nil,
  })

  Float.chrome(app, { close = close, desc = "weave: close session details" })

  return {
    bufnr = app.bufnr,
    winid = app.winid,
    close = close,
    is_open = function()
      return open
    end,
  }
end

return M
