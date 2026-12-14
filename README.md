# weave.nvim

A Neovim client for coding agents that speak the
[Agent Client Protocol](https://agentclientprotocol.com) (ACP) — Claude,
Gemini, Codex, Copilot, and others. It gives you a docked panel with a live
transcript, streaming markdown, tool-call and diff previews, permission
prompts, and multiple concurrent sessions.

The UI is built on [fibrous.nvim](https://github.com/mbrea-c/fibrous.nvim), a reactive UI framework:
ACP events mutate a plain-Lua store and the whole panel — transcript, sidebar,
prompt — is a pure `state → render` projection of it.

---

## Requirements

- **Neovim** — developed and tested on 0.12.x. Older versions may work but
  aren't tested.
- **[fibrous.nvim](https://github.com/mbrea-c/fibrous.nvim)** — the UI framework. It is a *peer*
  plugin (not vendored), so it must be on your `runtimepath` alongside this
  plugin.
- **An ACP agent binary on your `PATH`** — e.g. `claude-agent-acp`, `gemini`,
  `codex-acp`. You install these separately (see [Providers](#providers)); the
  plugin only launches and talks to them.
- **Treesitter parsers `markdown` and `markdown_inline`** (recommended) — for
  the rendered markdown in agent replies.
- **[ripgrep](https://github.com/BurntSushi/ripgrep)** (optional): the
  `weave_glob`/`weave_grep` MCP tools shell out to it. Without it
  `weave_grep` errors and `weave_glob` falls back to a slower walk.
- **[bubblewrap](https://github.com/containers/bubblewrap)** (optional, Linux)
  — the preferred [Sandbox](#sandbox) backend. On macOS weave falls back to
  Seatbelt (`sandbox-exec`, part of the OS), which confines less — see
  [Backends](#backends). With neither, a configured `mode = "on"` degrades to
  `off` with a warning.

---

## Installation

Because fibrous is a peer plugin, you always install **both** it and this
plugin.

### Nix flake (supported path)

The flake exposes the plugin as `packages.${system}.weave`. It declares
Fibrous as a plugin dependency, so consumers such as Home Manager install it
automatically.

```nix
# flake inputs
weave.url = "github:mbrea-c/weave.nvim";

# Neovim configuration
programs.neovim.plugins = [ weave.packages.${system}.weave ];
```

To select Fibrous' optional Rust Markdown package through Weave, use
`weave.packages.${system}.weave.override { withRustMarkdown = true; }`
(or `weave-rust-markdown`). The default remains Lua-only. Do not also install
a second, different Fibrous package. This option accelerates eligible standalone
Markdown views, not the virtual transcript or arbitrary nested Markdown.

While using these unreleased changes, override the flake's `fibrous` input
to the matching checkout. The superproject already does this through `follows`.
For example, build with
`--override-input fibrous path:../fibrous.nvim` from the Weave checkout.

The two optional runtime binaries are exposed as
`packages.weave.passthru.runtimeDeps` (`ripgrep`, `bubblewrap` — the latter on
Linux only, so the list is just `ripgrep` on darwin, where the sandbox backend
is the OS's own `sandbox-exec`). A vim plugin
has no wrapper of its own to put programs on `PATH`, so splice them into
whatever does — home-manager's `programs.neovim.extraPackages`, nixvim's
`extraPackages`, or `environment.systemPackages`:

```nix
programs.neovim.extraPackages = weave.packages.${system}.weave.passthru.runtimeDeps;
```

Alternatively point `tools.ripgrep_path` at an absolute store path; a
Nix-wrapped Neovim's `PATH` is not your shell's `PATH`, which is exactly why
that option exists.

### lazy.nvim (or any plugin manager)

Add both plugins and call `setup`.

```lua
{
  "mbrea-c/weave.nvim",
  dependencies = { "mbrea-c/fibrous.nvim" },
  config = function()
    require("weave").setup({})
  end,
}
```

### Manual

Clone both repos onto your `runtimepath` (`:set rtp+=…`) and call
`require("weave").setup({})` from your config.

---

## Setup

```lua
require("weave").setup()          -- defaults
-- or with overrides:
require("weave").setup({
  provider = "claude-agent-acp",    -- which agent to start by default
})
```

`setup()` registers the `:Weave` command. Call it once, from your config.

---

## Usage

Open the panel with `:Weave` (or `require("weave").toggle()`), type in the
prompt at the bottom, and press `<C-s>` (or `<CR>` from normal mode) to send —
insert-mode `<CR>` is a newline, so multi-line prompts compose naturally. The
agent's reply streams into the transcript above.

The panel is **one docked pane** with three regions:

- **Transcript** — the conversation: your messages, streamed markdown replies,
  thinking blocks, tool calls (with inline diff previews — syntax highlighted
  under the add/delete colours, language inferred from the file, an old│new
  line-number gutter), and permission requests. In widget mode the transcript is one
  stop on the panel. Press `<CR>` to enter, then use `j` and `k` to move between
  messages and controls. `<C-d>` and `<C-u>` page inside. `<Esc>` returns to the panel.
  The **Last prompt** strip shows the prompt for the part of the conversation
  you are reading. It appears once the entire prompt scrolls past the top,
  even if older entries are hidden. While the top row is inside a prompt,
  including a long one, the strip stays hidden. Scrolling back follows the
  same rule in reverse. The preview fits in two rows and ends in an ellipsis
  if clipped. It shows what you typed, without automatically attached feedback;
  drafts and queued prompts never appear here.
- **Sidebar** — session metadata, view toggles, the active permission preset,
  the task list, running terminal tasks, MCP servers, your pending
  flush (unsent comments and edits), and any pending permission request.
- **Prompt** has a shaded draft area. The row above it shows activity on the
  left and the permission preset and pending feedback on the right. A centered 🔒
  means the transcript is locked to the bottom. Press `;;f` to unlock it and
  browse history. A one-cell star pulses from a small spark (⭑) to a heavy eight-pointed star (🟐). A bold highlight sweeps
  across the status word in its own color. By default, `Busy` is violet,
  `Thinking` yellow, and `Generating` red. The star rests at `✧ Waiting` in
  muted blue, with a stronger blue when the draft has focus. A steady amber `! Needs approval`
  marks a pending request. Activate it to read and answer the full request in a
  scrollable popup, even in a short split.

Closing the pane (`:q` / `<C-w>q`) closes the panel but **leaves the session
running** — reopen with `:Weave`.

### Overview

The centered **Overview** button uses fibrous's themed `[ Overview ]` button
style and stays at the bottom of the sidebar, even when the window is too short
for its contents. The sidebar clips its body above the button. Hidden controls
are excluded from hover, activation and Tab/jump navigation.

Below `view.sidebar_min_width` (64 columns by default), the sidebar hides and
the same button appears below the draft. Widening the split restores the sidebar.

Activate the button or press **`;;o`** in normal mode anywhere in the panel
(including the transcript and prompt input) to open a scrollable popup containing
every sidebar section. Its controls use the same live session and settings
stores, including the MCP browser links. Long plans retain their full-list link.
Scroll normally; `q` closes, and moving focus outside dismisses it.

The shortcut is the named action `open_overview`; rebind or disable it through
`keys.open_overview`. Disabling the shortcut leaves the footer button available.
This layout requires fibrous's inline `overflow = "hidden"` support.

### Panel colors

A colorscheme can set `WeavePanelSurface` for the dock and transcript and
`WeavePanelDivider` for the dashed sidebar divider (`╎`). `WeavePromptHeaderSurface` sets the
background across the activity, permission preset, and feedback count. The draft
uses `WeavePromptSurface` when focus is elsewhere and `WeavePromptFocusedSurface`
while editing. The glyph and status word share a base color. Set `WeavePromptWaiting` and
`WeavePromptWaitingFocused` for idle, `WeavePromptBusy` for startup,
`WeavePromptThinking` for reasoning, `WeavePromptActivity` for generation,
and `WeavePromptApproval` for a pending request. The shimmer shades run from
1 to 5 under `WeavePromptBusyShimmer`, `WeavePromptThinkingShimmer`, and
`WeavePromptShimmer` respectively for the three active states.

Set `WeaveUserBubble` to color user messages and the pinned prompt strip, and
`WeaveUserMarker` for their leading markers. User-message borders follow the
bubble background by default. Set `WeaveUserBubbleBorder` for a visible outline.

### Popup sizing

Popups use the colorscheme's `NormalFloat` and `FloatBorder` groups, including
when opened from the transcript, prompt, or task output.

Lists, detail pages and Peek fit their width to the content and their height
to the resulting rows, including wrapped lines. The width ceiling is 80% on
wide screens (160 columns in a 201-column editor). Narrow screens use the
available width with room for borders and margins. Changing pages or receiving
new content refits the popup automatically. Tall content scrolls.

Live task output, the feedback editor and the permission preset editor always
use the full width allowed by that same policy. Their width and height stay
steady while output arrives or you type. They still resize with the editor.

### Keymaps (inside the panel)

Every key below is a **named action** — the name in the second column is its
field in the `keys` config table, so any of them can be rebound or disabled
(see [Keybinds](#keybinds)). Defaults:

| Key | Action name | Effect |
| --- | --- | --- |
| `<C-s>` | `submit` | Submit the prompt (send to the agent) — works from insert **and** normal |
| `<C-x>` | `steer` | Interrupt thinking or text generation immediately unless a tool call or its approval is outstanding. Priority rows use the `⇈` marker and are sent together |
| `<C-S-x>` | `interrupt_and_send` | Interrupt and send now, even during a tool call or permission request. Includes waiting steers, not ordinary queued prompts |
| `<C-c>` | `cancel` | Cancel the running turn and its pending steers; keep ordinary queued prompts |
| `<C-Up>` | `recall_older` | In the prompt: recall previous prompt. Walks up through queued prompts (edit them in place) then sent history (recalled as a fresh copy); your draft is preserved |
| `<C-Down>` | `recall_newer` | In the prompt: back down towards your draft |
| `za` | `toggle_tool_call` | Anywhere in a tool call: expand/collapse it, including its header, body, and focused stdout/stderr panes |
| `zR` / `zM` | `expand_all` / `collapse_all` | Expand / collapse all tool calls |
| `K` | `peek` | Over a transcript entry: its raw source in a scrollable float (yank/search-friendly). Over a **tool call**: the whole call as indented JSON. Dismissed with `q` — or by focusing anything else |
| `;;t` | `toggle_thoughts` | Toggle thinking blocks |
| `;;d` | `toggle_diffs` | Toggle edit diffs |
| `;;c` | `toggle_conceal` | Switch transcript Markdown between Source and Formatted |
| `;;f` | `toggle_follow` | Toggle the transcript scroll lock |
| `;;S` | `open_settings` | Open the [settings window](#settings) |
| `;;o` | `open_overview` | Open the scrollable [Overview popup](#overview) |
| `;;p` | `cycle_permission_mode` | Cycle permission preset |
| `;;m` / `;;M` | `pick_model` / `pick_mode` | Pick model / pick mode |
| `;;1` … `;;9` | `permission_prefix` + digit | Answer a permission request with option N |
| `;;r` | `restore_session` | Restore a saved session in place |
| `;;s` | `sessions` | Open the session modal (also `:Weave sessions`) |
| `o` | `review_edit` | In workspace review, open the working file at the selected change |
| `q` | `close_float` | Close a Weave floating window (modals, peek, the full task list) |
| `<leader>w` | Fibrous widget mode | Widget navigation starts on. Toggle it across Fibrous views from any focused Fibrous window. With the transcript focused, `j` and `k` scroll between messages, tool calls, and visible controls. `h` and `l` move between targets to either side. The prompt keeps its editing keys. |

**Every weave popup also closes when it loses focus** — modals, peek, the
settings and permission windows, the task and comment lists. They are floats
over a conversation you are reading, not windows to arrange things around, so
clicking back into your code never leaves one hanging over the panel showing
state from minutes ago. Their own controls do not count as leaving: typing in
the settings window's fields keeps it open. Two popups qualify the rule
because they hold text you have not committed — the [comment
editor](#inline-code-feedback) **saves** on close instead of discarding, and
the [permission preset editor](#permission-presets) **stays open** while its
buffer is modified (`:w` applies, `:q!` discards), exactly as its close key
already behaved.

Two keys are **not** weave's to rebind, they come with the fibrous widgets:
normal-mode `<CR>` in the prompt submits (insert-mode `<CR>` is a newline, so
prompts compose multi-line), and `<Esc>` leaves a focused region (prompt /
transcript) back to the panel.

Type `/` at the start of the prompt for slash-command completion. `/new`
(always available) starts a fresh conversation; agents may advertise more.

### Prompt queue & history

A prompt sent while a turn is running is **queued**. Queued prompts stack above
the draft header and are sent in order as the turn ends. You can move the draft
through the queue to edit an entry.

- `<C-Up>`/`<C-Down>` walk it up and down — onto a **queued** prompt it moves
  there to edit it in place (earlier queued above, later below), and past the
  queue it recalls your **sent** prompts as a fresh copy to compose. Your
  in-progress draft is kept as you navigate.
- `<C-s>`/`<CR>` while editing a queued prompt **saves the edit in place**;
  a `✕` on any queued row (or clearing it and submitting) removes it.
- `<C-s>` appends to the back. `<C-x>` joins the end of the steer group, ahead
  of ordinary rows. Once no reported tool or approval is outstanding, Weave
  cancels once and sends that whole group as a single turn. Natural turn end
  also releases the group, even if a provider never closed a tool call.
- `<C-S-x>` is **Interrupt and send**: same priority, without waiting for tools.
  Neovim reads `<C-X>` as `<C-x>`; if your terminal cannot report Ctrl-Shift-X
  separately, rebind `keys.interrupt_and_send` (for example to `<F8>`).
  `<C-c>` cancels pending steers but keeps ordinary rows.

**Flush with next message** is on by default per session. The right side of the
draft header shows what your next message will carry, for example
`2 comments · 1 file`. Submitting reserves those exact comments and tracked
edits for that row; its dim count moves with it, and deleting the row releases
them. Later changes belong to later messages. Editing or promoting a queued
row keeps its original feedback. In the sent message, the complete formatted
comments appear directly below your text, including the quoted selection, just
as in a manual flush. This is the same text the agent receives. Tracked edit
diffs keep their own inspectable entries. Prompt recall keeps only what you typed.
Turn the setting off for manual flush only (independent of edit auto-send).
It does not enable global edit tracking or redirect a custom feedback sink.

### Permissions

When an agent wants to run a tool that needs approval, a permission request
appears in the transcript and sidebar with numbered options — answer with
`;;1`…`;;9`. How much is auto-answered is decided by the **client-side
permission engine**: each managed Session owns its active preset, rule overrides,
tool-sandbox settings, grants, and pending approvals. Generic **rules**
of the form *(tool glob, optional resource glob, decision allow/deny/ask)*,
grouped into named **presets**. The first matching rule of the active preset
wins; both ACP permission requests (as `acp:<kind>` with the file path or
command line as the resource) and weave's own MCP tools (as `weave:<tool>`)
resolve through the same rule set — a denied MCP call returns an error the
agent can read, an `ask` surfaces in the same sidebar queue as an ACP
request.

In a prompt, the two **always** options are highlighted: answering one writes
a rule into weave's permission store, so it decides every future call of that
kind rather than just the one in front of you. The **once** options are not
highlighted, and neither are the always options on an agent-side ACP request,
whose bookkeeping is the agent's own and leaves weave's store untouched.

`;;p` cycles the active preset. Its name and color appear in the draft header.
Nine builtins ship: four shapes, once per [sandbox mode](#sandbox),
plus **YOLO** for the sandbox being on. New sandboxed sessions default to YOLO.
With the agent sandbox off, the default is Ask. An explicit permission preset
takes precedence.

| | with the sandbox **on** (default) | with it **off** |
|---|---|---|
| **Ask** | every tool call inside the workspace asks | every ACP request asks |
| **Read-only** | reads and searches run; writes and commands are denied, and the workspace is mounted read-only | ACP reads allowed, edits/deletes/commands denied |
| **Edit** | reads and writes run unprompted; commands still ask | ACP reads and edits allowed, the rest asks |
| **Auto** | every tool runs unprompted inside the workspace | everything allowed |
| **YOLO** | nothing asks and nothing is scoped: the tool sandbox is disabled, while the agent sandbox stays on | — (`unsandboxed_auto` already is this) |

Two rules hold across the four scoped sandboxed presets. `acp:*` is
**denied** — under mode on the agent's builtin tools only reach an empty
read-only stand-in for the project, so letting them through buys a confusing
failure at best and a confident wrong answer at worst; the deny carries a
message pointing at weave's tools, which stay reachable (`acp:mcp`). And the
**workspace is the whole world**: anything outside it is denied with a
message naming `weave_request_access`, the tool the agent uses to ask you for a
path. An approved grant lands in the overlay, which is consulted first, so it
out-votes that deny without editing the preset.

**Auto** keeps one thing on a leash: sandbox grants. `weave_request_access`
always asks by construction; otherwise every tool call runs unprompted,
weave's own and foreign MCP ones alike (a proxied third-party server,
clankbox's `exec_lua`, another plugin's tools). What it does *not* do is
widen anyone's reach: the workspace boundary is still the workspace boundary.

**YOLO** is the one that drops the boundary too. It asks nothing, scopes
nothing, and sets the tool sandbox's `enabled = false`, so tool subprocesses
run unwrapped. The agent's *own* sandbox remains on: mode on confines that
process invariantly — its hull is not a preset's to widen — so its builtin
tools still meet the empty project stand-in and `acp:*` stays denied there
too. The honest summary is "your tools can do anything, through weave", and
everything still arrives as a tool call in the transcript. There is no `unsandboxed_yolo`, so turning the
sandbox off from here lands on `unsandboxed_ask` rather than silently
handing over allow-everything with no sandbox underneath.

Presets are **mode-scoped**: each builtin is tagged for the mode it was
written against, and only presets for the mode you are in are offered —
`;;p` cannot cycle into one from the other world, and selecting one is an
error rather than a silent mismatch. Your own presets are untagged (usable
in both) unless you set `for_mode = "on" | "off"`. Switching modes carries
the active preset to its counterpart, so `edit` becomes `unsandboxed_edit`
and back. The sandboxed four hold the plain names because the sandbox is the
default: a half-remembered name lands on the confined preset.

Resource globs may contain `${project}`, which expands to the session's cwd,
so "inside the project" is expressible in a static preset table, and
`${attachments}`, which expands to the directory weave stages
[attachments](#attachments) into — the one place under mode on where the
agent's own read tool reaches something real.

Answering an `ask` for a weave tool offers four options: allow/reject once,
and allow/reject **for project**. The "always" pair records a **session
grant** — a rule consulted ahead of the active preset, listed with a per-row
`[revoke]` in the configuration window, and discarded on exit. Grants never
rewrite the preset, so `ask` keeps meaning what it means everywhere else.
Inside the project a grant covers the project; outside it, only that exact
path.

Activating the sidebar's **Permissions** header opens the **preset
configuration window**: every preset (builtin / setup / runtime) with the
active one marked — a row activates it — plus the active preset's rules, any
session grants, and the running agent's sandbox mode. `[edit]` opens the
active preset as a Lua table in a scratch float (`:w` applies it as a
*runtime* preset, shadowing a builtin of the same name; `[delete]` reverts to
the shadowed definition), `[new]` starts from a template. Runtime presets
live in memory for now. Named definitions share one editor-wide catalogue,
but each Session keeps a detached snapshot of its selected policy. Saving an
edit applies it to that Session only; other sessions keep their snapshots,
even if the shared definition is edited or deleted. Selecting a preset again
explicitly adopts its latest definition. Constructor rule/tool-sandbox overrides
are local snapshots, not published definitions. Grants remain session-local.
Children inherit a detached policy/grant snapshot, so later changes in either
session do not propagate.

That editor is the one popup that does **not** vanish when you look away: with
unsaved edits it stays put (and says so once), on the same rule its `q` already
followed — `:w` applies, `:q!` discards. Unmodified, it dismisses like
everything else.

### Sessions

Sessions are **editor-global** (they keep running in the background) but
**selected per tabpage** — each tab's panel shows that tab's selected session.
Different sessions can run on different providers at the same time.

Open the **session picker** with `;;s` inside the panel or `:Weave sessions`
from any buffer, even with the panel closed. To bind it globally, add this to
your Neovim configuration:

```lua
vim.keymap.set("n", "<leader><leader>s", "<cmd>Weave sessions<CR>", { desc = "Pick a Weave session" })
```

- The picker opens on this tab's current session, marked with `●`, or the first
  session if none is selected. Use `j`/`k` to move through titles and `<CR>`
  (or click) to open a session in the current tab.
- Branch lines show parent-child relationships. `[+]` / `[-]` folds a branch.
  New children appear live. The headings, session rows, and footer share one
  scrolling popup.
- Provider and status columns make it easier to scan the list. On narrow
  screens the picker gives their space to the titles and row actions.
- Use `<Tab>` / `<S-Tab>` or the mouse to reach row actions. `ⓘ` opens the
  session's details. `✕` closes the session and its descendants everywhere,
  asking for confirmation before closing a parent.
- Press `a` for **New session** or `o` for **Load saved** from any row, even
  when the footer is offscreen. `q` dismisses the picker.

`;;r` instead restores a saved session *in place*, over the current
conversation in the panel.

### Subagents

Agents delegate work into ordinary child Sessions with these MCP tools:

| Tool | Purpose |
| --- | --- |
| `weave_subagent_create` | Create a child with `prompt`, optional `name`, configured `provider`, `config_defaults`, and `permissions` |
| `weave_subagent_list` | List direct children, or descendants with `recursive = true`; `status` defaults to `all`, `limit` to 10 |
| `weave_subagent_send` | Queue another `prompt` in a descendant and return a new `run_id` |
| `weave_subagent_read` | Read assistant output with `cursor` / `next_cursor` and `max_chars` (default 16384, maximum 65536 Unicode characters) |
| `weave_subagent_wait` | Wait asynchronously, default 30000 ms, maximum 120000; timeout does not cancel work |
| `weave_subagent_cancel` | Cancel a run, its shell tasks, and runs it delegated, retaining the child and earlier output |
| `weave_subagent_close` | Close the child subtree and release its retained runs |

Operations identify a child by `subagent_id`. Read/wait/cancel accept an
optional `run_id`, defaulting to the active or latest run. List supports
`all`, `running`, `completed`, `failed`, `cancelled`, and `idle`; running
includes queued, provisioning, and approval-blocked work.

The parent is always the authenticated caller, never an agent-supplied ID or
the current UI selection. Agents manage only strict descendants, not themselves,
siblings, ancestors, or unrelated roots. No transcript or thoughts are
automatically copied: delegation prompts supply context, and reads return
assistant output only. Runs in a reusable child are serialized. Completion
means the ACP prompt turn ended, not that its answer was independently verified.

Omitting `permissions` inherits the parent's current policy and grants as a
snapshot. Explicit `permissions = { preset?, rules?, sandbox? }` requires
user approval, even under YOLO. The sandbox block is the normal tool-sandbox
vocabulary, including `enabled` and per-tool overrides. A different provider,
permission-sensitive config field, or any config override with the agent
sandbox off also requires approval. Unsupported requested defaults fail
provisioning after a timeout instead of silently running with other settings.
Children inherit their parent's agent-sandbox mode separately.

Creation never accepts arbitrary launch commands or an ownership override.
Depth, direct children, sessions per root (including retained children),
editor-wide running jobs, and retained runs are bounded:

```lua
require("weave").setup({
  subagents = {
    max_depth = 4, max_children = 8, max_sessions = 32, max_running = 8,
    provision_timeout_ms = 30000, max_runs_per_session = 100,
  },
})
```

Session reset/restore/close revokes its transport credentials and stops its
owned shell tasks and child sessions. Cancellation does not stop a shared
provider process or unrelated runs queued in the same reusable child.

Credentials protect routing, not a hostile provider implementation. Provider
processes are trusted to keep each conversation's MCP connection separate;
shared processes can see their sessions' credentials. An unsandboxed agent,
arbitrary editor Lua, or host-level process access is not a security boundary
between sessions.

### MCP servers

The sidebar's **MCP** section shows the editor-hosted clankbox server alongside
external MCP servers managed by Weave. Each compact row has a colored status
indicator and a short status label; long names are shortened with an ellipsis.
Activate its header to open the full list, or select a sidebar server to open its
page directly.

The browser separates the server list, each server's connections and tool
catalogues, and individual tool details. Select a tool to read its description,
input/output schemas, and annotations. Schemas are indented, syntax-highlighted
when a JSON parser is available, and wrapped so long values remain readable.
**Full definition** expands the complete advertised payload, including extension
fields. Long catalogue previews are shortened, not the definitions themselves.

Use **Tab** / **Shift-Tab** to navigate and **Enter** to select. **Backspace** or
the **Back** control returns to the previous page, restoring your scroll and
cursor position. The popup fits short pages, grows for longer ones, and stays
within the editor when resized. Scroll normally; the standard popup close keys
and dismiss-on-blur behavior apply.

The internal **clankbox** entry is marked **editor-hosted**. It lists the live
shared registry, including Weave's tools and tools contributed by other plugins.
It has no standalone process, so there is no PID, runtime, Kill, or Restart
control. Only an already-loaded host is inspected; browsing does not load
clankbox, create a broker listener, or execute any tools. Scoped agent connections
may expose only a subset of this registry.

External server pages group tools and controls by connection, with process status,
PID, and human-readable uptime or final runtime. Failed connections and errors
are highlighted. **Kill** is shown only for running or starting processes;
stopped connections can still be restarted.

**Kill** stops one process instance. **Restart** starts a replacement and
repeats MCP initialization over the existing agent connection. Pending requests
fail when their process is stopped, including calls still awaiting approval;
their permission prompts are removed. Initialization has a ten-second timeout.
Each agent connection has its own process instance and controls.

External servers appear after Weave creates their proxy listener; their tool
definitions appear after the agent requests MCP tool discovery. Stopped instances
retain their last discovered definitions. Disconnected instances are read-only.
The internal entry appears when clankbox is loaded and also refreshes when Weave
registers its suite after the panel opens. Servers started privately by a provider
are not tracked here.

### Session details

Activating the sidebar's **Session** section (`<CR>` on the metadata block),
or a row's `ⓘ` in the session modal, opens the **session details window**:
the full metadata (agent-provided title, provider, agent, session id, status,
permission preset, context usage) plus a dropdown for every config the agent
lets you change: model, mode, thinking effort, whatever the provider
advertises (ACP `configOptions`, or the legacy models/modes shape). Standard
`session_info_update` and `config_option_update` notifications refresh the
stored metadata and configuration state. Kiro's context percentage is shown
even when it provides no token totals.
Dropdowns filter as you
type; `<C-n>`/`<C-p>` move the selection, `<CR>`/`<C-y>` apply it. Opened
from the modal for a session that is not the tab's current one, an **Open in
panel** button makes it the tab's selection. `q` closes.

#### Authentication

When an agent reports its authentication status, **Session details** shows
its accounts and marks active ones with a green dot. The agent may also
supply a name, email, organization, or credential description. This list
is for display only. Configured credentials may still have expired.

When sign-in is required, the sidebar and **Overview** show a warning
below the provider. Weave warns once when a signed-in connection signs
out, even if several sessions share it. Sign in through the provider.
The warning clears when the agent reports recovery. Agents that report
no status add nothing to the UI.

Weave queries `auth/status` in the background only when the agent advertises
`auth.status`. Each `auth/status_update` replaces the connection's snapshot.
Weave keeps this information in memory and excludes it from the transcript,
diagnostic logs and `weave_session_introspect`.

### Workspace diff review

Run `:Weave review` to open a dedicated Neovim tab with two Fibrous panes.
Each file shows its status (`A` created, `M` modified, `D` deleted) and the
lines added and removed against the selected base, for example `M init.lua +8 -3`.
A `?` means a version is unavailable for counting. Press Return on a filename
to preview its unified diff and keep browsing from the file list. The preview
uses the file’s Tree-sitter parser for syntax colors. Use `<C-w>l` to enter the
diff, `<C-w>h` to return, `r` to refresh, and `q` to close.
The displayed revision stays fixed while you read. Widget mode navigates files
and hunk headers. Use Visual mode or toggle widget mode off for individual lines.

Press `o` on a hunk header to edit its first change in the tab you came from.
On an added or context line, `o` opens that line. On a removed line it opens
the position where the deletion happened. You can also press `o` on a filename
to edit its first change. A deleted file with no working copy stays in review.
Switch tabs normally to return and press `r` to include your edits.

The sidebar names the conversation that receives your feedback. With multiple
sessions open, select the name to open or focus another session's review tab.
Each tab keeps its checkpoint, Git bases and feedback drafts. Sessions sharing
a workspace see edits from every contributor since their own starting point.
Without a selected session, the review follows the current directory.

**Compare from…** opens on the current comparison point, marked ✓. Browse the
timeline by day with `j` and `k`. Press Return on a group of file edits to
expand it, or type `/` to filter by event, path or source, including folded
edits. Return on a point compares all repositories from that moment. An edit
represents the state just after the change. Esc closes the picker and keeps
your comparison. In the review sidebar, **Name selected point…** bookmarks
the applied point and **Checkpoint now** (also `:Weave checkpoint`) captures
the current workspace. History lives in the editor. Managed sessions capture
their start automatically.
Set `review.capture_on_start = false` to begin capture on first use.

**Include Git changes** starts checked. Each repository initially uses its
branch's upstream or identifiable parent, falling back to the session point.
Select a repository to browse commits or search by subject, branch, tag or SHA.
Its selection overrides that repository alone. The timeline includes observed
Git HEAD changes while Git is enabled. Set `review.include_git = false` to
start with the checkbox off.

Capture keeps Git object IDs for clean tracked files, plus dirty tracked text,
unsaved buffers and observed edits. Each scan reads at most **4 MiB of untracked
file contents** across the whole workspace and reuses unchanged versions.
Binary files and files over 1 MiB are excluded from text diffs. When an
external edit overwrites an uncaptured version, review shows **Earlier version
unavailable**.

Session-start and turn scans run in the background, one at a time per workspace.
Each takes its timeline position and unsaved text when requested. A later editor
or agent edit keeps its attribution. Disk changes with timestamps at or after
the request are picked up on a later scan. Refresh and checkpoint wait for
earlier scans before taking their own capture.

Review honors saved `.gitignore` files by default, including in workspaces
without a Git repository, where matching starts at the workspace root.
Ignored untracked files stay out of disk snapshots,
unsaved-buffer capture, and editor or agent edit history. Weave skips ignored
directories when looking for nested repositories. Open a nested repository as
the workspace root to review it under its own rules. Files already tracked by
Git remain reviewable, including inside ignored directories.

Use `review.ignore` for additional exclusions, including tracked files.
Its rules apply in order.
Use `"*"` for all workspaces, or `root_contains` for a filename glob matched
against files directly inside the workspace root. Patterns use gitignore syntax,
relative to that root. Untracked discovery also honors ripgrep's usual ignores.

```lua
require("weave").setup({
  review = {
    ignore = {
      { match = "*", patterns = { "node_modules/", "*.log" } },
      { match = { root_contains = "WORKSPACE*" }, patterns = { "/out/", "generated/**", "!generated/README.md" } },
    },
  },
})
```

Line attribution identifies the agent's session when known, your editor edits
as `you`, changes first seen in a scan as `unknown`, and changes supplied by a
Git base as `Git only`. Press `c` on a hunk header, a line or a Visual selection
to comment. The draft keeps the path, both line ranges and the quoted diff,
including deletions. Send it through the usual feedback flow or `:Weave flush`
in that review's conversation.

### Inline code feedback

Review code where it lives. Comment a line (or a visual selection) directly in
the source buffer, and the comments collect into one **code feedback** draft
that is sent to the agent as a single message.

weave sets **no keymaps** for this. They would be global normal- and
visual-mode bindings over every buffer in the editor, which is further than a
chat plugin should reach on its own, so bind them yourself:

```lua
local feedback = require("weave.feedback")
vim.keymap.set("n", ";;cc", feedback.comment_line, { desc = "weave: comment this line" })
vim.keymap.set("x", ";;cc", feedback.comment_selection, { desc = "weave: comment this selection" })
vim.keymap.set("n", ";;ce", feedback.edit_comment, { desc = "weave: edit the comment here" })
```

On a line carrying one of the [agent's annotations](#what-the-agent-sends-back),
`comment_line` **replies to the annotation** instead: same editor (titled
*Reply*, with the note quoted above the code), but the comment covers the
annotation's span and carries a snapshot of its text, so the flushed feedback
reads as an answer to the note rather than a remark about the code. If you
really do want a plain comment on that line, select it first — `V;;cc` never
replies.

Commenting highlights the span (`WeaveCodeFeedback`, a yellow background by
default — `:highlight` it to taste) and opens a small editor float for the
comment body, with **save** / **delete** / **cancel** buttons; `<CR>` in normal
mode saves. The quoted code shows as a real snippet — syntax highlighted, with
a line-number gutter that tracks the comment's **live** position (anchors
follow the code as it moves, and so do these numbers). **Closing the editor saves**, whether with `q` or by focusing
something else (every popup [closes on blur](#keymaps-inside-the-panel)) — you
often want to look at the code you are commenting on, and that must not throw
the comment away. **cancel** is the discard: it restores the body the editor
opened with. Backing out of a comment you never wrote removes it either way,
so no highlight is stranded, and saving an empty body deletes the comment too
— which makes "clear the box and save" a working way to drop one.

The draft appears in the sidebar's **Pending flush** section (below **Terminal
tasks**), which shows everything a flush would send: the comment draft as
`N comment(s)`, with annotation replies called out (`2 comment(s) (1 reply)`)
(activating it opens the full list — one row per comment,
`file:line  body`; activating a row **jumps to that comment's code** and opens
its editor there) and, when [edit tracking](#tutor-mode) is on, the unsent
edits as `N files edited` (activating it peeks the very diff a flush would
send). The **flush** button sends both halves as one turn —
`require("weave").flush()` bound to a button — and **discard** drops both: the
comments are cleared and the edit window is marked seen without being sent.

Comments are anchored with **extmarks**, not line numbers, so they follow the
code as it moves — including when the agent edits above them. A comment whose
code is deleted outright is counted as `⚠ N stale` in the sidebar, marked in
the list, and sent labelled *stale*, rather than silently pointing at whatever
moved into its place. Jumping to a stale comment still works: it lands on the
line its code was last seen at.
Extmarks die when a buffer unloads, so on reload weave re-finds each comment by
searching for the text it quoted; comments whose code is genuinely gone stay
orphaned rather than being dropped.

What the agent receives is the file and line range, the quoted code (fenced,
with the buffer's filetype), and your comment:

````text
Inline code feedback (1 comment):

1. lua/weave/session.lua:461
```lua
function Session:submit(text)
```
why is this queued rather than steered?
````

#### Commenting on the transcript

The same bindings work in the transcript, including expanded tool output panes.
These comments attach to a conversation, a stable entry ID, and original UTF-8
byte ranges, not to scratch-buffer lines. Highlights are reprojected after
resize, Markdown prettification changes, streaming, collapse, and reflow.

A comment on an entry outside the rendered window stays live, marked hidden.
Jumping to it reveals a bounded window around that entry and expands its tool
call when needed. Identical text in later messages never steals the anchor.
Selections may span several messages. Message prose, shell commands, and
separate stdout/stderr panes support precise ranges; unsupported generated
content and other custom tool details use an explicitly labelled whole-entry
anchor. Changed or unavailable targets retain their captured quote and state.

In **Typeset** mode, press `K` on a sent prompt or completed reply to select
the original Markdown and add a comment. Close the peek with `q` to see the
passage highlighted in the rendered message using `WeaveCodeFeedback`. The
highlight follows wrapped text and disappears when the comment is sent or
discarded. Inline code and math are marked as a unit. Fenced code, diagrams,
display math and images get an outline around the element. Select visible
content when possible. Markdown syntax alone may have no visible counterpart.

Transcript comments always belong to their captured conversation. **Pending
flush** counts and flushes only this session's comments, plus editor-global file
comments; another session's transcript comments remain pending. Queued delivery
consumes only the versions actually sent, preserving later edits. Direct
`feedback.send()` routes a single conversation's transcript feedback to its
owner, not the selected tab. Mixed-owner sends, unavailable conversations, and
custom sinks are refused with the draft retained; use each session's flush or
discard explicitly. File-only custom sinks retain their existing behavior.

Conversation history and transcript comments currently live in memory. They
survive model-side compaction, not editor restarts. Resetting or loading a
different conversation invalidates old anchors without reattaching them.
This feature requires the accompanying Fibrous source-mapping API; when running
working checkouts, put both updated plugins on the runtimepath.

#### Extending it

Two separate extension points.

**Producing comments.** Anything can add to the open draft — this is how a
plugin like perijove contributes comments from its own UI. No registration
needed:

```lua
require("weave.feedback").add({
  bufnr = 0,
  range = { lnum = 12, end_lnum = 14 },  -- optional col/end_col for a partial span
  body = "this cell reruns on every render",
  source = "perijove",                   -- attributed in the sent message
})
```

Comments from every source share the same draft UI. File comments choose their
destination at send time; transcript comments remain conversation-scoped.

**Receiving a sent draft.** A *sink* is where "send" delivers to. weave ships
one named `weave` (prompts the current session, queued behind an in-flight turn
like anything you type) and it is the default. Register your own to become a
target:

```lua
require("weave.feedback").register_sink({
  name = "perijove",
  label = "the notebook kernel",
  send = function(text, item)
    -- return true on success, or nil + an error message
    return do_something(text)
  end,
})

require("weave.feedback").send({ sink = "perijove" })
```

Registering an existing name replaces it rather than stacking. A sink that
returns an error or throws is reported and **the draft is kept**, so a failed
send never loses hand-written comments.

### Settings

Runtime switches live in one declarative registry (`weave.settings`), each
with exactly **one scope** — there is no global→session→view override chain,
just three homes:

| Setting | Scope | Type | Default | Meaning |
| --- | --- | --- | --- | --- |
| `show_thoughts` | view | boolean | `true` | Render thinking blocks (`;;t`) |
| `collect_tool_calls` | view | boolean | `true` | Fold consecutive tool calls under a live status summary |
| `show_diffs` | view | boolean | `true` | Render edit diffs (`;;d`) |
| `typeset_style` | view | style | Editor colors, `sans-serif` body | Typeset appearance for this panel |
| `transcript_markdown` | view | enum | `"Formatted"` | Transcript Markdown selector for Source, Formatted, and Typeset |
| `follow` | view | boolean | `true` | Lock scrolling to the bottom (`;;f`) |
| `track_edits` | global | boolean | `false` | Collect the USER's edits into the revision log (one log per editor, hence global) |
| `flush_with_next_message` | session | boolean | `true` | Attach pending comments and tracked edits when you submit from the prompt |
| `auto_send_edits` | session | boolean | `false` | Send this conversation debounced squashed diffs of your edits |
| `debounce_ms` | session | integer | `7000` | Quiet time before a batch goes out |
| `edit_gate` | session | boolean | `false` | Refuse the agent's `weave_write`/`weave_edit`/`weave_task_start` while you have edits it has not seen (it calls `weave_check_user_edits` to catch up) |
| `brief` | session | enum | `"normal"` | The agent's standing instruction profile (see [briefs](#tutor-mode)) |

**Collect tool calls** folds consecutive calls by default. Press
`<CR>` on the group's `[+]` to open it or `[-]` to close it. Each call has its
own `[+]` for inspecting details. Closing and reopening the group preserves
each call's expansion. When **Show thinking** is off, calls separated only by
thinking share a group.

```text
[+] 7 tool calls completed, 2 failed, 1 in progress
    read ×5 · read ×2 · read · grep ×2
```

The breakdown stays visible when you expand the group and wraps to the
transcript width. Tools appear in first-use order. Each tool gets a separate
count for each status, in the same order as the header. Here, five reads
succeeded, two failed and one is still running. Counts update as calls finish.

Completed calls use `WeaveToolGroupName` (muted blue), failed calls use
`WeaveToolHeaderFailed` (red), cancelled calls use `@comment`, and pending
and running calls share `WeaveToolHeaderInProgress` (amber). The disclosure
and status totals use `WeaveToolGroupSummary` (blue).

Weave shortens its own tool names, keeps the server prefix for other MCP
tools and falls back to the call kind when the provider omits the name.

Calls awaiting permission stay outside the group until answered. If a provider
omits the information needed to identify a client-side request, possible matches
stay visible until it resolves. Find **Auto-send edits** in **Settings** (`;;S`).

**Transcript Markdown** belongs to the panel. **Typeset** renders sent prompts and completed replies inline at the available width. In Editor colors, typeset prompts use `WeaveUserBubble` and replies use `WeavePanelSurface`. Streaming replies use formatted text. A failed entry keeps its text and displays a diagnostic. Tool and permission controls remain interactive. Press `K` on a reply to open its Markdown, select a passage and use your usual feedback action to comment on its exact source bytes. `;;c` still switches between Source and Formatted. Open **Settings**, then **Typeset appearance** under **View**, to choose body, heading and code fonts, size, numbering and colors for this panel. Paper also exposes grain, ink bleed, creases and coffee marks. **Apply** keeps the changes and **Cancel** restores the original style. Set `view.typeset_style` in setup to choose defaults for new panels, for example `{ colors = "Paper", body_font = "serif" }`. The Nix package includes the Typeset tools. Source installations need `pandoc`, `typst`, and `inkgrain` on the Neovim host's `PATH`.

*View* settings are per panel, *session* settings per conversation, *global*
per editor. The sidebar renders the subset named in `settings.sidebar`
(setup-configurable); the **Settings** header above them — or `;;S` — opens
the full window: every setting grouped by scope, controls shaped by type
(checkbox / `vim.ui.input` / `vim.ui.select`), and the **preset** buttons.

A preset is a button, not a state: it sets exactly the keys it names and
leaves the rest untouched. Hand-editing a setting afterwards puts you in no
preset at all, and nothing pretends otherwise. Two ship by default — `tutor`
and `normal` — and `settings.presets` adds your own.

Flipping `auto_send_edits` or `edit_gate` on while `track_edits` is off turns
tracking on too, out loud — a toggle that silently does nothing would be
worse.

### Tutor mode

The same idea as inline feedback pointed the other way: instead of you
reviewing the agent's code, the agent reviews **yours**. Tutor mode is a
**preset**: the `[tutor]` button in the settings window sets `track_edits` and
`brief = "tutor"` in one press; the `[normal]` preset is the way back.

The shipped preset does **not** turn `auto_send_edits` on. Everything you
write is collected and reaches the agent with your next prompt or an explicit
`flush`, which also takes your inline comments. The pieces are ordinary
settings, so the other shapes are just other combinations: `auto_send_edits`
for the tutor on a timer, or `edit_gate` for one that never interrupts (the
agent pulls with `weave_check_user_edits` before it may write).

The **brief** is what makes the agent a tutor rather than an assistant: a
standing instruction profile, sent when the setting changes — and re-announced
to every fresh conversation (`/new`, restore), so the mode survives them. The
shipped ones live in [`prompts/briefs/`](prompts/briefs) as markdown you can
edit; `settings.briefs` adds your own, and a new profile appears in the
`brief` enum next to `normal` and `tutor`. See [Agent
prompts](#agent-prompts).

Delivery is **per session** — a tutor in one panel and an ordinary assistant
in another is a normal thing to want. Collection is editor-global; each
session tracks what it has already **seen** (one cursor, shared by all three
roads out: auto-send, the edit gate, and a manual flush), so two of them never
eat each other's window.

What the agent receives is one **squashed diff** of everything you changed
since its last update — not a replay of every keystroke. A line you typed and
retyped five times arrives as whatever it finally says, and a change you made
and then undid does not arrive at all. File creations and deletions are in
there too.

To send a batch without typing a prompt, bind **Flush** or use `:Weave flush`:

```lua
vim.keymap.set("n", ";;F", require("weave").flush, { desc = "weave: flush edits + comments" })
```

It sends the edits the agent has not seen **and** the [inline
comments](#inline-code-feedback) you have written but not sent, as **one
turn**: they are one thought, and delivering them separately makes the agent
answer the diff before it has read the question. Each half keeps its own
delivery hook, so a batch wiped by a cancelled turn re-arms the edits and
leaves the comments in the draft. With nothing pending it says so rather than
sending an empty turn. The sidebar's **Pending flush** section shows what the
next flush would carry — the comment count and the unsent-edits file count,
each a click away from its detail — with **flush** and **discard** buttons
for the whole bundle.

With `auto_send_edits` on, batches *also* go out on their own: after **7
seconds of quiet** (`debounce_ms`), or after **60 seconds** regardless if you
never stop typing, **interrupting** the turn in flight (the same thing `<C-S-x>`
does). Either way the cursor only advances when a diff actually reaches the
wire: a send that dies parked behind a cancelled turn is re-squashed into the
next one instead of being lost.

`require("weave.edit_sync").flush_now(session)` is the edits-only half, if you
want them without the comments.

Sends appear in the transcript as a single quiet line (`⇅ sent 2 files you
changed`) rather than as prose you appear to have written; `K` on it shows the
diff that went out. They do not join your `<C-Up>` prompt history either.

**Only your edits are sent.** Anything weave's own `weave_write`/`weave_edit` tools do
is excluded, and so is a reload from disk. The one gap is a shell command the
agent runs itself — a formatter, a codemod — which weave cannot see the writes
of; the shipped tutor prompt tells the agent that a hunk may be its own work.

#### What the agent sends back

Feedback lands **on the code**, through the `weave_annotate` tool: a highlighted span
(`WeaveAnnotation`, teal by default) with the message rendered beside it as
virtual lines. That is the point — chat scrolls away, an annotation sits on the
line it is about.

```lua
-- read it, done with it
vim.keymap.set("n", ";;x", require("weave").dismiss_annotation, { desc = "weave: dismiss annotation here" })
-- clear the lot
vim.keymap.set("n", ";;X", require("weave").dismiss_annotations, { desc = "weave: dismiss all annotations" })
```

The agent can also list, rewrite and dismiss its own annotations
(`weave_annotate_list` / `weave_annotate_update` /
`weave_annotate_dismiss`), and `weave_annotate` with no span is a plain
`vim.notify` for something that has no one line to point at.

Annotations can be **replied to**: `;;cc` on an annotated line opens the
comment editor as a reply (see [inline code feedback](#inline-code-feedback)),
and the reply travels with the next flush, quoting the note it answers as
`reply to your annotation #N`. While a reply sits unsent, the annotation grows
a dimmed `↩ reply pending` line so you can see which notes you have already
answered. The agent is told to act on a reply through the annotation it names —
rewriting it to continue the thread on the code, or dismissing it once the
point is settled.

Annotations are anchored with extmarks, like your comments are, so they follow
the code while you keep typing. Because in tutor mode you are *always* typing,
the tool also takes the text the agent expected to find at that line: if it has
moved, the note is re-found by that text, and if the text is nowhere the call
is **refused** rather than highlighting whatever moved into the spot. An
annotation on a file you have since closed waits for you to open it again.

Every builtin preset allows annotating, **read-only included** — that is the
preset tutor mode normally runs under, and an agent that can review but not
speak would be useless. It is still workspace-scoped like every other weave
tool. Both directions of feedback are documented together under [Inline code
feedback](#inline-code-feedback); they share the anchoring layer but not their
namespaces, so `;;x` never dismisses one of your own comments.

Everything about the mode is configurable — see `edits` and `settings` under
[Configuration](#configuration). The brief prompts especially: they are the
whole agent-facing contract, and rewriting them is how you get the tutor you
actually want. They are markdown files — see below.

### Agent prompts

Every block of prose weave sends to an **agent** lives in
[`prompts/`](prompts) as markdown, not as a Lua string literal, because these
are meant to be rewritten and editing prose inside a `table.concat` of quoted
lines is miserable:

| File | What it is |
| --- | --- |
| `prompts/briefs/tutor.md` | The tutor brief: what makes the agent review your work instead of doing it |
| `prompts/briefs/normal.md` | The way back — announced when you leave a non-default brief |
| `prompts/edits.md` | The preamble ahead of each batch of your edits |
| `prompts/sandbox_steering.md` | What a [sandboxed](#sandbox) agent is told about where the real project is |

They are read **at send time**, so editing one takes effect on the next send —
no restart, no reload. Point weave at your own copies instead of editing in
place (an update would overwrite those):

```lua
require("weave").setup({
  -- by name, for weave's own prompts
  prompts = { sandbox_steering = "~/dotfiles/weave/steering.md" },
  settings = {
    briefs = {
      -- briefs carry their own file, so your own profiles work the same way
      tutor = { prompt_file = "~/dotfiles/weave/tutor.md" },
      rustacean = { prompt_file = "~/dotfiles/weave/rust-tutor.md" },
      -- or inline, which still wins over a file
      terse = { prompt = "[weave] Answer in at most three sentences." },
    },
  },
})
```

Paths are absolute or `~`-relative; a bare name resolves inside weave's own
`prompts/` dir, never the cwd. A file that will not load is a warning and a
prompt that says nothing — never a failed send.

Short refusals the agent reads at the point of failure (a permission deny, the
edit gate's "you have not seen the user's edits yet") stay in the code beside
the check that emits them: they are one line each, and a file per sentence
would make them harder to find, not easier.

---

## Configuration

`setup(opts)` deep-merges `opts` over the defaults. All fields are optional.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `provider` | `string` | `"claude-agent-acp"` | Key of the `acp_providers` entry to start by default |
| `acp_providers` | `table` | 13 built-ins | Agent launch definitions (see below) |
| `mcp_servers` | `list` | `{}` | MCP servers handed to **every** provider at session start |
| `tools` | `table` | `{ enabled = true }` | weave's own MCP tool suite (`weave_read`/`weave_write`/`weave_edit`, `weave_glob`/`weave_grep`, task lifecycle, `weave_web_fetch`) via clankbox; `clankbox_path`, `ripgrep_path` and `curl_path` override binary/checkout auto-detection |
| `permissions` | `table` | `{ presets = {} }` | Startup permission template + setup-time presets; active policy and grants are per Session (see [Permission presets](#permission-presets)) |
| `subagents` | `table` | see [Subagents](#subagents) | Hierarchy, concurrency, retained-run and provisioning limits |
| `sandbox` | `table` | `{ mode = "on" }` | Agent process confinement (bubblewrap on Linux, Seatbelt on macOS — see [Sandbox](#sandbox)) |
| `edits` | `table` | see below | Edit-batch delivery mechanics ([tutor mode](#tutor-mode)); the on/off switches are runtime [settings](#settings) |
| `settings` | `table` | see below | The runtime-settings surface: sidebar subset, default overrides, agent briefs, presets |
| `prompts` | `table` | `{}` | Per-name overrides of weave's shipped [agent prompts](#agent-prompts): a path to your own markdown file |
| `debug` | `boolean` | `false` | Write a debug log (via the bundled logger) |
| `view` | `table` | see below | Default panel geometry |
| `keys` | `table` | see [Keybinds](#keybinds) | Key(s) per named action |

### Diagnostic logs

With `debug = true`, general debug output is written to
`stdpath("cache") .. "/weave_debug.log"`.

Weave silently ignores unrecognized ACP extension notifications (method
names starting with `_`). It records other unrecognized ACP messages and
notifications in a JSONL file regardless of the `debug` setting.

```
stdpath("state") .. "/weave/acp-unrecognized.jsonl"
```

On a default Linux setup this is
`~/.local/state/nvim/weave/acp-unrecognized.jsonl`. Each line contains a UTC
timestamp, a reason, the provider when known, and the raw message (structured
session transport credentials are redacted in both logs). The file is
owner-only (`0600`) on POSIX systems. Raw ACP payloads can include prompts,
paths, and source text, so treat it as private diagnostic data. It is safe to
delete or truncate; Weave recreates it when the next unrecognized message
arrives. To print the exact path for the current Neovim:

```vim
:lua print(vim.fn.stdpath("state") .. "/weave/acp-unrecognized.jsonl")
```

Use `view` to set the panel defaults. Each `open` or `toggle` call can override
`width`, `sidebar_width` and `prompt_height` for that panel.

| `view` field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `content_visibility` | `string` | `"button"` | `"auto"` opts into viewport rendering; offscreen native buffer rows are blank |
| `width` | `integer` | `100` | Total docked panel width (columns) |
| `sidebar_width` | `integer` | `30` | Sidebar column width (clamped to at most half the panel) |
| `sidebar_min_width` | `integer` | `64` | Minimum Weave split width in columns for displaying the sidebar |
| `prompt_height` | `integer` | `6` | Resting height including the status row and five editable rows. The draft grows with its content, up to 8 text rows by default. |

`edits` configures how edit batches reach the agent (whether they do at all is
the `track_edits`/`auto_send_edits` runtime [settings](#settings)):

| `edits` field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `max_wait_ms` | `integer` | `60000` | Ceiling from the first unsent edit, so continuous typing still gets sent (the quiet window itself is the `debounce_ms` setting) |
| `on_flush` | `string` | `"interrupt"` | `"interrupt"` cancels the turn in flight (like `<C-S-x>`); `"queue"` waits behind it. An explicit flush always interrupts |
| `max_diff_bytes` | `integer` | `102400` | Cap on one batch's diff; truncation is announced, never silent |
| `edits_prompt` | `string` | unset | Preamble ahead of each batch of edits, inline. Unset = [`prompts/edits.md`](prompts/edits.md) |

`settings` configures the runtime-settings surface. The shipped `tutor` brief
is the entire agent-facing contract — it asks for annotations over chat,
presses for **brevity** (you are mid-flow, and every annotation pushes your
code down the screen), discourages empty praise, and forbids doing the work
for you. But a tutor for learning Rust and a tutor for reviewing a colleague's
style want different words, so it is [a markdown file](#agent-prompts).

| `settings` field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `sidebar` | `string[]` | `show_thoughts`, `show_diffs`, `transcript_markdown`, `follow`, `collect_tool_calls` | Which settings get a permanent sidebar row; everything else lives behind the Settings header |
| `defaults` | `table` | `{}` | Per-key overrides of the builtin setting defaults (e.g. `{ debounce_ms = 3000 }`) |
| `briefs` | `table` | `normal`, `tutor` | The `brief` enum's options: `name = { prompt_file = "..." }` (or `prompt = "..."` inline, which wins). Non-default briefs are re-announced to every fresh conversation |
| `presets` | `list` | `tutor`, `normal` | Settings-window buttons: `{ name = "...", settings = { key = value } }`; each sets ONLY the keys it names |

```lua
require("weave").setup({
  view = { sidebar_width = 40 },   -- a wider sidebar by default
})
```

### Keybinds

Every key weave binds is a **named action** (the names are in the
[keymaps table](#keymaps-inside-the-panel); the machine-readable list is
`require("weave.keys").ACTIONS`). `keys` maps action names to their key(s):

```lua
require("weave").setup({
  keys = {
    sessions = ";S",                        -- rebind (the default is gone)
    peek = { "K", "gp" },                   -- several keys for one action
    submit = { { "<C-CR>", mode = "i" } },  -- an entry with its own mode(s)
    cancel = false,                         -- disable an action entirely
  },
})
```

A value is one key (string), a list of keys, or a list of entries
`{ lhs, mode = ... }`; `false` disables the action. An entry **without**
`mode` keeps the action's default modes — so rebinding `submit` keeps its
insert-mode half unless you say otherwise. Where an action binds, and its
default modes, follow from its scope:

| Scope | Bound where | Default modes |
| --- | --- | --- |
| panel | every panel buffer (root canvas, transcript, prompt input) | `n` |
| prompt | the prompt input buffer | `n`, `i` |
| transcript | transcript entries (fibrous on_key routing) | `n` |
| float | weave's floating windows (modals, peek, task list) | `n` |

`permission_prefix` is special: it is not bound itself — `<prefix>1` …
`<prefix>9` answer permission option N.

Rebinds apply to panels/floats opened **after** `setup()` (in practice: put
`setup()` in your config and never think about it again).

### Providers

`acp_providers` maps a key to a launch definition:

```lua
require("weave").setup({
  provider = "gemini-acp",
  acp_providers = {
    ["my-agent"] = {
      name = "My Agent",              -- display name in the picker
      command = "my-acp-binary",      -- executable on $PATH, speaks ACP over stdio
      args = { "--acp" },             -- optional
      env = { API_KEY = "…" },        -- optional
      -- mcpServers = { … },          -- optional per-provider MCP override
      session_defaults = {           -- optional; IDs depend on your provider
        ["model-option-id"] = "preferred-model-value-id",
        ["effort-option-id"] = "high",
      },
    },
  },
})
```

Built-in provider keys (you still need the corresponding binary on `PATH`):
`claude-agent-acp`, `claude-acp`, `gemini-acp`, `codex-acp`, `opencode-acp`,
`cursor-acp`, `copilot-acp`, `auggie-acp`, `mistral-vibe-acp`, `cline-acp`,
`goose-acp`, `kiro-acp`, `pi-acp`. See `lua/weave/config_default.lua` for
their exact commands.

#### Provider session defaults

A provider's `session_defaults` maps ACP config **field IDs** (`configOptions[].id`)
to **value IDs** (`options[].value`), not display labels or category names. The
example above uses placeholder IDs; use those advertised by your provider.
Agents can discover them with `weave_session_introspect` (see
[Session introspection](#session-introspection)).
For older providers exposing only `models`/`modes`, use `model`/`mode` as
the field IDs and their model/mode IDs as values. Omit the map for no automatic
defaults.

For one Session, pass `config_defaults = { [field_id] = value_id }` to
`weave.new_session(opts)`, or to `weave.open(opts)` / `weave.toggle(opts)`
when creating a session. Fields in this map override the provider's
`session_defaults`; omitted fields still inherit their provider defaults.
An invalid override waits until it becomes available instead of falling back
to the provider's value. The map is copied at creation, so caller mutations
and other sessions cannot change its overrides. The internal registry's
`add(opts)` and `Session:new(opts)` accept the same option.

Defaults are reconciled at session creation and whenever the provider updates
its available config. A missing field or unavailable value stays pending until
it becomes valid. Model defaults run before mode and other dependent defaults,
and each response's updated options are checked before the next write. The
session-details window tracks those fields and values while open.

A manual selection overrides that field's default for the rest of that ACP
conversation, even if the field later disappears and returns. Explicitly
reselecting the current value through the model/mode picker also counts.
Automatic defaults do not count as manual selections. Config writes run one at
a time, with manual choices ahead of pending defaults. If a default is already
in flight, the manual choice follows it; prompts and tools are not queued here.

Repeated identical notifications do not repeatedly retry a rejected or
unconfirmed default. A changed value, available value set, or relevant
model/mode configuration allows reconsideration. Failed writes are reported
through the usual notification.

Defaults and manual-choice tracking are per conversation, not per provider
process. `/new` resets manual-choice tracking and reapplies defaults, retaining
that Session's copied `config_defaults` overrides. Restoring a conversation also
resets manual-choice tracking and reapplies both provider and per-session
defaults, even if that replaces a manual choice from the previous conversation.

After a successful load, each valid configured default is explicitly sent once,
even if the provider reports that it is already selected. Matching restored
values are not treated as proof that the setting was applied. Missing fields
and unavailable values still wait until valid; model defaults are sent before
dependent defaults. Fields without defaults keep the provider-reported values.
Normal reconciliation continues after that initial write, and manual selections
made in the restored conversation take precedence. Identical notifications do
not repeatedly force the same write, including after a rejection.

### MCP servers

`mcp_servers` is a list of servers the **agent** spawns and connects at session
creation (this is not Neovim's own MCP connection). A provider entry's own
`mcpServers` overrides the global list for that provider. Each entry is
`{ name, command, args, env }` where `env` is a list of `{ name, value }`.

With `tools.enabled` (the default) weave also appends a **clankbox** entry,
the stdio shim run by this very nvim, carrying weave's own tool suite. Managed
sessions require a clankbox version with authenticated call-context support;
an old unbound broker/RPC transport is refused. The editor owns one registry
and broker, with a distinct revocable capability for each session connection.
Capabilities are sent via shim environment, never tool arguments, and redacted
from structured ACP logs. Every
public endpoint starts with `weave_`, so agents that flatten MCP endpoints and
their builtins into one namespace cannot confuse the two:

- `weave_read`/`weave_write`/`weave_edit`, with live-buffer awareness: a
  file open in the editor is read as you currently see it and written *through*
  the buffer.
- `weave_glob`/`weave_grep`, discovery over
  [ripgrep](https://github.com/BurntSushi/ripgrep) with Claude-compatible
  parameters (`output_mode`, `-i`, `-n`, `-A`/`-B`/`-C`, `glob`, `type`,
  `multiline`, `head_limit`). Files with unsaved edits are searched as they
  stand in the buffer through a second `rg` on stdin, so a file's results
  cannot change flavour just because it happens to be open. Pass
  `buffers = "off"` for pure disk. Needs `rg` on Neovim's `PATH` or
  `tools.ripgrep_path` set; without it `weave_grep` errors and `weave_glob`
  falls back to a slower `vim.fn.glob` walk.
- `weave_diagnostics`, `weave_document_symbols`, `weave_workspace_symbols`,
  `weave_definition`, `weave_references`, and `weave_hover` expose cached
  diagnostics and already-attached language servers. See
  [Editor language tools](#editor-language-tools).
- `weave_task_list` lists managed tasks, newest first, with `status` set to
  `running` (default), `all`, `failed`, or `successful`. `failed` includes killed
  tasks; `successful` means exited with code 0. `limit` sets the maximum number
  returned (positive integer, default 10), applied after filtering. Summaries
  include task IDs, state, command, and working directory; use
  `weave_task_status` for output. Authenticated agents see and control only their
  own live-conversation tasks and tasks owned by descendants.
- `weave_task_start`/`weave_task_status`/`weave_task_wait`/`weave_task_kill`,
  a lifecycle over managed shell tasks (surfaced in the sidebar's *Terminal
  tasks* section).
- `weave_session_introspect`, a read-only snapshot of session config, choices,
  defaults, manual overrides, pending config writes, and runtime settings.
- `weave_web_fetch`, written for parity with Claude's own WebFetch: same `url`
  and `prompt` parameters, `http://` upgraded to `https://`, HTML converted
  to markdown, a 15-minute cache, and a redirect to a **different host**
  reported rather than followed. The URL is what your permission rule matched,
  so quietly following would make the rule a lie. It needs `curl` on Neovim's
  `PATH` or `tools.curl_path` set. One difference, stated rather than faked:
  Claude's tool answers `prompt` using a second small model; weave has none to
  call, so it returns the page whole for the agent to apply the prompt to
  itself. Because the gated resource is the URL, rules can scope by host:
  `{ tool = "weave:web_fetch", resource = "https://docs.example.com/**",
  decision = "allow" }`.

The permission engine deliberately keeps its stable `weave:<short-name>`
actions, so the public endpoint `weave_write` is still configured by a
`weave:write` rule. For `weave_glob`/`weave_grep` the gated resource is the
search **root**, not the files matched: a deny rule on `*/secrets/*` blocks a
search rooted inside that directory, but not a cwd-rooted search that surfaces
content from within it. Gating per result would mean one prompt per file;
content-level exclusion belongs in rg's own filters.

### Editor language tools

These tools query Neovim diagnostics and language servers without navigating,
saving, or applying edits. They are registered with the normal MCP suite; no
extra LSP plugin is required.

| Tool | Input and behavior |
| --- | --- |
| `weave_diagnostics` | `path` **or** `buffer` for one target, or neither for workspace cache aggregation; optional aggregate `root`. Exact `severity` and `source` filters |
| `weave_document_symbols` | `path` **or** `buffer`; flattened symbols with `container`, full `range`, and `selection_range` |
| `weave_workspace_symbols` | Required `query` (empty allowed), optional `root`; uses clients with readable loaded buffers in that root |
| `weave_definition` | `path` **or** `buffer`, `line`, `column`; normalized locations/LocationLinks, including `target_range` |
| `weave_references` | Same position inputs, plus `include_declaration` (default `true`) |
| `weave_hover` | Same position inputs, plus `max_chars` (default 16000, maximum 64000 Unicode characters across returned texts) |

#### Explicit background loading

Every file-targeted tool, **including diagnostics**, rejects an unloaded target
unless the agent explicitly passes `load = true`. The structured error has
`status = "buffer_not_loaded"`, no successful empty result, and a
`next_action` showing the flag needed.

With `load = true`, Weave first authorizes the file, then loads an existing
regular file without opening a visible window or changing focus itself.
New buffers are unlisted; existing buffers retain their listing state.
Normal read/filetype autocmds and the user's configured LSP setup may run,
including starting configured servers. This is why loading is opt-in.
Weave does not invent server commands, create missing files, or request a save.
The buffer remains loaded after the call so attached LSPs can keep working.
`target.loaded_by_tool` says whether **this call** loaded it.

A loading/setup failure can leave a buffer loaded and is reported explicitly.
Redirected/renamed targets are refused rather than queried under an old
permission. Source paths are also rechecked after a pending approval.

Workspace queries never bulk-load files. To prepare a file, first use a
file-targeted tool with the flag:

```json
{
  "path": "src/Main.java",
  "load": true,
  "startup_timeout_ms": 120000,
  "diagnostic_timeout_ms": 120000
}
```

That object is suitable for `weave_diagnostics`. Position tools also need
`line` and `column`; only diagnostics accepts `diagnostic_timeout_ms`.

#### Client readiness and deadlines

Responses separate **protocol initialization**, **operation support**, and
**diagnostic reporting** for every observed client. Unsupported and initializing
clients are listed, not silently discarded.

| Field | Meaning |
| --- | --- |
| `clients[].state` | `initializing`, `ready`, `unsupported`, `stopped`, or `detached` |
| `initialized`, `attached` | Independent protocol/attachment facts |
| `supports_method` | Whether the initialized client supports the requested LSP operation; null before initialization or for push-diagnostic/cache queries |
| `status` | Request outcome: `ok`, `error`, `timeout`, `unavailable`, or `not_requested` |
| `indexing` | `"unknown"`: initialized does **not** mean fully indexed |
| `analysis_complete` | Always `false`; these tools cannot prove complete analysis |

`startup_timeout_ms` is a separate asynchronous attachment/initialization
budget, maximum 300000 ms. Its default is 120000 ms after `load = true` or
when clients are initializing, otherwise 0. Set 0 for an immediate state
snapshot. A positive budget waits for a client that supports the requested
operation, even if a formatter attaches first or capabilities are registered
later. Waiting ends early if all observed clients stop or detach.
At the deadline, ready clients can still answer, with initializing
clients retained and `partial = true`. No usable client produces an
`isError` result whose JSON distinguishes `no_server`, `initializing`,
`unsupported`, or a stopped/detached server. `startup` includes state,
elapsed time, budget, and whether waiting timed out.

The actual LSP `timeout_ms` starts **after startup waiting**, defaults to
3000 ms, maximum 30000. Pending requests are cancelled at the deadline;
late/duplicate callbacks cannot answer twice. Per-client request failures
produce partial results, including when every request failed. Raw server
errors are omitted because they may contain unauthorized paths or text.
`next_action` suggests how to retry when appropriate.

Both startup and request waits are non-blocking. Session reset/close/cancel
stops them. Changed, renamed, or unloaded source/anchor buffers are refused;
revoked permissions are rechecked and detached/stopped clients cannot disclose
late results. A source edit during a long startup requires a new query.

#### Diagnostics: reporting is not initialization

Diagnostics include the editor cache across **all namespaces**, including
non-LSP linters. A response always says `coverage = "cached"`,
`fresh = false`, and `can_conclude_clean = false`. Even an empty list is
**not proof that the file is clean or that indexing/checking finished**.

Each client's `diagnostics` object identifies its anchor `buffer` and reports:

- `state = "not_received"`: no attributable diagnostic publication observed.
- `"version_unknown"`: a report arrived, possibly empty, without a confirmed
  document version.
- `"stale"`: the report belongs to an earlier version/changed buffer.
- `"current_version"`: a report was observed for this buffer's current version.
- `report_received`, `report_count` (including **0**), `report_version`,
  `current_version`, and `current_version_confirmed`.

Weave observes standard push/pull diagnostic handlers without replacing their
behavior and records publications only when the handler actually updates the
diagnostic cache. Empty publications count as reports. Client-specific custom
handlers, preexisting reports, and non-LSP cache updates may not be attributable;
their coverage remains unknown rather than inferred from cached contents.

Push diagnostics have no standard server capability advertising their support.
`push_support` is therefore `"unknown"` until a push report is observed;
`pull_support` reports the standard pull-diagnostic capability. A formatting
capability or a client's name is never used to infer absence of diagnostics.

For example, ready **none-ls** and initializing **jdtls** produce separate client
states, `status = "diagnostics_pending"`, and incomplete coverage. An empty
none-ls report cannot satisfy jdtls's pending report. Even after jdtls publishes
an empty current-version report, unconfirmed clients remain listed. Weave never
guesses which initialized clients are formatting-only.

For a specific file, `diagnostic_timeout_ms` waits for current-version reports
from **each observed client**, discovering new clients during the wait.
Default: 30000 ms after `load = true`, otherwise 0 for an immediate cache
snapshot; maximum 120000. Unknown providers can keep coverage pending until the
deadline. This does not launch an arbitrary check or prove full indexing.
Cached results remain available on timeout, with `partial = true`,
`diagnostic_wait.timed_out = true`, and per-client report states.
Diagnostics use `status = "diagnostics_pending"`,
`"diagnostics_unconfirmed"`, or `"ok"`; even `ok` only means the observed
clients supplied current-version reports, not that the file is clean.

Workspace diagnostics are explicitly `diagnostic_scope = "workspace_cache"`
and incomplete. Readiness of an anchor buffer cannot establish coverage of all
files. Positive `diagnostic_timeout_ms` requires a specific file/buffer.
Aggregate cache queries do not create buffers, wait for each file, or infer
whole-workspace analysis from one client's report. Their `next_action` is
`query_file`: choose a specific `path` or `buffer` to wait for reports.
Per-file queries can suggest retrying with a positive diagnostic wait.

#### Coordinates, limits, and permissions

A buffer reference is an existing numeric ID, exact name, or unambiguous suffix.
Named buffers are authorized by resolved file paths, not IDs/suffixes; ambiguous
errors never enumerate other buffers. Unnamed/non-file buffers require rules for
their `buffer:<id>` resource for both the query and `weave:read`; scoped
builtins do not implicitly grant editor-global scratch buffers.

Relative paths and default roots use the **calling Session's** project,
independently of tab selection/editor cwd. Pass `path` or `buffer`, not
both; neither combines with `root`. There is no implicit current buffer.

Positions use **1-based lines and UTF-8 byte columns**, exclusive range ends,
and input columns must be at character boundaries. Weave converts each
client's UTF-8/UTF-16/UTF-32 encoding and merges duplicate locations/symbols,
retaining `client_ids`. Unsaved buffers win over disk, and Neovim flushes
pending document changes before LSP requests.

JSON results contain `items`, `total`, `offset`, `limit`,
`next_offset` (null on the last page), `truncated`, and `filtered`.
Limits follow permission filtering/sorting/deduplication: default 100, maximum
1000; zero-based `offset` defaults to 0. Each page is a new live query.
Diagnostic messages are capped at 4096 Unicode characters; symbol names at
1024 and details at 2048; truncation of messages/hover text is flagged.
Normalization scans at most 10000 entries.

Authorized unopened **result locations** may be read from disk to convert
columns, without loading their buffers or starting their LSPs. Reads are cached
per query, limited to 8 MiB/100000 lines overall. Unreadable/out-of-budget or
unconvertible locations are omitted and mark `truncated`. Only local file
URIs are returned. Unresolved workspace symbols may have null `range` and
`range_available = false`.

Permission actions use short names, e.g. `weave:diagnostics`.
Read-only/Edit allow all six inside the workspace; Ask prompts normally;
Auto/YOLO retain their usual scope. Every source/result is additionally checked
against `weave:read`, including canonical symlinks. Workspace aggregates stay
inside their requested root even under YOLO. Tool-specific allows never defeat
a separate read deny. Ask-once approval covers its rule only within the approved
scope; different ask/deny rules omit results with `filtered = true`, without
leaking paths or prompting per discovered file. Cross-file results outside that
scope require existing allows/grants. This is stricter than the root-only
`weave_glob`/`weave_grep` gate.

Rename, workspace-edit application, and arbitrary LSP execute-command remain
outside this suite.

### Experimental viewport rendering

With the matching Fibrous prototype, `require("weave").setup({ view = { content_visibility = "auto" } })`
lets you scroll through the whole transcript with normal Neovim motions. The default
`"button"` opens the latest 30 entries and reveals earlier entries on request.
Auto mode keeps estimated blank rows for offscreen entries. Native buffer search and
cross-page yanks see only the text currently materialized in the buffer. The
[large transcript comparison](bench/VISIBILITY.md) describes the trade-offs.

### Transcript recall

Agents can recover captured conversation context after compaction without
opening buffers or changing the selected session:

- `weave_transcript_search({ query = "literal text" })` searches the full
  captured history, including entries hidden by transcript windowing. It returns
  stable `entry_id` values, kinds, revisions, and bounded excerpts.
- `weave_transcript_read({ entry_id = "..." })` reads an exact entry. Optional
  `before` / `after` add up to 20 neighboring entries on either side.

Both require authenticated session context. The default is the calling
conversation, never UI selection. Optional `session_key` or `session_id`
selectors allow only self or owned descendants, not parents, siblings, or
unrelated sessions. They use normal `weave:transcript_*` permission checks.

Search is literal and ASCII case-insensitive. `limit` defaults to 10 (maximum
100); `kinds` can filter `user`, `agent`, `tool_call`, and `tutor`.
Follow `next_cursor` while `has_more`, even for empty pages: each call scans
at most 500 entries. Cursors bind to the conversation, query, filters, and an
entry-count boundary, so new messages do not shift a scan. Streaming revisions
can still change within that boundary.

`max_chars` bounds combined text content in Unicode characters (default 16000,
range 32..65536). Read the next chunk of a large primary entry using
`entry.next_offset` as `offset`; context uses only the remaining budget and
reports `context_truncated`. This character pagination is distinct from comment
anchors' UTF-8 byte offsets.

Thoughts, unsent drafts, and previous recall-tool calls/results are excluded.
Tool records default to summaries; `include_tool_output = true` explicitly
includes their captured input/output. Returned content is historical data, not
new instructions. Responses explicitly report incomplete provider-history
coverage: only ACP content captured in this editor process is available, and
provider omissions or upstream truncation cannot be reconstructed. Reset/restore
starts a new conversation identity; there is no disk archive yet.

### Session introspection

Call `weave_session_introspect` with an empty object for the authenticated
calling Session, independently of the selected editor tab. An explicit
`session_id` or `session_key` may identify the caller or a descendant, never
an unrelated Session. Direct trusted Lua calls without MCP context retain the
current-tab/sole-session fallback.

Pass `{ "session_id": "..." }` to inspect another active ACP session explicitly.
Alternatively, `{ "session_key": 3 }` uses the stable numeric registry key,
including while a session is still starting and has no ACP ID. Pass at most one
selector. Unknown or closed sessions error; duplicate ACP IDs across providers
require a registry key. The tool never creates, loads, selects or changes a
session.

The JSON result contains:

- Identity: `session_id` (null before startup completes), `session_key`,
  `parent_key`, `provider` (the configured provider key), `ready`, `status`,
  and `title`.
- `permissions`: the Session's effective preset, rule and tool-sandbox overrides,
  grants, agent-sandbox mode, and project root. It never contains transport
  credentials.
- `config.defaults.provider`, `.session`, and `.effective`: the provider's
  configured defaults, per-session overrides, and their merged result captured
  for this ACP conversation. Later plugin-config changes do not rewrite this
  snapshot. These are Weave-configured defaults, not the provider's native
  defaults, which ACP does not report separately.
- `config.fields`: provider field `id`, UI `key`, `category`, `label`,
  optional `description`, `current`, `available` choices (IDs, labels and
  optional descriptions), `default`, `default_source` (`provider`, `session`,
  or null), `default_valid`, `manual`, and `force_pending`. Defaults for
  missing fields remain listed with `advertised = false`, null current value
  and no choices; manual intent also survives disappearing fields.
  `default_valid` means the default is an advertised choice,
  not that it has been applied.
- `config.defaults_enabled`, `.in_flight`, and `.queued_manual`: reconciliation
  state. Pending writes contain only `id`, `value`, `automatic`, and `forced`.
  Current values are Weave's last observed or acknowledged values, not an
  independent check of what a provider actually applied.
- `settings.global`, `.session`, and `.view`: runtime setting specs with
  `key`, `scope`, `label`, `type`, `current`, configured `default`,
  `builtin_default`, `available` choices, and integer `min` where applicable.
  Runtime defaults reflect the current plugin configuration; existing stores
  keep their current values. Integers have no finite choice list (`available`
  is null).

Absent config values and pending writes are null; empty default maps are JSON
objects and field/choice/queue lists are arrays. No transcript, brief prompt,
launch argument, or environment variable is included. All builtin permission
presets allow this read-only tool; custom rules can gate or deny
`weave:session_introspect`.

### Tool call rendering

Every tool call in the transcript is drawn by `weave.view.tool_call.Entry`,
which is parameterized by three subrenderers you can swap individually:

| prop | what it draws |
| --- | --- |
| `render_header` | the status-colored `[+]` / `[-]` control, tag, and title; only the control toggles expansion via Enter/click |
| `render_body` | directly under the header, **always visible** — the call's primary display (the builtin draws the edit diff here) |
| `render_metadata` | the `<CR>`-toggleable detail: kind, file, status, raw input/output, content body |

`[+]` means collapsed; `[-]` means expanded. Click any of the control's three
characters, or reach it with **Tab** and press **Enter**. Enter/click on the tag,
title, surrounding padding, or wrapped title lines does not toggle expansion.
The separate `toggle_tool_call` action (`za` by default) works anywhere in the
tool entry: its header, wrapped title, body, and expanded details, including a
focused stdout/stderr pane. It folds the owning call without activating links or
buttons under the cursor; outside tool entries it does nothing. Status colors
are retained on the control and header.

The header's bracketed tag is normally the ACP **kind** (`[edit]`, `[execute]`,
…), but a call that went through weave's **own** clankbox tool suite is tagged
`[w:<tool>]` instead — `[w:edit]`, `[w:grep]`, `[w:task_start]` — so weave's
tools read apart from the agent's builtins at a glance. ACP has no standard
tool-name field, so Weave normalizes provider-specific MCP identities:

- Codex: `rawInput = { server, tool, arguments }`.
- Kiro: `rawInput = { tool_id = "server::tool", arguments = { ... } }`,
  or an exact `@server/tool` title.
- Claude and Codex endpoint titles: `mcp__server__tool` and `mcp.server.tool`.

Recognized envelopes become the tool's own arguments in `block.input`, with
the identity retained as `block.mcp = { server, tool }`. This lets the same
headers, edit diffs, and other argument-based renderers work across providers.
Kiro's `_meta` is preserved as `block.meta`, but server metadata alone does
not establish MCP identity. Structured envelopes take precedence over titles,
including in ACP permission routing; an explicitly named foreign server cannot
be treated as brokered merely because its title mentions clankbox.

When no identity is available, the gate records arguments against the tool name
in `weave.tool_ident`, and the header looks the block up by the same key.
A reported MCP identity gets a `w:` tag only for a registered Weave tool on
clankbox; foreign and unknown tools keep their own server/tool tags.

The header **title** beside the tag follows the same recognition. Weave's tools
arrive over MCP, so their agent-supplied title is only the bare endpoint name
(`mcp__clankbox__weave_read`). That says nothing the `[w:read]` tag does not,
so the header shows the call's meaningful argument instead: the file path for
`weave_read`/`weave_write`/`weave_edit`/`weave_glob`, the pattern for
`weave_grep`, the command for `weave_task_start`, the URL for
`weave_web_fetch`, the task id for the other `weave_task_*` tools, and the
file/buffer/root for diagnostics and file-targeted LSP queries, the query for
workspace symbols, and child/run identity for subagent operations.
Everything else keeps its normal title (the agent's title, else the file path,
else an id label).

Those titles are routinely wider than the panel, so the header **wraps** rather
than clipping at the edge, and so do the expanded raw input/output and content
lines (character wrap, which keeps a dump's indentation intact). For the whole
call at once — every field, uncapped — press `K` over it: the peek float shows
the block weave received as indented JSON. That works over an overridden
rendering too, since the key rides on the entry rather than on what drew it.

Register an override with a **match predicate** and a `render` component:

```lua
local ToolCall = require("weave.view.tool_call")

ToolCall.register({
  name = "my.plugin:tests",           -- unique; re-registering replaces
  priority = 10,                      -- optional, default 0
  match = function(block)
    return block.input ~= nil and block.input.command == "make test"
  end,
  render = function(_, props)
    -- swap ONE part, keep the rest of the entry
    return {
      comp = ToolCall.Entry,
      props = vim.tbl_extend("force", props, { render_body = MyTestResults }),
    }
  end,
})
```

To own the **entire** entry, header included, simply don't delegate to
`ToolCall.Entry` — return whatever component tree you like. There is no flag
for this; it falls out of `render` being an ordinary fibrous component. Being
a real component is also what lets a renderer hold `use_state` and
`use_effect`, which is how the builtin task renderer streams live output.

`render` and every subrenderer receive the same props: `block` (the normalized
tool call), `store`, `expanded`, `awaiting`, `show_diff`.

The same registry is reachable from `setup` for config-file use, though
plugins should call `register` directly since it works at any time:

```lua
require("weave").setup({ tool_renderers = { spec, ... } })
```

**Matching is a predicate, not a name.** ACP tool calls carry no tool name —
the wire fields are `toolCallId`, `title`, `kind`, `status`, `content`,
`locations`, `rawInput`, `rawOutput`. `kind` is a coarse enum shared by every
tool of that shape and `title` is agent-authored prose that providers word
differently, so neither is a stable key. Matchers get the whole block and
duck-type it, usually on the normalized `block.input` shape. When available,
`block.mcp` provides the provider-reported server/tool identity. ACP's `_meta`
extension slot is carried through as `block.meta`.

**Precedence is priority-first, highest wins, ties broken by most recently
registered.** Priority exists because registration order is decided by plugin
load order, which nobody controls: without it two plugins that both match
`kind == "execute"` would silently fight, and the winner could change between
restarts. Weave's own renderers register at the default `0`, so a plugin at
`10` reliably outranks them and one at `-10` reliably yields.

No match — or a matcher that throws — falls through to the builtin rendering
silently. A renderer that throws is contained to its own entry: the rest of
the conversation keeps drawing and that entry shows the error.

The diagnostics renderer (`weave.view.renderers.diagnostics`) is installed
automatically by `setup`, at the default priority `0`. It only matches
Weave's own `weave_diagnostics` calls, using their MCP identity or the
argument-correlation fallback.

- Collapsed calls show severity counts and up to three diagnostics, most severe
  first, with a persistent **cached snapshot / coverage incomplete** notice.
- Expansion replaces raw input/output with file-grouped diagnostics, source and
  code, each observed server's initialization and report states, and wait timings.
  Ready, initializing, no report, stale, unversioned, and current-version reports
  remain distinct. Empty results are never presented as a clean file.
- Counts describe the returned page, not an entire workspace when paginated or
  filtered. Expansion displays at most 100 returned diagnostics and 32 servers,
  with explicit omission notices. Diagnostic text previews are bounded too.
- Activate a severity/location control such as `W 12:4` to open that location in
  an ordinary editor window. Rendering never opens files, reruns tools, or reads
  the live diagnostic cache. Missing historical targets are not recreated.
- `K` remains the uncapped raw inspection of the original block, including all
  inputs, outputs, provider metadata, and omitted result entries. Unsupported or
  oversized result payloads show a short notice directing you there.

The renderer accepts structured results, MCP JSON text, and ACP content-body
results (including Kiro). JSON decoding is cached per result and bounded to
8 MiB. Historical calls display their recorded snapshot, even if current editor
diagnostics or file contents have changed. Custom renderers can override this
one through the normal registry. Other built-in formatted views are described
below.

The following renderers are also installed automatically by `setup`, at
priority `0`. Expansion is a formatted detail view, not a duplicate argument
or result dump. `K` always inspects the original recorded block.

| Tools | Collapsed | Expanded |
| --- | --- | --- |
| Edit/write and native ACP diffs | Up to 60 diff rows | All diff hunks, with unchanged context folded |
| `weave_read` | Header only | The complete returned page, syntax highlighted with logical-line gutters |
| `weave_glob` / `weave_grep` | Header only | File-grouped matches/context or navigable file/count lists |
| `weave_task_start/status/wait/kill` | Single-line header with an ellipsis when truncated | Full highlighted command above cwd/status, separate scrollable stdout/stderr panes, Stop and Open full output controls |
| `weave_task_list` | Header only | Returned task summaries and full-output links |
| LSP symbols/definition/references | Header only | Container/file-grouped locations, symbol details, and each server's state |
| `weave_hover` | Header only | Markdown documentation, with plaintext kept literal |
| `weave_subagent_*` | Header only | Returned assistant output, pagination/error/timeout details, and Open session when the child still exists |

The newer read/search/task/LSP/subagent views draw no body while collapsed,
including waiting/error notices and stdout/stderr. Edit/write diff previews and
the diagnostics summary retain their existing collapsed views. Task headers stay
on one row at the current transcript width, with an ellipsis if truncated.
Expansion shows the complete command first, in a distinct shell code block using
the Bash Tree-sitter parser when available, with a literal-text fallback.
Commands wrap without dropping indentation or changing their contents.

Read snippets wrap without changing their logical line numbers.
Search expansion shows at most 300 returned entries, LSP navigation
300, and subagent/task lists 100, with explicit omission notices. Search/tool
truncation, filters, page offsets, unresolved symbol locations, and partial LSP
responses remain visible. Numbered grep matches/context are clickable; request
`-n = true` for these locations. Unnumbered or ambiguous historical text is
shown without fabricated coordinates. Location activation is explicit; rendering
does not load files, query LSPs, or navigate. Missing historical files are not
recreated. Native execute calls get formatted recorded output and shell commands,
but never a guessed association with a Weave-managed process.

Successful `weave_write` and `weave_edit` operations capture the actual live
buffer or disk content before changing it, including scratch buffers, relative
paths, unsaved edits, and every occurrence of a replace-all edit. A short
`[weave change: ...]` receipt appended to their result identifies the exact
operation, even for identical repeated writes. Before/after source stays
editor-side, retained with its owning conversation rather than in a global
32-entry history. Reset/restore clears those captures; they are not persisted
across editor restarts. Writes to confirmed new files also record a creation
marker, allowing a creation diff after the capture is lost. Other writes with
missing history show their content, explicitly labeled as not a before/after
diff, rather than inventing an empty original file. Pending or failed writes
show requested content only. Legacy edits can show their requested fragment,
explicitly labeled as such, including failed/pending operations.
The `show_diffs` preference hides both collapsed and expanded change previews.

Managed task responses retain their readable text and also return MCP
`structuredContent` with explicit command, status, stdout, and stderr fields.
They include an editor-qualified `[weave task: ...]` reference. Live previews
require that reference, the reported task ID, and an
owning conversation or descendant task. The renderer never joins by command:
two identical commands, unrelated sessions, revoked contexts, or restored IDs
must not cross-associate. Only expanded calls subscribe to live task output.
While no ID has been reported, the expanded view explicitly waits; a blocking
start can therefore show no live output until its response arrives.
Expanded managed tasks show separate **stdout** and **stderr** panes with rounded
borders and a subtly darker background derived from the current theme. Empty
streams stay hidden. Each pane grows up to 10 content rows, scrolls independently,
and exposes all editor-retained stream history, not just the last 40 lines.
Click or press Enter over a pane to focus it; normal scrolling and page motions
stay inside it. Escape or standard window navigation returns to the transcript.
The configured raw-inspection key (`K` by default) works inside the panes too.
Each pane follows new output only while its view is at the bottom. Scrolling up
pauses following for that stream, including mouse-wheel scrolling without focus.
Return to the bottom to resume. Appends preserve a paused view and never steal
focus. Collapsing the call destroys its stream buffers; reopening reconstructs
them from retained output. These are read-only text logs, not terminal emulators;
ANSI CSI escapes are removed and stdout/stderr are not interleaved.

The `WeaveTaskOutput` highlight controls the pane background/foreground and
`WeaveTaskOutputBorder` its border. Explicit user highlights take precedence;
transparent themes without a background remain transparent. Theme changes update
the derived background. Recorded results use separate panes without requiring
a live task association: explicit stdout/stderr fields take precedence, and
standard text-only task reports are split at their stream headings. Ambiguous
reports, including duplicate headings in output, remain intact in a
**recorded result** pane rather than guessing stream boundaries. Historical
output never establishes an association with a live process.

Open full output bypasses the ordinary task popup's 200-line-per-stream tail
cap and provides all retained stdout/stderr in a scrollable view.

Read/search/LSP/subagent views show recorded results, not implicit live
requeries or another Session's transcript. Server readiness never establishes
complete indexing, and an empty LSP response is not proof of complete analysis.
Unsupported, oversized, malformed, or failed responses show an explicit notice
with `K` available for the original data. Custom renderer priorities and the
default raw rendering for unsupported tools remain unchanged.

### Permission presets

`permissions` seeds the engine at `setup` time:

```lua
require("weave").setup({
  permissions = {
    preset = "ask",              -- active at startup (unset = yolo, or unsandboxed_ask with the sandbox off)
                                 -- a pinned preset must suit the configured mode, or setup errors
    presets = {                  -- the "setup" preset source
      {
        name = "docs-only",
        label = "Docs only",
        -- for_mode = "on",      -- optional: restrict to one sandbox mode (unset = both)
        rules = {
          { tool = "weave:write", resource = "*.md", decision = "allow" },
          { tool = "weave:write", decision = "deny", message = "only markdown is editable here" },
          { tool = "acp:*", decision = "ask" },
          { tool = "*", decision = "allow" },
        },
      },
    },
  },
})
```

A rule may also carry `message = "..."`, said to the agent when that rule
refuses a client-side tool call (the refusal text is a deny's only channel
back, so it can redirect rather than merely block) and shown to you when it
refuses an ACP request, where the protocol carries no text.

Rules are evaluated in order, first match wins; no match resolves `ask`.
Globs are whole-string, `*` matching any run (across `/`, so `"/etc/*"`
covers the subtree and `"git *"` is a command prefix) and `?` one character.
Action names are namespaced: `acp:<kind>` (an ACP permission request — kind
`edit`, `execute`, `read`, …, resource = first location path or the command
line), `weave:<tool>` (the tool suite above — resource = absolute path,
buffer ref, or command line), `mcp:<tool>` (any OTHER tool reachable over the
shared clankbox host — its own built-ins like `exec_lua`, plus other plugins'
registrations — gated through clankbox's middleware chain, with no resource,
since a foreign tool's arguments have no schema weave can read one out of),
and `<plugin>:<tool>` for a plugin that resolves its own clankbox tools
through `require("weave.permissions").resolve`.

The `mcp:*` rules are what keep the sandbox meaningful: `exec_lua` runs
arbitrary Lua in the **unsandboxed** editor, so left ungated it can read the
project the sandbox masked. The sandboxed Ask, Read-only, and Edit presets therefore `ask` on
`mcp:*`; Auto and YOLO allow these calls. Set `mcp:*` to `deny` in a custom
preset if you would rather they not be offered at all.
Presets from `setup` shadow builtins by name; presets saved in the
configuration window (runtime) shadow both, reversibly.

A preset may also carry a `sandbox` section — whether TOOL subprocesses
are wrapped and, when they are, the kernel hull they run under. It is
deliberately **orthogonal** to the rules:

```lua
{
  name = "audit",
  rules = { ... },                       -- the fine-grained gate (globs, per call, can ask)
  sandbox = {                            -- tool-process confinement
    enabled = true,                      -- default; false runs tool subprocesses unwrapped
    binds = { { path = "${project}" },   -- mode defaults to "rw"
              { path = "/data", mode = "ro" } },
    network = false,                     -- default: tool sandboxes get no network
    tools = {                            -- per-tool overrides (exact tool names, no globs)
      ["weave:task_start"] = { network = true },
      ["weave:grep"] = { enabled = false },
    },
  },
}
```

Rules speak globs, binds speak directories; neither is derived from the
other. A preset without a section means enabled/project-rw/no-network, but the
sandboxed builtins spell that out rather than leaning on it, so `[edit]` on
one hands you a working template. `enabled = false` bypasses only tool
subprocess wrapping; it does not alter or restart the agent sandbox. Explicit
binds REPLACE the default (a preset binding only `/data` really does exclude
the project). The `for_mode` tag and the whole `sandbox` section survive a
round trip through
the config window's editor — what you save is what you wrote.
When the tool sandbox is enabled, the one confusing combination — a non-deny
rule whose resource no bind can reach (the gate says yes, the tool then dies
at the kernel wall) — is flagged with a warning when the preset is saved or
loaded. There is no bind-reachability warning for an unwrapped tool.

`sandbox.tools` is the escape hatch for one tool needing something the rest
should not have: `enabled`, `binds`, and `network` replace their global
counterparts when present and inherit them when absent (above, tasks get the
network while their binds stay the preset's, and grep runs unwrapped). A
global `enabled = false` can likewise be overridden with `enabled = true`
for one tool. The builtin scoped presets use overrides for one tool —
`weave:web_fetch` runs with `network = true, binds = {}`, since fetching is
the one job that needs the network and no filesystem at all, and nobody should
have to grant the whole session network access to read a doc page. Session
**elevation grants**, which `weave_request_access` writes when you approve it,
apply across tools within that Session only: path and network grants widen every tool's hull,
overridden ones included, since granting access answers "may we reach this at
all". An agent may also request `tool_sandbox = false`; approval makes every
subsequent tool subprocess run unwrapped for that managed Session, is shown and
revocable in the permissions window, and still leaves the agent sandbox
unchanged. The `sandbox` section is orthogonal to the sandbox MODE in a second
sense too: with the mode off, nothing is wrapped at all and the section is
inert; the rules still gate every call.

### Attachments

`:Weave attach <file>` (or `require("weave").attach(path)`) hands a file — an
image, usually — to the **next** prompt. It shows up above the prompt box with
a `✕` to drop it, rides that one message, and is echoed on the sent entry so
the transcript records what went over.

The interesting part is where the file goes. Weave **copies** it into a staging
directory outside `$HOME` and binds that directory **read-only** into the agent
sandbox, so the `file://` URI in the prompt is a path the agent can actually
open. Copying rather than binding the original is deliberate: your file may
live anywhere, and binding arbitrary user paths into the sandbox would be a far
larger grant than "look at this picture". The agent sees exactly what you
attached.

Each attachment contributes up to two content blocks: an `image`/`audio` block
with the bytes when the provider's `promptCapabilities` say it takes them, and
a `resource_link` to the staged path always — the second is what makes a model
that prefers to *read the file itself* work at all under the sandbox. The
sandboxed presets allow exactly that read (`${attachments}` in a resource
glob), while the agent's builtin read stays denied everywhere else.

Staged copies are deleted when the editor exits.

### Sandbox

`sandbox` (design doc: `design-agent-sandbox-v2.md` in the superproject) has
two modes, and **on is the default**. **Off** is the old unsandboxed
behavior. **On** runs the agent process inside the one invariant maximal
sandbox — there is nothing to configure on it, because the agent process is
not a policy surface; all capability lives at the tool layer:

- The **agent process** sees: its own state/auth dirs, the network (the
  model API is non-negotiable), the scoped clankbox broker socket, and nothing
  else. The project directory is unreachable. Under bubblewrap it is an
  **empty read-only tmpfs**, so its builtin write tools fail loudly (EROFS)
  instead of writing into a void. The weave `weave_*` endpoints are the only
  paths that persist. `$NVIM` (nvim's raw RPC socket, where `nvim_exec_lua`
  would be a full escape) never enters the sandbox; the broker socket speaks
  scoped MCP and nothing else.
- **Tool invocations** (tasks, searches) are resolved from the active preset's
  `sandbox` section on EVERY spawn. They are sandboxed by default with only
  the listed binds and no network; `enabled = false` globally or for that
  exact tool returns its command unwrapped. A preset switch or an approved
  session elevation applies to the very next task — no agent restart.
- **Agentside permission requests are denied** by the sandboxed presets
  (`acp:* deny`), not auto-approved: the tools they gate cannot reach the
  real project anyway, and a denial on the first attempt redirects the
  agent to the `weave_*` tools, which is where the effects actually happen.
  Weave says why once in the transcript — ACP's permission response has no
  text channel to say it to the agent.
- **The agent is told once, up front.** The first prompt of a mode-on
  conversation carries a short steering note explaining that the visible
  working directory is an empty stand-in and the weave tools are the way
  out. This is not politeness: under bubblewrap builtin *writes* fail loudly
  (EROFS), but builtin *reads* succeed against the emptiness, so an unsteered
  agent will report the project as empty and mean it.

Mode **off** disables the sandbox entirely — the agent process and every
tool invocation run unwrapped. The permission engine still gates every
call; what mode off removes is kernel enforcement, not policy. Where no
backend is available, mode on degrades to off with a one-time warning, and
the active preset degrades with it (to its `unsandboxed_*` counterpart) so
the policy never vouches for confinement that isn't there.

```lua
require("weave").setup({
  sandbox = {
    mode = "on",                     -- "on" (default) | "off"
    state_paths = { "~/.myagent" },  -- extra rw binds on top of shipped per-provider defaults
    ro_paths = {},                   -- extra ro binds
    env_allowlist = nil,             -- nil = inherit the full environment (default)
  },
  acp_providers = {
    ["codex-acp"] = { sandbox = { mode = "off" } },  -- per-provider override
  },
})
```

Known providers ship rw grants for their state/auth dirs (`~/.claude` +
`~/.claude.json`, `~/.gemini`, `~/.codex`, …) plus the XDG dirs matching
the binary name; anything else goes in `state_paths` (all binds tolerate
missing paths). The per-provider `sandbox` table overrides scalars (`mode`,
`env_allowlist`) and **adds** its `state_paths`/`ro_paths` to the global
ones. `kiro-acp` ships `mode = "off"`: Kiro self-sandboxes via aim-sandbox,
and nesting user namespaces inside it is expected to fail.

#### Backends

Weave builds the hull — what the process may see and reach — and hands it to
whichever backend the machine has, first match winning:

| | Linux | macOS | elsewhere |
|---|---|---|---|
| backend | `bwrap` on `PATH` | `sandbox-exec` (ships with the OS) | none |
| mechanism | mount namespace | Seatbelt syscall filter (SBPL) | — |
| confines | files **and** network | **writes** and network — **reads are not confined** | — |
| mode `on` | enforced | partially enforced (below) | degrades to `off` |

> **On macOS, mode `on` does not stop the agent reading anything.** It stops it
> *writing* outside its grants, and stops its tools reaching the network. It
> can read the project, `$HOME`, and the rest of the disk. The permissions
> window says so beside the mode rather than reporting a bare `on`.

That is a limitation of the mechanism, not a shortcut. Seatbelt has no mount
namespace, so a subtree cannot be swapped for an empty one — it can only be
denied — and denying reads on the agent's **cwd**, or any ancestor of it, stops
the process from starting at all: `getcwd` walks that path to the root, and node
dies in bootstrap with `EPERM ... uv_cwd`. Two narrower attempts (denying
`file-read*`, then only `file-read-data`) both died the same way on a real
kernel. Read confinement here would mean enumerating and re-allowing every
ancestor of the cwd, and getting that subtly wrong fails *quietly* — in the
direction where weave claims a confinement it is not delivering. An honest
"writes and network" beats a read rule nobody can verify.

The permission engine is unaffected and still gates every call, so the
`read_only` preset still refuses writes on both platforms. What macOS loses is
the kernel backstop underneath the reads.

Two smaller differences:

- **`/tmp` is the host's**, not a private one, so scratch space is shared.
- **No pid/ipc/uts isolation and mach lookups stay open**, and a denied write
  is `EPERM` where bubblewrap gives `EROFS`.

Anywhere else mode `on` degrades to `off` with a one-time warning — nothing
breaks; the permission rules still apply, only kernel enforcement and
tool-forcing are lost. The degradation is applied when the mode is
*resolved*, so everything downstream (the permissions window, the sidebar,
which presets are offered) reports `off` too, rather than vouching for a
confinement that is not there.

#### Choosing the mode

The sandbox argv is built once, at spawn, so the mode cannot change on a
running agent — the on/off toggle is the ONE remaining restart in the
design. Two places to choose:

- **+ new session** asks after the provider. Nothing has spawned yet, so
  this choice is free.
- The permissions window's **Sandbox** row shows the running agent's mode
  as session state, with a restart button beside it. This is the only path
  that *reduces* confinement, and it always confirms first — the text
  depends on the direction and on whether the provider supports
  `session/load` (without it, restarting loses the conversation, and the
  prompt says so).

Agent processes are pooled per **(provider, mode)** pair, not per provider:
sessions at the same mode share one process (which is what ACP intends),
and asking for the other mode spawns a second one rather than silently
joining the first at a confinement you did not ask for. A process is
stopped once no session is left using it.

One caveat worth knowing before it looks like a bug: a session restored
into a different mode comes back without knowledge of any tasks that were
running, and may carry history referencing paths it can no longer reach.

Whether an agent **recovers** into the weave MCP tools is provider- and
model-dependent. Weave gives it two pushes — the steering note on the first
prompt and the `acp:*` denials thereafter — and with opencode that is
enough. It is still not something this plugin can guarantee: try mode `on`
with your provider on a scratch project before relying on it.

---

## Lua API

The public surface is three layers: the `require("weave")` module, the
**Session** object it hands out, and the session's **store** (a read-only
snapshot you can subscribe to), plus `require("weave.feedback")` for inline
code feedback. Everything else under `lua/weave/` — the view components, the
ACP plumbing, the registry — is internal.

### The module

```lua
local weave = require("weave")

weave.setup(opts)      -- merge config, register :Weave (call once)

weave.toggle(opts)     -- open/close the current tab's panel
weave.open(opts)       -- open (or focus the prompt if already open)
weave.close()          -- close the panel; the session keeps running
weave.is_open()        -- boolean: does the current tab have a panel?

weave.new_session(opts) -- create + start a managed Session; returns it
weave.open_session(key) -- select/open an existing registry session key; false if closed/unknown
weave.sessions(opts)   -- open the session modal; returns its handle
weave.get_session()    -- the current tab's selected Session (or nil)
weave.stop()           -- close every session (and all their panels)

weave.attach(path)     -- attach a file to the next prompt (asks if omitted)
weave.flush()          -- send pending edits AND comments now, as one turn

weave.dismiss_annotation()   -- drop the agent's annotation under the cursor
weave.dismiss_annotations()  -- drop them all ({ buffer = true } for this file only)
```

`new_session(opts)` always creates a new managed Session, even if another is
selected. It accepts `provider` (default: the parent's provider for a child,
otherwise the configured provider),
`config_defaults`, `permissions = { preset?, rules?, sandbox? }`, optional
`parent` (a managed Session object), `agent_sandbox_mode = "on" | "off"`,
`restore` (a saved ACP session ID), and `open`
(default `false`). With `open = true`, it selects the new session for the
current tab and opens its panel, or rebinds an existing panel at the same
geometry. By default it does neither: existing selections, panels, and focus
stay untouched. The session appears in the sessions list either way.

```lua
local session = require("weave").new_session({
  provider = "kiro-acp",
  config_defaults = {
    ["model-option-id"] = "preferred-model-value-id", -- provider-specific IDs
  },
  open = true, -- omit for a background session
})
```

Startup is asynchronous: the returned Session may not be ready yet. Check
`session:is_ready()` before submitting prompts. Readiness means the ACP
session exists; automatic config defaults can still be reconciling. Closing
its panel leaves it running; the sessions modal can select or close it, and
`weave.stop()` shuts down all managed sessions.

`open`/`toggle` accept
`{ provider?, config_defaults?, permissions?, agent_sandbox_mode?, width?, sidebar_width?, prompt_height? }`.
The provider, config, permissions and agent-sandbox mode apply only when they create a session, not
when focusing or reopening an existing one. The other options size the panel.
`sessions({ config_defaults = ... })` passes defaults to its new/load-saved
flows, including explicit application of defaults after restore as described
under [Provider session defaults](#provider-session-defaults).

### The Session

`weave.get_session()` returns the current tab's Session — everything the
panel's keys do is a method on it, so all of it can be scripted:

```lua
local session = require("weave").get_session()

session:submit(text)             -- send (queued while a turn is running)
session:steer(text)              -- steer after reported tool calls finish
session:interrupt_and_send(text) -- interrupt without waiting for tool calls
session:cancel()                 -- cancel the turn and steers; keep ordinary queued prompts
session:respond_permission(n)    -- answer the pending permission, option n
session:cycle_permission_mode()  -- next preset for this Session
session:permissions()            -- this Session's policy engine and snapshot()

session:config_kinds()           -- what the agent lets you change: a list of
                                 -- { id, key, category?, label, description?, current,
                                 --   available = { { id, label, description? }, ... } }
session:config_snapshot()        -- detached config/default/intent snapshot (or nil before start)
session:set_config(key, id, cb)  -- apply one (e.g. "model", "claude-…"); cb(ok)

session:new_conversation()       -- same as the /new slash command
session:restore(session_id)      -- restore a saved conversation in place

session:is_ready()               -- agent connected + ACP session created?
session:get_store()              -- the state snapshot + subscription (below)

session:send_system(opts)        -- send something that is not the user's words
session:send_batch(msgs)         -- several messages as ONE turn (what weave.flush
                                 -- uses to put edits and comments together)
```

`session:config_snapshot()` returns the same detached `config` object described
under [Session introspection](#session-introspection), without callbacks or live
references. Reading or modifying the returned table does not change the session.

### The store

The store is the single source of truth the whole view renders from. Read it,
subscribe to it — but treat snapshots as **read-only** (they are immutable;
all mutation goes through Session methods):

```lua
local store = session:get_store()

store.state                -- the current snapshot
local unsub = store:subscribe(function(state)
  -- called synchronously after every mutation
end)
```

The snapshot's main fields: `entries` (the transcript timeline), `tool_calls`
(by id), `status` (`"idle" | "busy" | …`), `plan` (the task list), `queued` +
`history` (prompt queue and sent prompts), `permission` (the pending request's
head), `usage` (context tokens or percentage, plus provider breakdown), `meta`
(session title / provider / agent / model / mode / session id), `commands`
(advertised slash commands). The permission preset is
NOT store state: it lives in `session:permissions()` (`active()`,
`set_active(name)`, `cycle()`, `resolve(action)`, `snapshot()`, `subscribe(fn)`).
The module `require("weave.permissions")` supplies startup defaults, not an
implicit policy for the currently selected session. Snapshots
are reference-stable: a field's table is reassigned only when it changed, so
`old.entries ~= new.entries` is a cheap "did content change" test.

### Inline code feedback

```lua
local feedback = require("weave.feedback")

feedback.comment_line(opts)       -- comment the cursor line, open the editor
                                  --   (on an annotated line: reply to the note)
feedback.comment_selection(opts)  -- comment the visual selection, open the editor
feedback.edit_comment(opts)       -- reopen the comment under the cursor
feedback.add(opts)                -- attach a comment with NO editor (for plugins)
feedback.goto_comment(id)         -- jump to a comment's code; false if it is gone

feedback.send(opts)               -- format the draft and hand it to a sink
feedback.pending_message(session) -- this destination's comments as a queued turn message
feedback.discard({ session = s })  -- drop file comments and this conversation's comments
feedback.discard()                -- drop all comments and their highlights
feedback.draft()                  -- the open item, or nil
feedback.subscribe(fn)            -- called on every draft change; returns unsubscribe

feedback.register_sink(spec)      -- add a send target
```

`add` takes `{ bufnr, range = { lnum, end_lnum, col?, end_col? }, body?, source? }`
and returns the comment (or `nil, err`). `comment_line` / `comment_selection` /
`edit_comment` accept `{ source?, open? }`, where `open(id)` replaces the editor
float — useful in tests. `send` accepts `{ sink? }`, defaulting to `"weave"`.
See [Inline code feedback](#inline-code-feedback) above for the full picture.

### Settings, edit sync and annotations

```lua
local settings = require("weave.settings")

settings.global()                  -- the editor-global store
settings.for_session(session)      -- a session's store (created on first ask)
-- a store: :get(key), :set(key, value), :toggle(key), :subscribe(fn)
settings.for_session(s):set("auto_send_edits", true)
settings.apply_preset(preset, { session = ..., view = ..., global = ... })

local sync = require("weave.edit_sync")
sync.flush_now(session)      -- send pending EDITS now, interrupting (weave.flush
                             -- is the one to bind: it takes the comments too)
sync.pending(session)        -- does this conversation have unseen edits?
sync.pending_message(session)-- that window as a turn message, or nil

require("weave.view.settings_window").open()  -- the full settings window
```

```lua
local annotations = require("weave.annotations")

annotations.add(opts)              -- { path|bufnr, lnum, end_lnum?, message, position?, expect? }
annotations.list(filter)           -- every outstanding one, resolved to where it sits now
annotations.get(id)
annotations.update(id, opts)       -- { message?, position? }
annotations.dismiss(id)
annotations.at_cursor(bufnr, lnum) -- the one under a position, or nil
annotations.dismiss_at(bufnr, lnum)
annotations.clear(filter)          -- { path? }
annotations.subscribe(fn)          -- called on every change; returns unsubscribe
```

`add` returns the annotation, or `nil, err` — notably when the code it points
at is gone, which is a refusal rather than a guess. See [Tutor
mode](#tutor-mode) for the whole picture.

### Commands

| Command | Action |
| --- | --- |
| `:Weave` | Toggle the panel |
| `:Weave sessions` | Open the session modal |
| `:Weave review` | Open or revisit the workspace diff tab |
| `:Weave checkpoint` | Compare subsequent changes against the current workspace |
| `:Weave attach <file>` | Attach a file to the next prompt |
| `:Weave flush` | Send pending edits and comments now, as one turn |

---

## Project layout

    lua/weave/acp/       ACP protocol: transport (stdio JSON-RPC), client,
                           payload builders, typed protocol surface, one agent
                           process per provider (sessions multiplex over it)
    lua/weave/utils/     logger, fs helpers, list helpers (carried over)
    lua/weave/config*    config: providers + mcp servers + keys + debug flag
    lua/weave/keys.lua   the named-action keybinding surface (Config.keys →
                           buffer maps / fibrous on_key), see Keybinds above
    lua/weave/
      session_store.lua    plain-Lua state snapshots + subscribers (the SSOT)
      acp_bridge.lua       ACP callbacks → store mutations (+ permission
                             resolution through the engine)
      permissions.lua      the client-side permission engine: rules, presets
                             (builtin/setup/runtime), the active preset
      sandbox.lua          hull POLICY: the invariant agent sandbox (mode
                             on/off) and per-invocation tool hulls
      sandbox/             hull MECHANISM: bwrap.lua (Linux), seatbelt.lua
                             (macOS SBPL); first available one wins
      session.lua          one conversation: client, turns, queue/steer/cancel
      registry.lua         active sessions (editor-global) + per-tab selection
      task_store.lua       managed shell tasks (the task_* tool lifecycle)
      feedback.lua         inline code feedback: the PUBLIC API users bind
      feedback_store.lua   the one open draft — comments from every source
      feedback_anchors.lua extmark anchoring + highlight, parameterized over
                             namespace: the SAME layer serves the user's
                             comments and the agent's annotations
      feedback_format.lua  draft → the message the agent reads
      feedback_sinks.lua   where a sent draft goes (registry + the weave sink)
      annotations.lua      the agent's notes ON the user's code (tutor mode's
                             output channel): anchor + virt_lines in one mark
      revision.lua         a user edit as before/after CONTENT per file; merge
                             is what makes squashing a burst exact
      revision_log.lua     collection: bursts, per-session cursors, and the
                             attribution that keeps the agent's writes out
      settings.lua         the runtime-settings registry + scoped stores
                             (view/session/global) + presets
      edit_sync.lua        user edits reaching a conversation: auto-send
                             debounce, the shared seen-cursor, gate questions
      briefs.lua           agent briefs: announce on change, re-announce to
                             every fresh conversation
      prompts.lua          the agent-facing prose, loaded from prompts/*.md
                             (config override → user file → shipped file)
      view/float.lua       the chrome every popup shares: the close key, and
                             dismissal when focus leaves the float (its own
                             subwindow controls not counting as leaving)
      init.lua             setup() + :Weave, panels per tabpage, flush()
    prompts/             what weave says to AGENTS, as editable markdown:
                           briefs/ (tutor, normal), edits.md, sandbox_
                           steering.md — read at send time, no restart
    lua/weave/tools/     the MCP tool suite hosted by clankbox: fs
                           (weave_read/weave_write/weave_edit, buffer-aware),
                           search (weave_glob/weave_grep over ripgrep,
                           buffer-aware), lsp (cached diagnostics, symbols,
                           definitions/references/hover from attached servers),
                           tasks (weave_task_* lifecycle),
                           weave_annotate (feedback on the user's code), gate
                           (the permission wrap over every def), user_edits
                           (the edit gate + weave_check_user_edits)
    lua/weave/view/      fibrous components: transcript, sidebar, prompt,
                           panel (one docked pane, one mount; the transcript
                           is a fibrous ui.container), session_modal,
                           session_details (metadata + config dropdowns),
                           permissions_window (preset config + Lua editing),
                           settings_window (every runtime setting + presets),
                           terminal_tasks (running tasks, live task views),
                           feedback (Pending-flush section + comment editor),
                           tool_call (tool-call rendering + the override
                             registry), renderers/ (builtin overrides),
                           wave (thinking indicator), prefs, theme, use_store

## Development

Against the working tree (fibrous from the sibling checkout, or set
`FIBROUS_PATH`):

    make test        # the suite
    make test-file FILE=tests/acp/load_spec.lua
    make bench       # benchmarks (BENCH_N=… sizes the workload)
    make demo        # the UI in a clean interactive nvim, against a scripted
                     # agent — streaming, tool calls, permissions (:qa quits)
    make demo-constrained  # same, through a pty throttled to DEMO_BPS
                           # bytes/sec (default 9600): draw cost as felt lag

Against the flake's snapshot of the source (staged/committed files, fibrous
from the PINNED input — `nix flake update fibrous` to bump it):

    nix run .#test   # also: nix flake check
    nix run .#bench
    nix run .#demo   # also the default: nix run .
    nix run .#demo-constrained -- 2400   # the demo over a simulated slow link

`nix develop` gives a shell with neovim, make, lua-language-server, and stylua.

## Attribution

`lua/weave/acp/` and `lua/weave/utils/` are carried over (namespace-
renamed) from [agentic.nvim](https://github.com/carlos-algms/agentic.nvim)
by Carlos Gomes, MIT-licensed — see `LICENSE-agentic.txt`.
