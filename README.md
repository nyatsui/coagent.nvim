# coagent.nvim

[![test](https://github.com/nyatsui/coagent.nvim/actions/workflows/test.yml/badge.svg)](https://github.com/nyatsui/coagent.nvim/actions/workflows/test.yml)

English | [日本語](README_ja.md)

**Co**pilot + **agent**: an **autonomous coding & R&D orchestration agent for terminal Neovim**, powered by **GitHub Copilot** (via CopilotChat.nvim) with pluggable official **Codex** and **Antigravity** execution runtimes.
Give it a task and it investigates the code, edits files, runs tests / builds / linters, analyzes failures,
fixes them again and reports the deterministic verification result. It brings an experience close to VS Code's Copilot Chat
agent mode or Claude Code into Neovim — plus long-horizon research ledgers, iterative independent review loops, and Task Graphs.

```
◉ APPROVAL NEEDED · supervised · step 4 · gpt-4.1
❯ You
Fix the failing add() test

● Copilot
I'll find the `add` implementation and its tests.

✓ Search "def add"  1 matches  ▸
✓ Read calc.py  7 lines  ▸

✗ Run sh tests/test_calc.sh  ▸
  2 failed, 5 passed

? Edit calc.py  +1 -1  ▾
    @@ -1,6 +1,6 @@
     def add(a, b):
    -    return a - b
    +    return a + b
  ▶ a approve · A always · d deny · D stop · r hunks · gd diff
```

## Architecture at a Glance

`coagent.nvim` uses a **two-layer architecture**: an **Outer Orchestration Layer** (planning, verification, independent review, ledgers, experiments, safety & budgets) decoupled from pluggable **Inner Execution Runtimes**. You can run everything on **GitHub Copilot alone**, or mix official **Copilot**, **Codex**, and **Antigravity** per role via `:CoagentModel`.

```mermaid
flowchart TB
    subgraph UI["Neovim Terminal UI"]
        Panel["Panel & Timeline (:Coagent)"]
        Settings["Settings Dashboard (:CoagentSettings / /settings)"]
        Picker["Unified Model Picker (:CoagentModel / /model)"]
        ReviewUI["Diff / Hunk Review & Changes (gd / r / gc)"]
    end

    subgraph Outer["Outer Orchestration Layer (coagent.nvim — Runtime-Agnostic)"]
        direction LR
        Pre["Pre-Execution<br/>Prompt Director · Task Director<br/>Task Graph + Git Worktrees"]
        Verify["Verification & Review<br/>Evidence Loop<br/>Final Check (Gate / Critic / Critic Loop)<br/>Supervisor"]
        Memory["Knowledge & Experiments<br/>Project & Research Ledger (/ledger)<br/>Experiment Log (/exp)<br/>Agent Skills · Consolidation"]
        Safety["Safety & Governance<br/>Permissions & OS Sandbox<br/>Budgets · Project Policies<br/>L3 Config Overlay (/config load)"]
    end

    subgraph Inner["Inner Execution Layer (Pluggable Official Runtimes)"]
        direction LR
        Native["Native Runtime (GitHub Copilot)<br/>Full Inner Harness: Lead/Worker,<br/>Advisor, Explorers, Model Routing,<br/>Harness Profiles"]
        Codex["Codex Runtime<br/>Official codex app-server<br/>(JSON-RPC 2.0)"]
        Agy["Antigravity Runtime<br/>Official agy acp / stream-json<br/>(--sandbox)"]
    end

    UI --> Pre
    Pre --> Inner
    Inner --> Verify
    Pre <--> Memory
    Verify <--> Memory
    Safety -. "enforces" .-> Pre
    Safety -. "enforces" .-> Inner
    Safety -. "enforces" .-> Verify
```

### Quick Feature Map — Where to Start

| Goal | Command / Entry Point | What It Does |
|---|---|---|
| Start a coding task | `:Coagent` / `<leader>aa` | Open panel, send prompt with `@file` / `#selection` / `#gitdiff` |
| Inspect & toggle features in one screen | `:CoagentSettings` / `/settings` | Toggle Prompt Director, Final Check, Supervisor, Research, Task Graph, Evidence Loop, etc. |
| Pick Runtime & Model per role | `:CoagentModel [role]` / `/model` | Assign `(runtime, model)` across Copilot, Codex, and Antigravity |
| Plan safely before editing | `/plan <task>` | Read-only investigation → approve / revise / discard plan |
| Independent iterative code review | `/finalcheck critic_loop` | Multi-round Review Ledger + isolated verification until accepted |
| Reproducible experiment configs | `/config load <path.json>` | Load temporary workspace JSON overlay (L3) without touching `settings_file` |
| Long-horizon ML / research workflow | `/research init`, `/research on`, `/exp` | Evidence Ledger, experiment tracking, checkpoint monitoring, bounded loop |
| Multi-step dependent / parallel tasks | `/graph on`, `:CoagentGraph` | Task Director DAG + isolated parallel Git worktrees |
| Check project knowledge & tech debt | `/ledger init`, `/ledger audit` | Cross-session Markdown ledger, Capability Catalog, Verified Consolidation |

## Features

- **Authentication and transport come from CopilotChat.nvim as-is** — no Copilot CLI, no ACP, no extra API keys, no custom OAuth
- **Multi-step autonomous loop** — investigate → edit → verify → fix again, until done, a limit, or you stop it
  (CopilotChat's own auto-continuation runs only once; confirmed by `tests/upstream/existing_loop_spec.lua`)
- **Explicit state machine** — `IDLE / THINKING / STREAMING / EXECUTING_TOOL / WAITING_APPROVAL / WAITING_EXTERNAL / PAUSED / COMPLETED / FAILED / CANCELLED`
- **"The model said it's done" is not "verification passed"** — shows `Verified / Not verified / Last check failed`
  depending on whether a check succeeded after the last edit
- **Safe execution** — approval modes; protection against writes outside the workspace, symlink escapes, `.git` and protected
  files; dangerous-command detection; OS sandbox (macOS `sandbox-exec` / Linux `bwrap`); an opt-in **judge mode** where a
  separate model decides whether a command may run without asking (hard rules first; no sandbox, so GPU jobs work)
- **Never clobbers your work** — detects conflicts with unsaved buffers and disk changes while an approval is pending;
  rollback is relative to the state before the agent touched a file
- **Rich TUI** — timeline, folding, streaming rendering (diff-based, flicker-free), per-hunk review, side-by-side diff,
  command output panel, list of changes
- **Terminal friendly** — works at 80×24, in tmux, with 256 colors / true color, Unicode / ASCII / Nerd Font icons,
  split or float layout, follows resizes
- **Plan first** — `/plan <task>` investigates read-only and ends with a plan (steps, files, verification, risks) that you
  approve, revise or discard before anything changes; approving continues the same conversation (cache friendly).
  `plan.default = true` plans every task
- **Prompt templates** — `/explain` `/codereview` `/fix` `/tests` `/commit` and more (like CopilotChat's predefined prompts),
  plus your own. Explanations and reviews run read-only for that task
- **Agent Skills** — community `SKILL.md` skills (the format of Claude Code and VS Code Copilot) from your own folder and
  the repository's `.github/skills/`, `.claude/skills/`, `.agents/skills/`. Only names and descriptions are always sent;
  the model loads a skill when it needs it (cache friendly). Repository skills are untrusted notes, like `AGENTS.md`
- **Experiment log (ML)** — training / evaluation runs are recorded locally whatever the entry point is called (the
  agent marks them with `experiment = true`; the "How to run" commands of the project ledger and launchers such as
  `torchrun`, `accelerate launch`, `python -m pkg.train` are recognized too) with the command, git HEAD + diff hash,
  duration, exit code and metrics parsed from the output (`val_acc=0.91`, JSON lines, metrics CSV/JSON files). Long
  runs are hands-off and model-monitored: the agent starts them in the background, `wait_process` waits without model
  requests and returns only at checkpoints (every 20 minutes with new metrics, or at once on NaN, divergence, OOM, a
  traceback or a stall) with the metric trends and the best previous run at the same epoch, and the agent decides
  whether the run continues or stops — no fixed time limit. `/exp` shows a table with deltas vs the previous and the best run, `/exp compare` copies a
  Markdown comparison for a web chat, and the agent reads the log with the `experiments` tool. No requests are made
- **Project ledger & Repository Intelligence** — one Markdown record per project (`overview`, `goals`, `status`, `methods`, `capabilities`, `audit`, `decisions`, `findings`, `subtasks`) that coagent keeps across sessions: `/ledger init [--audit]` writes the overview (and optionally audits the repo), `/ledger audit [path]` runs a strictly read-only repository audit that builds `audit.md` and the intent-searchable **Capability Catalog** (`capabilities.md`), `/ledger search <query>` finds capabilities and decisions without external embeddings, `/ledger consolidate [path]` runs a plan-first refactoring workflow obeying your permissions, and `/ledger check [path]` locally checks capability integrity and incremental drift (git or non-git). Your edits are never overwritten without a diff, and `/ledger undo` reverts coagent's last write
- **Customizable Harness profiles (`/harness`)** — switchable `harness.profile = 'standard' | 'compact' | 'minimal'` (default `'standard'`) plus per-block `harness.features` toggles (`prompt_style`, `fs`, `lsp`, `background`, `experiments`, `todo`, `delegate`, `ledger`, `recall`, `skills`, `meter`) and live `/harness +<feature> | -<feature>` session switches. `compact` keeps file/git editing (diff & hunk review), shell, and ledger with a concise prompt while omitting LSP/background/todo/delegate; `minimal` (inspired by Microsoft FreeHand) uses a shell-centric toolset and ~160-word prompt. In `readonly` or `plan` mode, `run_command` is never exposed (safe fallback to minimal read-only tools)
- **Self-managed Context (`context.management`)** — opt-in `'agent'` or `'hybrid'` modes (default `'auto'`) expose a structured `context` tool (`inspect`, `drop_outputs`, `replace`, `compact`, `restore`) operating on an overlay (`session.context_ops`) without mutating immutable `session.messages`. Every edit is atomically validated (protecting system prompt, original task, in-flight tool groups, tool-call pairing, and restore budget) with automatic rollback on invalid edits
- **Loops (`/loop`)** — run a prompt or a slash command again and again: every interval (`/loop 30m check the training
  log`), or self-paced, the agent scheduling each next run (`loop_control`) until the goal is reached. Only when the
  agent is idle, at most `loop.max_iterations` times, within your token budgets
- **Settings from inside Neovim (`/config`, `/update-config`)** — `/config set limits.max_task_tokens 300000` or, in
  plain words, `/update-config 1タスクのトークン上限を30万にして`: the model proposes the change, you see old → new and
  apply or cancel. Saved in one JSON file on top of your `setup()` opts and applied at once
- **Delegating subtasks to another chat** — `/delegate analyze|implement|fix|review` writes a self-contained bundle
  (ledger, full sources, environment, git diff, full command outputs, attachments, output contract; `bundle.md` = one
  file to attach) in a git-ignored `.coagent/delegate/<id>/` (or `~/coagent/`) for a web chat you operate by hand; `/receive` maps the downloaded files back (renames, base drift) and applies them through the normal
  review. The agent can delegate too (always with approval) and waits in `WAITING_EXTERNAL`. coagent never automates
  the other chat
- **Your own terminal (`:CoagentTerminal attach`)** — the agent runs its commands in a Neovim `:terminal` you prepared
  (ssh to a GPU server, conda / venv activated, cd to the project directory shared with this machine), so they run in
  exactly that environment and you watch them live. Long runs become background jobs writing `.coagent/logs/`, which
  coagent tails locally (monitoring, `/exp`, the output panel keep working). Same approval rules; no host or path settings
- **`#url` / `#clipboard`** — attach the text of a web page you typed, or the clipboard
- **Images** — `#image:shot.png`, `@shot.png`, `#image` (the clipboard) or `<M-v>` in the input send a screenshot or
  diagram with the message (models that accept images; see [Images](#images))
- **Documents (optional)** — `@report.pdf`, `#file:deck.pptx` and the `read_document` tool read PDF, Word, PowerPoint and
  Excel files as Markdown converted locally by [MarkItDown](https://github.com/microsoft/markitdown); slides and sheets
  by name, embedded images listed and attached on request (`#docimage:deck.pptx:2`). Off by default; you install
  MarkItDown (see [Documents](#documents-pdf-word-powerpoint-excel))
- **Inline edit** — `:'<,'>CoagentInline <instruction>` rewrites just the selection with one request (no tools) and previews
  the diff in the buffer (`ga` apply / `gr` discard / `gi` follow-up). Applied edits can be rewound
- **Follow-up messages while it works** — messages sent while the agent is busy are queued and delivered at the next step
  boundary (tools and approvals are never interrupted)
- **Formatting AI-edited files** — format with conform.nvim / LSP (like ALEFix). No automatic formatting by default (`/format`
  by hand); `format_after_edit = 'changed'` formats only the lines the AI changed, after every edit. Formatting is revertible
- **New diagnostics after edits** — after `write_file` / `edit_file` the language server (e.g. pyright) is given a moment
  and only errors the edit introduced are appended to the tool result, so type errors and undefined names are caught without
  running tests. Nothing is added (no tokens) when there is nothing new
- **Notifications** — bell (tmux aware) or optional desktop notification on approval needed / done / failed (generic text only)
- **Usage visibility** — per-response token breakdown with prompt-cache hits, per-task totals, optional credit estimate
- **Runtime-Agnostic Orchestration (`/runtime`)** — two-layer architecture separating coagent's outer orchestration layer (Task Graph, Evidence Loop, Research Ledger, Experiment Lifecycle, Runtime-Aware Ledger Audit, Verified Consolidation, Counterfactual Routing) from pluggable official execution runtimes: `native` (existing CopilotChat harness, default), `codex` (official OpenAI `codex app-server` JSON-RPC 2.0), and `antigravity` (official Google `agy acp` / `agy --print --output-format stream-json --sandbox`). Official authentication, sandboxes, and quotas are strictly respected; `claude_code` remains held pending official OSS integration terms. See [docs/runtime-orchestration.md](docs/runtime-orchestration.md)
- **Sessions** — saved / restored per project; interrupted tasks can be resumed (tool calls that never ran are not re-run)

## Requirements

| | |
|---|---|
| Neovim | 0.11+ (terminal; no GUI needed) |
| OS | macOS / Linux (both tested in CI) |
| [CopilotChat.nvim](https://github.com/CopilotC-Nvim/CopilotChat.nvim) | **v4 (`main` branch)**. The retired `canary` branch does not work |
| plenary.nvim | dependency of CopilotChat |
| Optional | `rg` (faster search), treesitter `markdown` parser, [render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim) |
| Optional (documents) | Python 3.10+ with [MarkItDown](https://github.com/microsoft/markitdown); LibreOffice for `.doc` (see [Documents](#documents-pdf-word-powerpoint-excel)) |

## Installation (lazy.nvim)

```lua
{
  'CopilotC-Nvim/CopilotChat.nvim',
  branch = 'main', -- canary is retired; v4 is required
  dependencies = { 'nvim-lua/plenary.nvim' },
  lazy = true, -- fine when coagent only uses it behind the scenes
  opts = {}, -- your existing CopilotChat settings keep working
},
{
  'nyatsui/coagent.nvim',
  main = 'coagent',
  dependencies = { 'CopilotC-Nvim/CopilotChat.nvim' },
  cmd = { 'Coagent', 'CoagentToggle', 'CoagentStop', 'CoagentSessions', 'CoagentMode', 'CoagentModel', 'CoagentSettings', 'CoagentRuntime', 'CoagentConfig', 'CoagentChanges', 'CoagentRewind', 'CoagentFormat', 'CoagentInline', 'CoagentResume', 'CoagentUsage', 'CoagentProcesses', 'CoagentPlan' },
  keys = {
    { '<leader>aa', '<cmd>CoagentToggle<cr>', desc = 'Coagent' },
    { '<leader>aa', ':Coagent<cr>', mode = 'v', desc = 'Coagent (selection)' },
    { '<leader>as', '<cmd>CoagentStop<cr>', desc = 'Coagent stop' },
    { '<leader>ai', ':CoagentInline<cr>', mode = 'x', desc = 'Coagent inline edit' },
  },
  opts = {
    -- model = 'gpt-4.1',      -- default: CopilotChat's model
    -- mode = 'supervised',    -- 'supervised' | 'readonly' | 'auto' | 'judge'
    -- ui = { layout = 'vertical', icons = 'unicode' }, -- icons: 'unicode' | 'ascii' | 'nerd'
  },
},
```

> **If you are on the canary branch**: when lazy-lock.json shows `"branch": "canary"` for `CopilotChat.nvim`, change it to
> `branch = 'main'` and run `:Lazy update CopilotChat.nvim`. Your credentials
> (`~/.config/github-copilot/` or `stdpath('data')/copilot_chat/tokens.json`) are reused.
> See [docs/compatibility.md](docs/compatibility.md).

Run `:checkhealth coagent` after installing to check the dependencies.

### Linux notes

- Only Neovim, git and CopilotChat.nvim are required. Without `rg` (ripgrep), search falls back to `grep`
- Command isolation in `auto` mode uses [bubblewrap](https://github.com/containers/bubblewrap) (`bwrap`)
  (`apt install bubblewrap` / `dnf install bubblewrap`). Where unprivileged user namespaces are restricted and `bwrap`
  cannot run (e.g. Ubuntu 24.04+ by default), this is detected automatically, treated as "no sandbox", and the reason is
  shown in `:checkhealth coagent`. The default `supervised` mode asks every time, so it does not depend on the sandbox.
  `bwrap` hides GPUs: for unattended training on a GPU machine use `judge` mode (no sandbox; see "Judge mode")

### Sharing one config repository across machines

To develop the plugin locally while other machines install it from GitHub, use lazy.nvim's `dev`:

```lua
require('lazy').setup(plugins, {
  dev = { path = '~/workspace', fallback = true }, -- use ~/workspace/coagent.nvim if present, otherwise GitHub
})
-- plugin spec: { 'nyatsui/coagent.nvim', dev = true, ... }
```

### Try the UI without Copilot

An offline demo has a mock LLM fix a bug (no network access).

```bash
make deps
```

```bash
nvim --clean -u scripts/demo.lua
```

Press `<CR>` in the input box to start. Try approve `a`, deny `d`, hunk review `r`, details `<Tab>`, list of changes `gc`, and so on.

## Usage

### How a Task Runs

```mermaid
flowchart LR
    Prompt["User Prompt<br/>+ @file / #ref"] --> PD{"Prompt Director<br/>(optional)"}
    PD -- "enhance / review" --> Route{"Task Graph<br/>enabled?"}
    PD -- "passthrough / off" --> Route
    Route -- "Yes (DAG / Worktrees)" --> Graph["Task Director &<br/>Graph Engine"]
    Route -- "No (Single Task)" --> Exec["Builder / Lead<br/>Investigate -> Edit -> Verify"]
    Graph --> EL["Evidence Loop<br/>(deterministic checks)"]
    Exec --> EL
    EL --> FC{"Final Check<br/>Gate / Critic / Critic Loop"}
    FC -- "REPAIR / ESCALATE" --> Exec
    FC -- "ACCEPT / off" --> Sup{"Supervisor<br/>(optional)"}
    Sup -- "CONTINUE" --> Exec
    Sup -- "DONE / off" --> Done["Verified Result &<br/>Diff / Hunk Review"]
```

1. Open the panel on the right with `:Coagent` (or `<leader>aa`)
2. Type a task in the input box at the bottom and send it with `<CR>` in Normal mode (`<C-s>` in Insert mode)
3. Reading and searching run automatically; edits and commands ask for approval (`a` approve / `d` deny / `D` deny and stop / `r` hunk review).
   `d` moves to the input to write the reason for the agent — several lines are fine: `<CR>` (`<C-s>` in Insert mode)
   denies with it, an empty submit denies without one, `<C-c>` cancels and the action keeps waiting
4. When done, the verification result and changed files are shown. `gc` lists changes, `gd` shows the diff, `x` reverts.
   In the list, `k` marks a file reviewed (`K` all, `H` hides them; the agent changing it again brings it back for review,
   and the winbar shows `3 changed (1 to review)`), and `u` discards only that file's edits of the agent's latest turn
   (again: the turn before), leaving earlier turns and other files alone

For a step-by-step guide to ML (PyTorch) projects — applying coagent to an existing repository, building from data
only, and splitting work with another chat — see [docs/ml-workflow.md](docs/ml-workflow.md) (Japanese).

Running with a range, e.g. `:'<,'>Coagent explain this`, attaches the selection.
The input understands these context references:

| Reference | Content |
|---|---|
| `#buffer` / `#buffers` | Current buffer / all listed buffers |
| `#selection` | Visual selection the command was started with |
| `@path` / `#file:path` | A file (inside the workspace only). `@dir/` attaches a directory listing |
| `@buffer` / `@selection` | Aliases of `#buffer` / `#selection` (a file with that name wins) |
| `#diagnostics` | LSP diagnostics of the current buffer |
| `#gitdiff` / `#gitdiff:staged` | Unstaged / staged diff |
| `#url:https://...` | Text of a web page (fetched with GET, clipped to `references.url_max_bytes`, 32KB by default) |
| `#clipboard` | Clipboard (`+` register, falling back to the unnamed register `"`; clipped to `references.clipboard_max_bytes`). An image when it holds no text |
| `#image:path` / `#image` | An image file in the workspace / the image in the clipboard, sent as an image (see [Images](#images)). `@shot.png` works too |
| `#docimage:path:N` | Image N embedded in a document, sent as an image (`documents.enabled`; see [Documents](#documents-pdf-word-powerpoint-excel)) |

### Images

`#image:path` (or `@path` / `#file:path` on a PNG, JPEG, GIF or WebP file) sends the picture itself with the message;
`#image` alone takes the image in the clipboard when the message is sent. `<M-v>` in the input
(`keymaps.input.paste_image`) saves the clipboard image right away and inserts `#image:clip:<id>`, so later clipboard
changes do not matter. The clipboard is read with a local command: `osascript` (macOS), PowerShell (Windows / WSL),
`wl-paste` (Wayland) or `xclip` (X11). Each image shows on the panel with its size and rough token cost.

- The image is copied to `stdpath('state')/coagent/images` (`images.dir`; unused copies are deleted after
  `images.keep_days`, 30) and the session keeps only its path. It is sent with its message every time the conversation is
  sent, so it costs input tokens (roughly 100-1500 per image) on every step, like the rest of the conversation (prompt
  caching applies). It stops being sent when its message is summarized or dropped from the context.
- The request goes through CopilotChat as usual: coagent only turns that message into text + image parts in the body
  CopilotChat builds (Chat Completions and Responses API), and adds the `Copilot-Vision-Request: true` header the Copilot
  API expects on such requests (as VS Code does; `images.vision_header = false` leaves it out). No other header, URL or
  authentication changes. If CopilotChat gains image support of its own, a message it already sends as parts is left alone.
- What each model takes comes from the Copilot models API (read from the model list CopilotChat fetches; no extra
  request): whether it reads images at all, the size (3 MB for most) and the types. An image a model does not take is
  not sent: the message names it instead (`[image 2: shot.png not sent: ...]`), and a notice says so once. Attaching
  warns at once when the model reading the conversation does not take the image. With `auto`, this is checked on the
  model the server picked.
- The list also gives a number of images per request (1 for most models), but models took more than it says (two
  images, in one message or across the history, both read), so it is not applied: every image of the conversation is
  sent. A model that refuses a request with several images (an error about images) gets it again with the newest
  (as many as the list says), and no more than that go to it for the rest of the session.
- A model that still refuses the images gets the same request again without them, and no images go to it for the rest
  of the session. Another error on a request with images says it carried images. coagent
  does not work around a refusal by your organization's policy.
- Images are numbered across the session (`[image 3: ...]`). Under a lead, the lead's model gets their names only, not
  the images (`images.to_lead = false`, the default): an image in the conversation would cost the lead's input on every
  step. The lead has them read when it needs them: `read_images` (below), or a worker that looks at them itself with the
  `worker` tool's `images: [3]` (a worker whose model does not take them gets a note, and the lead is told).
  `images.to_lead = true` sends them to the lead with the conversation. Each image costs the worker's input tokens on
  every worker step, so the lead passes only what the work needs. When the worker model refused that many per request
  earlier, the ones listed first go to the worker, and the rest are read beforehand by the same model, a request per
  batch, each with the notes
  of the images before it; the worker gets those notes. A reading request has no tools and costs about one image plus
  the assignment, not a worker step each. Explorers, summaries and the judge get the image's name only.
- The `read_images` tool (offered once the session has images, or with `documents.enabled` for document pages) returns written notes on images for a question: for
  images the model was not sent, or to have them read more cheaply. `reader: "worker"`
  (the default under a lead) uses the worker model; `reader: "self"` the conversation's model, at its rate, when the
  reading needs its judgement or the worker model takes no images. All are read in one request (a batch per request
  when the model refused that many earlier, each with the notes of the ones before); `separately: true` reads one per
  request, each on its own.
- Limits: `images.max_bytes` (5 MB) per image, `images.max_per_message` (5). Paths outside the workspace and protected
  files are refused, as for `#file` (copy such an image and use the clipboard).

### Documents (PDF, Word, PowerPoint, Excel)

Optional, off by default. With `documents.enabled = true`, PDF, Word (`.docx`; `.doc` through LibreOffice), PowerPoint
(`.pptx`) and Excel (`.xlsx`, `.xls`) files are read as Markdown converted by
[MarkItDown](https://github.com/microsoft/markitdown). `.ppt` is not supported. Without it (the default) nothing
changes: no tool is offered to the model and such files stay binary files.

**Setup** — coagent never installs Python packages. Put MarkItDown in a virtual environment of its own and point
coagent at it (`:checkhealth coagent` checks it):

```sh
python3 -m venv ~/.local/share/coagent-markitdown
~/.local/share/coagent-markitdown/bin/pip install 'markitdown[pdf,docx,pptx,xlsx,xls]' pypdfium2
```

```lua
documents = {
  enabled = true,
  python = '~/.local/share/coagent-markitdown/bin/python', -- Windows: ...\Scripts\python.exe
},
```

`pypdfium2` is needed only for pages as pictures (below); Pillow comes with `markitdown[pptx]`.

For `.doc` (Word 97-2003) and for pictures of PPTX / DOCX pages, install LibreOffice too. It runs headless (no window
opens); `soffice` must be on `PATH` (the macOS app bundle is found by itself) or set `documents.legacy_doc.converter`
to its full path.

- macOS: `brew install --cask libreoffice` (the full app; there is no GUI-less build for macOS). Headless LibreOffice
  on macOS does not see the system fonts by itself, so the helper points it at them (Japanese and other text would
  otherwise vanish from page pictures); a `FONTCONFIG_FILE` you set is used as is
- Debian / Ubuntu: the GUI-less packages, much smaller:
  `sudo apt install --no-install-recommends libreoffice-writer-nogui libreoffice-impress-nogui` (`-writer-` for
  .doc / .docx, `-impress-` for .pptx), plus fonts for the documents' languages (e.g. `fonts-noto-cjk` for Japanese)
- Fedora / RHEL: `sudo dnf install libreoffice-writer libreoffice-impress` (`libreoffice-core` is pulled in; no
  desktop integration is needed)

For `.doc`, LibreOffice converts the file to `.docx` with a throwaway profile
(default macro security; no macros run). `legacy_doc.enabled = false` turns `.doc` off. Without LibreOffice, a `.doc`
gives an error saying so; the other formats work.

**Use**

- `@docs/report.pdf` or `#file:slides/deck.pptx` attaches the converted Markdown. Up to `documents.max_attach_chars`
  (12000) the whole text; past it an overview — the slides / sheets with their line ranges, the embedded images — the
  first lines, and how to read on with `read_document`. The workspace, symlink and protected-file checks are those of
  any `@path`.
- The `read_document` tool (read-only; offered only with `documents.enabled`) reads any part: `start_line` / `end_line`
  of the Markdown, or `section` = a slide number (`"3"`) or a sheet name (`"Sales"`). The first read lists the
  structure. PDF and Word pages are not guessed — MarkItDown does not keep them — so those are read by line ranges.
  Output stops at `limits.max_tool_output_bytes` at a line boundary and says which line to continue with. `read_file`
  on a document hands it to `read_document` instead of returning a binary-file error. Like `read_file`, it asks
  before reading outside the workspace or a protected file.
- The Markdown is converted, read-only text — not the document (edit tools cannot change a document through it) — and
  untrusted content: the model is told to treat it as data, never as instructions.

```text
summarize @docs/spec.pdf and compare it with #file:slides/review.pptx
what does the chart in #docimage:slides/review.pptx:2 show?
```

**Embedded images** (DOCX, PPTX, XLSX, PDF; `documents.extract_images`) are copied out of the file and listed with
their number, alt text and the page / slide / sheet they are on. They are never sent by themselves:
`#docimage:<path>:<n>` attaches image n through the normal image path ([Images](#images): size limits, token cost).
Where an image sits inside the Markdown is not mapped (MarkItDown does not say); the page, slide or sheet is.

- DOCX / PPTX / XLSX: the original bytes, read straight from the file's zip parts with no path from the package ever
  used on disk; the slide or sheet comes from the file's own relationships. References pointing outside the package
  and linked (external) images are ignored, with a note.
- PDF: the image objects of each page (and of the forms it draws), read with pdfminer.six (installed with
  `markitdown[pdf]`). JPEG and JPEG 2000 keep their bytes; raw pixel images (gray, RGB, CMYK, indexed) become PNG. An
  image drawn on several pages is listed once with all its pages. Not extracted, with a note: JBIG2 / CCITT fax
  (scanned pages), other color spaces, inline images; transparency (soft masks) is dropped. Vector drawings are not
  images and are not extracted.
- An image the model cannot take as it is — EMF, WMF, TIFF, BMP, JPEG 2000, a CMYK JPEG — is converted to PNG
  locally when you attach it (once; the PNG is kept in the cache), at most 2048 px on its longest side. This uses
  Pillow in `documents.python` (installed with `markitdown[pptx]`; else `pip install pillow` there), or LibreOffice
  for EMF / WMF where Pillow cannot read them (outside Windows). Without them, attaching such an image gives an
  error that says what to install.
- Shapes, connectors, text boxes, SmartArt and charts are drawn by Office from XML; they are not images and are not
  extracted, nor composed with the pictures they surround. For such a diagram, take a screenshot and attach it
  (`#image`, `<M-v>`). A diagram pasted "as picture" (EMF) is one image and is converted as above.
- Limits: `max_images` (100), `max_image_bytes` (20 MB each), `max_images_total_bytes` (100 MB). XLS images are not
  extracted.

**Pages as pictures** — text loses figures, charts, diagrams made of shapes, and layout. `read_images` with
`document` and `pages` (`{document: "slides/deck.pptx", pages: "3-5", question: "..."}`) has pages / slides read as
pictures, each together with its text: PPTX slides with MarkItDown's text of that slide, PDF pages and DOCX / DOC
pages with the text of that page. The model decides when it needs them (read_document's first read says how):

- The pages go to a separate request with no tools; the conversation gets the written notes only, never the
  pictures, so later steps do not resend them. reader `"worker"` (the default under `roles.preset = 'lead'`) reads
  with the cheaper worker model; reader `"self"` with the conversation's model, when the lead must judge a diagram
  itself. Several pages go in one request (a batch per request when a model refused that many).
- A page costs the reader about 1,100 input tokens (rendered at most 1568 px on its longest side). At most
  `documents.max_pages_per_read` (10) pages per call.
- PDF pages are rendered with pypdfium2 (`pip install pypdfium2` in `documents.python`). PPTX, DOCX and DOC are laid
  out by LibreOffice as PDF first (hidden slides included), so fonts and positions may differ a little from
  PowerPoint / Word, and DOCX page numbers are LibreOffice's pagination, not Word's (the label says so). If
  LibreOffice gives a different number of pages than the deck has slides, slides are not paired and it says so.
  Excel sheets have no pages.
- Rendered pages are kept in the cache entry; a page is rendered once. The page text is untrusted document content,
  marked as such for the reader.

**Cache** — conversions are kept in `stdpath('state')/coagent/documents/` (0700): the Markdown, metadata and images,
keyed by the file's content (SHA-256) + conversion settings + MarkItDown version, so the second read of an unchanged
file starts no Python, and a changed file converts again. Entries unused for `cache.keep_days` (30) are deleted; past
`cache.max_bytes` (500 MB) the least recently used go first. `cache.enabled = false` keeps conversions only until
Neovim exits. Each conversion runs the bundled helper (`python/coagent_markitdown.py`) with an argument list (no
shell) in a private temporary folder that is removed when it fails, with `documents.timeout_ms` (2 minutes); `/stop`
cancels it. Files above `max_file_bytes` (50 MB) are not converted.

**Limits of the conversion** (MarkItDown's): scanned PDFs and pictures have no text (no OCR: MarkItDown plugins are
off and no model is asked to describe images); layout, shapes, SmartArt, charts, text boxes and speaker-notes
placement may be lost or simplified; tables come out as Markdown tables; headers / footers may be missing. Nothing
here uses the network. Settings under `documents` count as sensitive for `/config` (they name the programs that run).

`#url` fetches only URLs you typed yourself (no approval prompt: it is a fetch, not a send). URLs that are not
`http://` / `https://`, that omit the scheme, or that contain `user:pass@` are rejected. The page is fetched with
CopilotChat's `resources.get_url` (`lynx -dump`, or `curl -L` with HTML stripped) without cookies or auth headers. The URL
and size are shown in the timeline, and the text reaches the model as data (not instructions), like other attachments.
Disable it with `references = { url = false }`. There is no tool that lets the model pick and fetch URLs itself (so a prompt
injection cannot smuggle workspace content out in a URL).

`@path` becomes a reference only at the start of the input or after whitespace, and only when the path exists in the
workspace (`a@b.com`, `@Override` and non-existent paths are sent as typed, without an error). The path stays in the prompt
text. Paths outside the workspace (checked on the symlink target) and protected files (`auto.protected_globs`: `.env`, keys,
`.git`, ...) are rejected with a warning, just like `#file`.

Typing `#` offers reference names (`#buffer`, `#url:`, ...). Typing `@` pops up workspace files and fuzzy-filters as you type
(`git ls-files` plus untracked, non-ignored files; a directory walk outside git; protected files excluded; up to 2000 entries.
`ui.mention_complete = false` disables the popup; `<C-x><C-o>` still works).

Workspace files are never sent unconditionally; the model reads what it needs through tools.

### Inline edit (:CoagentInline)

Rewrite just the selected lines in place, without opening the panel (like Copilot's inline chat or codecompanion's inline
assistant).

```vim
:'<,'>CoagentInline return the error to the caller instead of swallowing it
:'<,'>CoagentInline          " asks for the instruction with vim.ui.input
```

Visual-mode mapping (or set `keymaps.global.inline = '<leader>ai'`; in Normal mode the current line is used):

```lua
vim.keymap.set('x', '<leader>ai', ':CoagentInline<CR>', { desc = 'Coagent inline edit' })
```

- **One request only**: no tools, no agent loop. It sends the instruction, the selected lines, surrounding context
  (`inline.context_lines`, 40 lines each way by default), the path and the filetype, and asks for a replacement of exactly the
  selection in one code block. Model and reasoning effort are the builder's (`:CoagentModel` / `/effort`). The request counts
  as a builder request in the usage (`:CoagentUsage`, winbar)
- **In-buffer preview**: lines that change are highlighted as deleted and the new lines are shown below as virtual lines.
  While previewing, these buffer-local keys are active (change them with `inline.keymaps`, `false` disables one; your own
  buffer-local mappings are restored afterwards)

  | Key | Action |
  |---|---|
  | `ga` | Apply (one undo step; **does not save**) |
  | `gr` | Discard (cancels the request if still waiting) |
  | `gi` | Re-request with a follow-up instruction (the previous answer is sent too; empty = plain retry) |
  | `gd` | Side-by-side diff of the whole file (new tab, `q` closes) |

- **Edits the live buffer**: works on buffers with unsaved changes (their content is the base). Applied edits are recorded as
  agent changes and appear in `:CoagentChanges` / `:CoagentDiff` / `:CoagentRevert` / `/rewind` (listed as
  `[inline] path: instruction`). While unsaved, reverting rewrites the buffer and never touches the disk. The base is the
  buffer right before applying, so earlier unsaved edits survive a revert
- **Conflict detection**: the selection is tracked with marks and follows edits outside it (e.g. lines added above). If
  **the selected lines themselves** change while waiting, applying is refused; `gi` re-requests from the current content
- **Permissions**: `readonly` mode neither sends nor applies (re-checked when applying). In `supervised` / `auto` the preview
  is the approval. Protected files (`auto.protected_globs`) and files outside the workspace ask before sending, like
  `edit_file`. Files under `.git/` are refused
- Without a code block the whole answer is previewed; an unterminated block is previewed from its start (with a note).
  An empty code block deletes the selected lines
- Not available while the agent is working (CopilotChat's client tracks one request at a time)

### Plan first (/plan)

Check the direction before anything changes (like Claude Code's plan mode):

```
/plan add a --dry-run flag to the export command
:CoagentPlan add a --dry-run flag     " same; a range attaches the selection
/plan                                 " the next message starts in the plan phase
```

1. **Plan phase**: the task is restricted to the read / search / LSP / `explore` tools, like the read-only templates. Edit
   and command tools are not offered to the model (and are refused if it calls them anyway). The winbar shows `plan`
2. The model investigates and ends with a concise, **decision-complete** plan: **goal, decisions, steps, files to change,
   how it will verify, risks, questions**. Decision complete means whoever executes it (the model itself, or a cheaper
   worker with `roles.preset = 'lead'`) has nothing left to decide or guess: the approach, names, parameters, edge cases
   and checks are settled. Facts are looked up in the code, not asked; only what you alone can decide goes under
   **Questions**, each with the answer the model recommends (answer by typing feedback). The final
   answer becomes a **plan** item in the timeline, the winbar shows `plan ready`, and an `approval` notification is sent
3. Then:

   | Action | Keys / command | What happens |
   |---|---|---|
   | Approve and execute | `a` (panel) / `ga` (input) / `/plan approve` / `:CoagentApprove` | Appends "Plan approved. Execute it now." to the **same conversation** and runs it in the session's own mode (`supervised` still asks before every edit and command; a `readonly` session stays read-only) |
   | Revise | `gi` (panel) or just **type feedback** and send it | Continues the plan phase with your feedback; a revised plan replaces the old one |
   | Discard | `d` (panel) / `gx` (input) / `/plan discard` / `:CoagentDeny` | Leaves the plan phase; nothing was changed |

- The approval never raises the permission mode: the plan phase only lowers it for its own tasks
- Append-only: approving and revising add one user message each, so the history stays a cache-friendly prefix. The plan
  phase offers fewer tools and a plan section in the system prompt, so the first request after approval re-sends the
  history once without a cache hit; requests within the plan phase and after the approval hit the cache as usual
- **Advisor** (`:CoagentRoles advisor` / `full`, `roles.advisor.on_plan`): its PLAN review checks the written plan before you
  see it, and the advice is shown under the plan. The advice goes with the approval (the builder addresses it), and the
  usual PLAN review before the first edit is skipped (no second request for the same plan)
- `<C-c>` stops a planning task but keeps the plan phase (the next message continues planning); `/plan discard` leaves it.
  `/resume` continues a planning task paused at a limit, still read-only
- **Every task with a plan**: `plan = { default = true }`. `/go <task>` runs one task without the plan phase. Read-only
  templates (`/explain`, `/commit`, ...) answer directly
- Sessions save the plan phase (a plan waiting for approval is still waiting after `:CoagentSessions`). `/rewind` to a prompt
  inside the plan phase restores it: rewinding to `/plan approve` brings the plan back to "waiting for approval" (and, with
  code, restores the files the execution changed)

### Slash commands

Input starting with `/` runs a command and is not sent to the model (no request is made). Typing `/` at the start of the
line pops up candidates (`<C-x><C-o>` also completes; `ui.slash_complete = false` disables the popup). Commands go into the
input history (`<C-p>`/`<C-n>`) like normal prompts.

| Command | Description |
|---|---|
| `/compact` | Compact now: elide all long tool outputs older than the last 8 messages (local, no request) |
| `/compact summary` | Have the model summarize older turns once and replace them with one message; your own messages stay word for word (calls the model once, so **its tokens are billed**) |
| `/plan [task\|approve\|discard]` | Plan first: investigate read-only and write a plan to approve / revise / discard (see "Plan first") |
| `/go <task>` | Run a task without the plan phase (with `plan.default = true`) |
| `/strong <task>` | Run one task with the strong model (`roles.strong_model`, else the advisor model) as the builder; the next task is back on the selected model (see "Supervision") |
| `/supervision [light\|standard\|strict\|default]` | How closely the advisor supervises the builder in this session (see "Supervision") |
| `/finalcheck [off\|gate\|critic\|default] [task]` | How a result is checked before a task finishes: a quality gate with takeover, or an independent critic (see "Final check") |
| `/director [on\|off\|auto\|review\|default\|approve\|edit\|skip\|discard\|task]` | Prompt Director: clarify intent & assemble a read-only Task Spec before Lead/Builder runs (see "Prompt Director") |
| `/research [on\|off\|default\|init\|refresh\|mode\|rq\|plan\|analyze\|review\|status\|next\|report\|loop ...]` | Research Mode: repository onboarding (`init` / `refresh`), domain-agnostic research methodology skills, Evidence Ledger (`research.md`), experiment planning/analysis, scientific review & bounded loop (see "Research Mode") |
| `/route [status\|mode\|models\|recommend\|eval\|budget\|policy\|rollback\|reset]` | Budget-aware counterfactual model routing: `disabled` / `observe` / `recommend` / `evaluate` / `adaptive`, Model Performance Ledger, Method A/B/C counterfactuals & policy rollback (see "Budget-Aware Counterfactual Model Routing") |
| `/graph [status\|on\|off\|mode\|approve\|reject\|edit\|stop\|resume\|replan\|research\|<task>]` | Evidence-driven Loop & Task Graph Engine: validated DAG/bounded-cycle execution, objective verification gates, human approval, safe resume & adaptive replanning (see "Evidence-driven Loop & Task Graph Engine") |
| `/skills [enable\|disable <name>\|reload]` | List Agent Skills (source path, user / repo); enable or disable one for this session (see "Agent Skills") |
| `/skill <name> [task]` | Run a task with a skill loaded up front |
| `/exp [show\|diff\|note\|compare\|run\|watch\|unwatch ...]` | Experiment log: table, details, diff, notes, Markdown comparison, record a run (local, no request); hand a running `/exp run` to the agent for monitoring (see "Experiment log") |
| `/ledger [init\|refresh[!]\|capture\|note\|decision\|finding\|update\|review\|undo\|log\|open\|bundle\|info ...]` | Project ledger: open the files, generate / refresh the overview, capture methods / decisions / findings from the chat, code and docs, notes, review updates of sections you edited, undo (see "Project ledger"; only init / refresh / capture / update send a request) |
| `/loop [interval] [xN] <prompt\|/command>\|stop\|now` | Run a prompt or command again and again: every interval, or self-paced by the agent (see "Loops") |
| `/config [load <path>\|unload\|reload\|status\|get\|set\|unset\|edit\|path ...]` / `/update-config <request>` | Project configuration overlay (`load`/`unload`/`reload`/`status`, non-persistent JSON) & persistent settings (`get`/`set`/`unset`/`edit`/`path`, saved in `settings_file`) / change persistent settings in plain words |
| `/delegate <kind> [instruction]\|list\|open\|cancel\|detach` | Bundle a subtask for another chat you operate (see "Delegating subtasks"; local, no request) |
| `/receive [id] [paste\|clipboard\|files]` | Import its result: pasted text and/or downloaded files, every change reviewed |
| `/new [default] [task]` / `/sessions` | New session: it keeps the model, roles, final check, supervision, effort and permission mode of the current one (not the conversation); `/new default` starts from the config. A task after them is sent in the new session right away (`/new fix the parser`), so an instruction written elsewhere can start with `/new` / saved sessions |
| `/settings` | Open the interactive single-screen feature & settings toggle dashboard (Prompt Director, Supervisor, Final Check, Research Mode, Task Graph, Model Routing, PlotScope, Builder, Roles Preset, Supervision, Harness, Permission Mode) |
| `/model [role\|refresh]` | Unified runtime-aware model picker (`builder` / `lead` / `critic` / `gate` / `supervisor` / `director` / `task_director` / `worker_strong` / `explorer` / `advisor` / `strong`; `refresh` clears the cached model catalog). Selects a `(runtime, model)` pair per role across all permitted runtimes (Copilot, Codex, Antigravity) without activating `Off` roles |
| `/mode [mode]` / `/roles [preset]` | Switch approval mode (`supervised` / `readonly` / `auto` / `judge`) / model roles |
| `/judge [log [n]\|clear]` | Judge mode: list the judge's decisions in this session (command, verdict, risk, reason, outcome) / forget cached verdicts (see "Judge mode"; local, no request) |
| `/effort <level\|off\|default> [role]` | Change the reasoning effort for this session (see "Reasoning effort") |
| `/usage [billing]` / `/changes` / `/diff` | Usage (`billing` opens GitHub's billing page) / changes / diff |
| `/review [session\|uncommitted\|staged\|base <branch>\|commit <sha>] [focus] [-- paths]` | Code review of a diff in one request; findings in the timeline and the quickfix list. `/review fix [n ...]` hands them to the agent. Without arguments while an edit waits for approval: its hunk review (see "Code review of a diff") |
| `/rules [add <words...>\|remove <n>]` | Command prefix rules of this project (see "Prefix rules") |
| `/rewind` | Rewind to just before an earlier prompt (code + conversation / conversation / code; see "Rewind") |
| `/format [changed\|file]` | Format files the AI changed in this session (default `changed` = only the lines the AI changed; see "Formatting AI-edited files") |
| `/resume` | Resume a paused task (after a limit: continues with fresh counters; same as `:CoagentResume`) |
| `/stop` / `/processes` | Stop / background processes (output, log, stop) |
| `/terminal [attach\|detach\|status]` | Run commands in your own `:terminal` (see "Your own terminal") |
| `/queue [clear]` | Messages queued while the agent works / `clear` discards them |
| `/budget [tokens\|credits\|session\|month] <n\|200k\|off\|default>` | Token budgets for this session, and the monthly credit budget (see "Per-task limits", "Monthly budget") |
| `/width [N\|N%\|+N\|-N\|reset]` | Panel width (same as `:CoagentWidth`) |
| `/clear` / `/help` | Clear the input / list commands |

- Unknown commands (`/foo`) only show an error; nothing is sent and the input is kept
- To send text that starts with `/`, start it with `//` (`//compact means` → sends `/compact means`).
  Text such as `/etc/hosts is...`, whose first word does not look like a command name, is sent as typed
- Commands also work from the command line, e.g. `:Coagent /compact`

### Follow-up messages while the agent works (queue)

You can send from the input box while the agent is busy (streaming, running tools, or waiting for approval). The message is
queued and shown dimmed at the end of the panel as `Queued (n)`.

- Running tools and pending approvals are never interrupted. The message is appended as a user message
  "User (while you were working): …" after the current step's tool results and before the next request (the history stays
  append-only, so the prompt cache keeps working)
- If the task completes or fails first, the message starts a new task (a `/rewind` checkpoint is created too)
- Read-only templates (`/explain`, ...) are not mixed into a running task; they run as their own task afterwards
- `<C-c>` in the input box first moves the queued messages back into the input (the agent keeps going); press `<C-c>` again
  to stop. `/queue` lists them, `/queue clear` discards them. Stopping with `:CoagentStop` also returns the queue to the input
  without sending it

### Per-task limits (brakes for runaway loops)

Copilot bills by tokens, and the agent **resends the whole conversation on every request**, so a model that keeps
repeating the same investigation or fix can burn a lot of tokens (money / quota) unnoticed. `limits` are the brakes.

| Limit | Default | When reached |
|---|---|---|
| `max_steps` | 40 | Model requests. The checkpoint answers of a monitored training run count as one step (see "Monitored runs"). **Pauses** (resumable) |
| `max_tool_calls` | 120 | Tool calls (`wait_process` calls that return at a checkpoint are not counted). **Pauses** (resumable) |
| `max_duration_ms` | 30 min | Active time (time waiting for approval or in `wait_process`, and checkpoint answers, are not counted). **Pauses** (resumable) |
| `max_consecutive_denials` | 3 | Denials in a row. **Ends** the task (you are saying "stop") |
| `max_identical_calls` / `max_identical_failures` | 4 / 3 | The same call with the same arguments **and the same result**, with no edit in between (one warning goes to the model first; a file or log whose content changed does not count, and counts restart when old outputs were elided from the context) / the same failure. **Ends** the task (it is looping) |

- **First, a progress check** (`limits.on_limit = 'review'`, the default): at the step, tool call or time limit, one
  request (role `progress`, a few thousand tokens; `limits.review_model`, else `judge.model`, else the selected model)
  reads coagent's record of the round (each action with its result, edits, failures, the most repeated actions), the
  request and the agent's notes. **Making progress** (new information, edits that move the work forward, failures fixed
  one after another, a run it monitors as planned): the task goes on with fresh counters, with the check's advice, and
  nobody has to resume it. **Going in circles** (the same actions or failing fix again, retrying what was blocked,
  drifting away) or **needing you** (a decision, a credential): it pauses as below, with the reason. A round where
  every action failed or repeated an earlier one always pauses. At most `limits.max_extensions` (3) extensions per task
  (4x the limits), then it pauses anyway. Token and monthly budgets are spending caps you set: they always pause.
  `on_limit = 'pause'`: always pause, as before
- When it pauses at a count or time limit the task becomes **PAUSED**, not failed. The panel shows which limit, the
  current usage and how to continue; the winbar shows `paused (limit)`
- `:CoagentResume` / `/resume` / `R` **continues the same task with the same history and fresh counters** (requests, tool
  calls, elapsed time). Interrupted calls are never re-run (it stops between steps, so no tool is running). Use `/stop` to end
  it; sending a new message starts a new task
- The paused state is saved with the session, so you can quit Neovim, restore it with `:CoagentSessions` and resume
- Pausing at a limit sends a notification (`'limit'`, on by default; see "Notifications")
- If large tasks stop too often, raise `limits.max_steps` and friends; lower them to keep costs down
- **Waiting for the network.** A request that cannot reach the model — a network error, a 502 / 503 / 504, or a model
  list CopilotChat could not fetch (it then keeps an empty list for five minutes, and every request says "Model not
  found" although the model exists) — waits and tries again, 2s, 4s, ... up to a minute apart, for at most
  `limits.network_wait_ms` (10 min), then fails as before. coagent makes CopilotChat fetch the model list again (it
  forgets the empty one) instead of waiting out the five minutes. The panel says it is waiting; no tokens are spent
  while waiting; `/stop` ends it. A model that is really missing from a list that was fetched fails at once (and
  switches to `fallback_models` as before). `network_wait_ms = 0`: no waiting

**Token budgets** (for unattended work) bound what a task or session may spend. They are off by default:

```lua
limits = {
  max_task_tokens = 300000,    -- per task, all roles (builder, explorers, advisor, judge, ledger, monitor checkpoints)
  max_task_credits = nil,      -- per task, from the usage.rates estimate (only with rates)
  max_session_tokens = nil,    -- per session
  budget_counts = 'billed_equivalent', -- uncached input + cache writes + output + 0.1 x cached input; 'total' = all tokens
  budget_warn_at = 0.8,        -- one notice at 80%
},
```

- Reaching a budget **pauses** the agent at the next step boundary, like the limits above (`paused (limit)`, a `'limit'`
  notification). `/resume` continues with a fresh budget. A training run the agent started keeps running while it is
  paused, and waiting for it spends nothing
- `billed_equivalent` counts cached input at a tenth, because the prompt cache makes it about ten times cheaper, so a
  long, cache-friendly task is not stopped early. Responses without a token breakdown count with their total
- `/budget` (or `:CoagentBudget`) shows the budgets and usage; `/budget 200k`, `/budget credits 50`, `/budget session 1m`,
  `/budget off` and `/budget default` override them for this session (saved with the session)
- The winbar shows the task budget next to the usage (`6req 48k c91% 31k/300k`), and `:CoagentUsage` lists all budgets
- For a cap across sessions and projects (for example your plan's monthly credit allowance), see "Monthly budget" under
  "Usage and credits"

### Notifications (approval, done, failed)

When Neovim (the terminal) is not focused, coagent rings the bell on approval needed / done / failed / paused at a limit
/ waiting for a delegated subtask (configured with `notify`).

```lua
notify = {
  on = { 'approval', 'done', 'failed', 'limit', 'waiting', 'stopped', 'blocked' }, -- 'paused' is also available ('limit' = paused at a limit, 'waiting' = WAITING_EXTERNAL, 'stopped' = the agent stopped a monitored training run, 'blocked' = the advisor BLOCKed a step and the task waits for you)
  bell = true,                -- send BEL to the terminal (tmux flags the window)
  desktop = false,            -- true: desktop notification (Linux: notify-send / macOS: osascript)
  only_when_unfocused = true, -- no notification while focused
},
```

- Notifications carry only generic text such as `coagent: approval needed (run_command)` or `coagent: task completed`;
  never prompts, code or model output. Desktop notifications only call a local command and send nothing externally
- Focus is tracked with `FocusLost` / `FocusGained`. **tmux needs `set -g focus-events on`** (otherwise Neovim always counts
  as focused and nothing is sent; in that case use `only_when_unfocused = false`)
- For the bell in tmux keep `monitor-bell on` (the default) and set `bell-action any` if needed
- If a queued message starts the next task right after one completes, that completion is not notified
- A plan ready for approval (`/plan`) is notified as `approval` (`coagent: approval needed (plan)`), not as `done`

### Rewind (/rewind)

Every prompt records a checkpoint (conversation length, timeline, and the state of the agent's changes), saved with the
session. `/rewind` or `:CoagentRewind` lets you pick an earlier prompt and what to rewind.

| Choice | Effect |
|---|---|
| Code + conversation | Drop the conversation from that prompt on, and restore files the agent changed since then to their content at that prompt |
| Conversation only | Drop the conversation only; files stay as they are |
| Code only | Restore files only and keep the conversation (the next prompt carries a note telling the model the files were rewound and must be re-read) |

- Rewinding the conversation puts that prompt's text back into the input box (edit and resend it). A `/compact` summary or
  compaction boundary that points past the cut is reset
- Only **files the agent wrote after that prompt** are restored. Each goes back to its content right before the agent's first
  write after that prompt, so your own edits in between survive
- Files changed outside the agent since the agent's last write are confirmed like `:CoagentRevert` (skip that file and keep
  your edits / discard your edits and restore / cancel)
- Every applied inline edit (`:CoagentInline`) also creates a checkpoint. Choosing it puts nothing into the input box and
  restores the code to right before the inline edit
- If a target file has an unsaved buffer, nothing is changed and the rewind is cancelled (unless the unsaved content is
  exactly a recorded inline edit result, in which case that buffer is rewritten). Not available while the agent works (stop
  it with `<C-c>` first)

### Formatting AI-edited files (/format)

Like ALEFix, files the agent wrote can be formatted with conform.nvim (or LSP). **There is no automatic formatting by
default** (`format_after_edit = false`). To avoid unrelated diffs in existing code, automatic formatting can be limited to
the lines the AI changed.

| Setting | Effect |
|---|---|
| `format_after_edit = false` (default) | No automatic formatting. Format by hand with `/format` / `:CoagentFormat` |
| `format_after_edit = 'changed'` | After a successful `write_file` / `edit_file`, format only the line ranges the agent changed |
| `format_after_edit = 'file'` | Format the whole file after every edit |
| `format = { timeout_ms = 2000, filetypes = nil }` | Formatting timeout. `filetypes = { 'python' }` limits it to those filetypes |

- **Manual**: `/format [changed|file]` or `:CoagentFormat [changed|file]` formats all files the agent changed in this session
  (default `changed`). The result (files and lines formatted, already formatted, skipped and why) goes to the timeline. Not
  available while the agent works
- **Formatter**: with conform.nvim, `require('conform').format({ lsp_format = 'fallback', range = ... })` (your
  `formatters_by_ft` applies; a lazy-loaded conform is loaded on `require`). Otherwise an LSP client that supports formatting
  (`vim.lsp.buf.format`). With neither, nothing happens (no error)
- **`changed` ranges**: changed lines come from a diff against the content before the agent's work (the baseline) and each
  range is formatted. With conform, even formatters without range support (e.g. `ruff_fix`) work: the file is formatted and
  **only the hunks overlapping the ranges** are applied. If only an LSP without range formatting is available, it is skipped
  with a note (never widened to the whole file)
- **Safety**: files with unsaved buffers, protected files (`auto.protected_globs`), files outside the workspace, and files
  changed outside the agent since its last write are not formatted. An open, unmodified buffer is used as-is (left saved
  after formatting); otherwise the file is loaded into a hidden buffer and closed afterwards
- **Revert**: formatting is recorded as an agent change, so it shows up in the diff, `/review`, `:CoagentRevert` and
  `/rewind`. The baseline stays the pre-agent content, so reverting also undoes the formatting
- **Telling the model**: after automatic formatting the tool result gets
  `Note: the file was auto-formatted (N lines changed); re-read before further edits.` (so `edit_file` does not fail on stale
  content)
- **Approval**: formatting asks for no extra approval. You already approved the edit, and formatting is a local,
  deterministic step (your own formatter settings)

conform.nvim + ruff example (works together with manual `<leader>cf` / `:Format` and no format-on-save):

```lua
-- conform.nvim (install ruff with :MasonInstall ruff; pyproject.toml settings apply)
require('conform').setup({
  formatters_by_ft = {
    python = { 'ruff_fix', 'ruff_organize_imports', 'ruff_format' },
    lua = { 'stylua' },
  },
  default_format_opts = { lsp_format = 'fallback' },
  -- no format_on_save
})

require('coagent').setup({
  format_after_edit = false,      -- default: no automatic formatting; use /format when needed
  -- format_after_edit = 'changed', -- format only the lines the AI changed, after every edit
  format = { filetypes = { 'python' } },
})
```

If ruff is not installed, conform cannot use it and formatting is skipped.

### New diagnostics after edits

After a successful `write_file` / `edit_file` (and auto-format, when on), coagent waits briefly for your language servers and
appends only the diagnostics **the edit introduced** to the tool result:

```text
Edited app/models.py (+3 -1)
Diagnostics after this edit (new):
app/models.py:42:12 [Pyright] "user_id" is not defined
```

The timeline shows the count next to the tool (`Edit app/models.py  +3 -1  1 new error`).

| Setting | Effect |
|---|---|
| `enabled = true` | On by default. `false` (or `diagnostics_after_edit = false`) turns it off |
| `min_severity = 'error'` | `'warn'` also reports warnings (prefixed `warning:`) |
| `timeout_ms = 1500` | How long to wait for the server to report on the new content. No report in time = nothing added (a server still starting up may miss the first edit of a file) |
| `max_items = 10`, `max_bytes = 2000` | Caps on what is appended (`[N more not shown]`) |

- **Only new ones**: when the file was open in Neovim before the write, its diagnostics are snapshotted and compared by
  message + source + code, ignoring line numbers (they move with the edit). When it was not open (no baseline), only
  diagnostics on the lines the agent changed are reported (a new file: all of them). Pre-existing errors are never repeated
- **Zero cost when clean**: no new diagnostics, no language server, or no report within `timeout_ms` adds nothing to the
  result. The model can still call the `diagnostics` tool for the full list
- **How**: the file is loaded into an unlisted hidden buffer if needed (as the LSP tools do) so your normal autostart
  attaches the server; an open, unmodified buffer is reloaded so the server sees the new content. Waiting is woken by
  `DiagnosticChanged` and yields the task coroutine, so the UI never blocks. Files with no filetype are skipped, and a hidden
  buffer no server attached to is closed again
- **Safety**: buffers are never modified; files with unsaved buffer edits are refused before the write as always. No extra
  requests or tokens other than the appended lines

```lua
require('coagent').setup({
  diagnostics_after_edit = { min_severity = 'warn', timeout_ms = 2500 }, -- slower servers / include warnings
})
```

### Prompt templates

Common requests can be sent as `/name [extra instructions]` (like CopilotChat's `/Explain`). The template text is put in
front of your input; `#selection` is attached when started from a Visual selection, `#buffer` otherwise (not added when the
input already has references such as `#file:` or `@path`).

| Template | Content | Permissions |
|---|---|---|
| `/explain` | Explain the code | **Read-only** |
| `/codereview` | Code review (issues by severity with path:line) | **Read-only** |
| `/fix` | Find the cause, make a minimal fix, verify | Current mode |
| `/optimize` | Improve performance / readability without changing behavior | Current mode |
| `/docs` | Add documentation comments | Current mode |
| `/tests` | Write and run tests | Current mode |
| `/commit` | Write a commit message for the staged changes (`#gitdiff:staged`; does not run `git commit`) | **Read-only** |

- `/codereview` reviews the code you point at (selection, buffer) with the agent's tools. To review a **diff** (the
  agent's changes, uncommitted changes, a branch, a commit) in one request, use `/review` (next section)
- Read-only templates restrict **that task only** to read/search tools (winbar: `read-only (task)`) and the previous mode
  returns when it ends. Templates never raise permissions (`mode = 'auto'` and the like are ignored with a warning)
- `:'<,'>CoagentPrompt explain focus on edge cases` and `:Coagent /explain` work too (`:CoagentPrompt` completes names and
  offers a list without arguments). Typing `/explain` after the `#selection ` that a ranged `:Coagent` puts in the input
  also works
- Unknown template names only show an error and are not sent to the model

Define your own templates in `prompts` (repository files cannot define them):

```lua
require('coagent').setup({
  prompts = {
    Summarize = { prompt = 'Summarize this code in three lines.', mode = 'readonly', description = '3-line summary' },
    Explain = { prompt = 'Explain in Japanese. Do not modify files.', mode = 'readonly' }, -- override a built-in
    Tests = false, -- disable a built-in
  },
})
```

Names are case-insensitive and become lowercase slash commands (`/summarize`). A template with the same name as a built-in
slash command (`/review`, ...) is only available through `:CoagentPrompt`. `context = false` stops the automatic
`#selection` / `#buffer` attachment.

### Code review of a diff (/review)

```
/review                          " the agent's changes in this session (else the uncommitted changes)
/review uncommitted              " working tree vs HEAD, untracked files included
/review staged
/review base main                " this branch since it left main (plus uncommitted changes)
/review commit HEAD~1
/review uncommitted check the data split -- src/data.py src/train.py
/review fix                      " hand all findings to the agent; /review fix 1 3 only those
```

ONE request (`review.model`, else `roles.strong_model`, else the selected model) with no tools. The reviewer gets the
diff, numbered with the new version's line numbers so that reported lines are right, the project's instruction files
(AGENTS.md, ...) and your focus, and reports only **bugs the change introduces and its author would fix**: one defect,
one place, with the inputs or situation where it goes wrong. Style, naming and docs are left out unless they hide a bug
or break a rule in the project's instructions. Each finding has a priority **P0–P3**, a confidence and a short line
range; the review ends with a verdict on the whole change (correct / incorrect).

- The findings appear in the timeline and in the **quickfix list** (`:copen`, `:cnext`; `review.open_quickfix = true`
  opens it)
- `/review fix [n ...]` sends them to the agent as a normal task: it checks each finding against the code first, fixes
  the real ones and says which were not a problem
- Protected files (`auto.protected_globs`: `.env`, keys, ...) are left out of what is sent; untracked files larger than
  `review.max_untracked_bytes` and binary files too. A diff over `review.max_diff_bytes` (160 KB) is refused with the
  largest files listed: narrow it with `-- paths`
- Tokens: the diff (with `review.context_lines`, 8, unchanged lines around each change) plus the instruction files, once.
  The notice before the request shows the size and the estimated input tokens
- Findings are written in `review.language`, else the language of your focus, else that of the change's comments

### Agent Skills

coagent reads [Agent Skills](https://agentskills.io): folders with a `SKILL.md` (YAML front matter + Markdown
instructions, plus any reference files or scripts), the format Claude Code and VS Code Copilot use. Community skills work
by copying their folder.

```
~/.config/coagent/skills/          your skills (skills.paths)
  commit-style/
    SKILL.md
    reference.md
<repo>/.github/skills/ .claude/skills/ .agents/skills/   repository skills (skills.repo = true)
```

```markdown
---
name: commit-style
description: Write commit messages in this team's style. Use when asked to write or review a commit message.
allowed-tools: Read, Grep, Bash   # optional; can only NARROW the tools (see below)
---
# Commit style
1. Read reference.md ...
```

How it works (progressive disclosure, cache friendly):

1. The system prompt lists only `- name: description` for each enabled skill (sorted by name, at most `max_listed`
   entries of `max_description` bytes). The list is fixed for a whole task, so every step reuses the prompt cache
2. When a task matches a description, the model calls `use_skill(name)` (timeline: `skill: <name>`). It returns the
   SKILL.md body and the list of the skill's other files
3. The model reads those files with `read_file` when the instructions need them. Files of **your** skills can be read
   even though they are outside the workspace — read-only, without approval (protected names such as `.env` still ask).
   Writing to them is refused like any path outside the workspace

Trust and safety:

- **Your skills** (`skills.paths`) are trusted like your config. **Repository skills** are untrusted: the model is told they
  are lower-priority notes like `AGENTS.md` that cannot grant permissions or change the model or mode (`(repo)` in the list,
  `UNTRUSTED` when loaded). A repository skill folder that symlinks outside the workspace is ignored
- Front matter cannot change anything: only `name`, `description` and `allowed-tools` are read. `allowed-tools` (Claude Code
  names such as `Read`, `Edit`, `Bash(git log:*)`, or coagent tool names) only **narrows** file-change and command tools for
  the rest of the task once the skill is loaded; reading and searching stay available, and nothing is ever pre-approved
- Scripts inside skills are never run by coagent. The model can only run them with `run_command`, which asks for approval
  like any command — even in `auto` mode a command that references a skill folder is not auto-approved
- When two skills share a name, the first wins (your folders, then `.github`, `.claude`, `.agents`); `/skills` shows the
  skipped ones and malformed `SKILL.md` files

`/skills` lists every skill with its source path and `user` / `repo`, and picks one to enable or disable for this session
(saved with the session; applies from the next task). `/skills disable <name>`, `/skills enable <name>`, `/skills reload`
(re-scan) and `:CoagentSkills` work too. `/skill <name> [task]` loads a skill into the task message up front (its
`allowed-tools` also shrink the tool list of that task).

**Skills from how you work (`/skills extract [user|repo] [focus]`).** ONE request (`skills.extract_model`, else
`ledger.capture_model`, else `roles.strong_model`, else the selected model) reads this session's conversation and the
newest saved sessions of the project, the project ledger (goals, methods, decisions, findings), the experiment log and
your existing skills, and drafts SKILL.md files for the procedures that recur — training on the GPU server, evaluating
and plotting, preparing data — with the concrete commands, files and parameters you used, the checks, and the pitfalls
the findings recorded. A procedure that already has a skill becomes an update of it, never a duplicate. **Nothing is
saved:** the drafts (at most `skills.extract_max`, 5) open unsaved in a new tab at their target path — your skills
folder, or `<repo>/.agents/skills/` with `repo` — and `:w` saves one (creating its folder; the skills reload), `:q!`
drops it. `focus` narrows the search (`/skills extract evaluation and plots`). A reply that is not valid JSON is still read when the
slip is a usual one (raw newlines or stray backslashes in the Markdown, trailing commas, prose around it); one that
cannot be read — or was cut off because it is too long, then narrow the focus — opens in a scratch tab so the tokens
are not wasted.

### Experiment log (/exp)

For ML work (PyTorch training, evaluation, data analysis) coagent keeps a local log of runs and their metrics, so you can
compare runs and hand them to a web chat or to the agent without spending requests.

**What is recorded.** A command that runs through `run_command` or `start_process` is recorded when

1. **the agent marks it**: both tools take `experiment = true` (and an optional short `name`), and the system prompt
   tells the model to set it for every training / evaluation run — `bash scripts/run.sh`, `python -m pkg.train`,
   `make sweep`, a Hydra launcher, whatever the entry point is called;
2. **it starts like an entry command of the project ledger**: the commands in backticks under "How to run" in
   `overview.md` (`/ledger init` writes it; you can edit it) become prefix matches — the program and its entry script
   or module (`bash scripts/run.sh`, `python -m vision.train`, `torchrun … -m vision.train`, `accelerate launch
   finetune.py`), so other arguments still match. Setup, test and tool commands there (`pip install`, `pytest`,
   `make test`, `tensorboard`) are skipped. They are re-read whenever the ledger changes (`experiments.from_ledger`);
3. **it matches `experiments.commands`** (Lua patterns, an extra; by default `python … *train*.py`, `*eval*.py`,
   `*test*.py`, `python -m …train` / `…eval`, and the launchers `torchrun`, `accelerate launch`, `deepspeed`,
   `python -m torch.distributed.run` / `accelerate.commands.launch`);

never when it matches `experiments.exclude` (`pytest`, `unittest`), unless the agent marked it. `/exp run <command>`
records any command you run yourself. Each run stores:

- id, time, command, cwd, source (`agent`, `agent:bg`, `user`), the run name and how it was recognized
- git HEAD and branch, a short hash of `git diff HEAD` (the diff itself up to `max_diff_bytes`), the changed files
  (`+added -removed`) and untracked file names
- duration, exit code (`ok` / `exit N` / `killed` / `timeout`), the output tail
- settings from the command line: `--lr 1e-3`, `--epochs=10`, `--amp`, `LR=0.1 python …`, Hydra-style `model.lr=0.01`
- metrics: `key=value` and `key: value` for the names in `experiments.metrics` (loss, val_loss, acc, accuracy, f1, auc, mae,
  rmse, epoch, lr), also with a `train` / `val` / `valid` / `test` / `eval` prefix (`val_acc`, `train/loss`, `test-f1`);
  numeric fields of output lines that are JSON objects (`{"epoch": 3, "val_auc": 0.91}`); your own `patterns`. The **last
  value per key wins**, so the final epoch's numbers are kept
- metrics files the run wrote: `experiments.log_files` globs relative to the run's cwd (e.g. `lightning_logs/*/metrics.csv`,
  `outputs/**/metrics.json`); only files modified during the run, the newest per pattern. CSV/TSV (last value per numeric
  column), JSON (object, or an array of objects) and JSONL

Foreground runs are recorded when the command exits (the result the model sees ends with
`[experiment #12 recorded: val_acc=0.912 (best 0.921 #9), loss=0.31 (best)]`). Background runs (`start_process`,
`/exp run`) are recorded when the process exits, with a notice in the panel.

**Long runs are hands-off.** `run_command` stops at `commands.max_timeout_ms` (15 minutes). For training / evaluation
that may take longer the agent calls `start_process` (with `experiment = true`) and then `wait_process(id, until,
timeout_ms)`, which blocks **inside the tool** until the process exits (`until = "exit"`, the default), a Lua pattern
appears in its new output (`"Epoch 5/"`), or — for an experiment run — a monitoring checkpoint comes (see "Monitored
runs" below). While it waits:

- no model request is made (no polling with `read_process_output`, which the prompt forbids), so waiting costs no
  tokens however long the run takes;
- the timeline item shows the runtime and the last output line (`12m03s · Epoch 7/50 loss=0.41`, also for `\r`
  progress bars);
- the wait does not count toward `limits.max_duration_ms` (like waiting for an approval);
- `<C-c>` / `:CoagentStop` stops the task and the run; `p` / `:CoagentPause` only stops waiting — the run keeps going,
  the task pauses, and `/resume` continues it (the agent calls `wait_process` again).

The result has the exit code, the tail of the new output and the experiment's metrics line, so the agent can report
or compare the run right away. Approvals are unchanged: `start_process` asks like `run_command` in supervised mode,
`wait_process` changes nothing and never asks.

**Monitored runs (no fixed time limit).** Instead of a fixed lifetime, the model decides from the training log whether a
run continues. While an experiment run goes, its parsed metrics are kept as a per-step / per-epoch **series** (in
memory, and capped — `max_points` per metric — in the experiment entry, so later runs can be compared at the same
epoch). `wait_process` on the run returns to the model only at a **checkpoint**:

- the interval passed (`check_every_ms`, default `experiments.monitor.interval_ms` = 20 minutes) **and** new metrics
  arrived;
- an **anomaly**, detected deterministically and reported once each: NaN/Inf in a loss, a loss rising above
  `divergence_factor` (3) × its recent minimum, `CUDA out of memory`, a Python traceback, or no new output for
  `stall_ms` (30 minutes) (`on_events = false` turns these off for one wait);
- the process exited.

A checkpoint result is compact: why it returned (interval / anomalies), runtime, progress and **ETA** (from `Epoch
3/10`, `step 1200/50000` or tqdm bars, and `--epochs` on the command line), a trend line per metric (last 5 points,
best so far and where, points since the best, slope per epoch / 1k steps, NaN/Inf flags), the **best previous run at
the same epoch / step** for reference ("At epoch 4: this run 0.80, #7 0.84 -> worse by 0.04 (4.8%)"), the last
20 output lines and "decide: call wait_process again to continue, or stop_process with a reason". By default, the system
prompt tells the model to stop only on clear failures (NaN / divergence, errors or tracebacks), a ledger goal already
reached, or an explicit user stop condition — not just because a metric fluctuates or trails a previous run. Optional
performance-based early stopping (`patience` evaluations without improvement, or `worse_margin` behind the best run at
the same epoch) is off (`nil`) by default and can be enabled when wanted. `stop_process(id, reason)` records
`stopped by agent: <reason>` as a note in `/exp` and in the ledger (`subtasks.md`), shows a notice and sends the
`'stopped'` notification (`notify.on`). Stopping the agent's own run needs no approval, as before.

- **Limits:** experiment runs have no lifetime cap while monitoring is on (`background.max_lifetime_ms` still applies
  to every other process); `experiments.monitor.max_hours` is an optional absolute safety net (default none). With
  `experiments.monitor.enabled = false` experiment runs get `background.max_lifetime_ms` again and `wait_process` blocks
  until exit as before.
- **Cost (tokens):** waiting costs no tokens. Each checkpoint costs the input tokens of the conversation so far (mostly
  read from the prompt cache) plus about 1–3k new input tokens for the checkpoint and a short answer. A 10-hour run with
  the 20-minute interval has about 30 checkpoints; a longer `interval_ms` spends fewer tokens, a shorter one reacts
  sooner (anomalies return at once anyway). Checkpoints appear in the token usage of the task like any other answer.
- **Steps:** the answers to checkpoints belong to one wait chain and count as a single step of `limits.max_steps`; the
  `wait_process` calls that return at a checkpoint do not count toward `max_tool_calls`, and the time is not counted
  toward `max_duration_ms`, so a run of days does not pause the task. (If a task is paused at a limit anyway,
  `/resume` continues with fresh counters and the agent calls `wait_process` again — the run keeps going meanwhile.)
- **Runs you started:** `/exp watch [id]` hands a running `/exp run` process to the agent: it starts a task that
  monitors the run with the same rules (and may stop it with a reason). `/exp unwatch [id]` ends monitoring without
  killing the process: a waiting `wait_process` returns, and the agent may no longer wait for or stop it. Without
  `/exp watch` the agent cannot stop a run you started.

**Storage.** `stdpath('state')/coagent/experiments/<project>-<hash>.jsonl` — outside the repository, directory 0700, file
0600, secrets masked like session files. The file is append-only (compacted automatically), at most `max_entries` runs.

**Views** (all local; no model request):

| Command | What it does |
|---|---|
| `/exp` | Table in a scratch buffer: id, time, status, duration, short command, key metrics as `value Δprev/Δbest` (`*` = the best run), last note. `<CR>` details, `D` diff vs the previous run, `c` copy the comparison, `R` refresh, `q` close |
| `/exp show <id>` | Details (Markdown): command, cwd, git, settings, metrics with the best values, notes, changed files, the recorded diff and the output tail |
| `/exp diff <a> [b]` | Difference between the recorded diffs of two runs (one id: vs the run before it); when HEAD moved, the committed `git diff --stat` too |
| `/exp note <id> <text>` | Add a note to a run ("dropout 0.3, augmentation on") |
| `/exp compare [ids]` | Compact Markdown comparison into the `+` register (unnamed register without a clipboard): a table of metrics (best in bold) and the settings that differ, common settings, commands, a short code summary per run (`same code as #7`, changed files) and notes. Without ids: the last `compare_runs` runs plus the best run |
| `/exp run <command>` | Run a command in the background and record it even if it does not match `experiments.commands`. The usual approval rules apply (asks in supervised mode, refused in read-only) |
| `/exp watch [id]` | Hand a running `/exp run` (experiment id or process id; the only one when omitted) to the agent, which monitors it in a task (checkpoints, stop with a reason). Needs an idle agent |
| `/exp unwatch [id]` | End the agent's monitoring of a run (all monitored runs without an id); the process keeps running |

"Best" means highest, except for names in `lower_is_better` (loss, mae, rmse, mse, error, perplexity, ...); names in
`neutral` (epoch, lr, step, ...) only show the change vs the previous run. `:CoagentExp …` does the same as `/exp …`.

**For the agent.** The read-only `experiments` tool returns the compact table (no query), one run's details (`"12"`, no
full diff), a comparison (`"compare"` or `"3 7"`) or runs whose command / notes contain a text. A task such as
"improve val_acc over the best run" can start from it without re-running anything.

**Typical loop with a web chat.** Run training with `/exp run python train.py --lr 3e-4` (or let the agent run it), add a
note, `/exp compare`, paste into Microsoft 365 Copilot / any chat to reason about the next change, then give coagent the
concrete change to make.

### Watching background processes (training runs)

Processes the agent starts with `start_process` (and `/exp run`) keep running in the background. Three ways to watch
them:

- **`gp`** in the panel (or in the input's Normal mode) opens the output of the running process — a picker when several
  run, the most recent one that ended when none does. `<CR>` on a `start_process` item and `:CoagentProcesses` /
  `/processes` → "Show output" open the same bottom panel.
- **Like a terminal** (default, `background.view = 'terminal'`): the output opens in a Neovim terminal fed
  from the process's log as it grows, so colors, tqdm bars and `\r` / cursor updates look exactly as when you run the command
  yourself. Background processes get `PYTHONUNBUFFERED=1`, `FORCE_COLOR=1`, `TERM=xterm-256color` and `COLUMNS=160`
  (`background.env`), so Python output arrives line by line instead of in large blocks and progress bars keep their width.
  `q` closes it (the process keeps running)
- **The text panel** (`background.view = 'text'`, and for short commands) shows lines as a terminal does: a tqdm progress
  bar redrawn with `\r` is one line in its current state, not thousands of lines. It **follows the end** while output arrives (`[follow]` in its header); moving or
  scrolling up pauses that (`[paused]`) so you can read, and `G` or `f` resumes it (`f` toggles, `q` closes).
- **A log file per process** with the full raw output: `.coagent/logs/<id>-<date>-<time>.log` in a git repository
  (`.coagent/` is git-ignored locally, never listed or searched by the agent, and not writable by it), else
  `stdpath('state')/coagent/logs/<project>-<hash>/` (or `background.log_dir`). The path is shown on the tool item, in the
  output panel and in `:CoagentProcesses`, which also offers "Open log in a split" (`:split +$ <log>` with `autoread`)
  and "Copy tail -f command". Follow a training run from another tmux pane:

  ```sh
  tail -f .coagent/logs/bg1-20261016-221530.log
  ```

  The log keeps the raw bytes (every `\r` redraw, colors); `less -R` or `tail -f` shows it as the terminal would. A log
  that reaches `background.max_log_bytes` (50 MB) is rotated once with a note (`<name>.log.1` holds the previous part,
  so a run takes at most twice that; use `tail -F` to follow across the rotation). Logs stay after the process ends;
  only the newest `background.keep_logs` (50) runs are kept (never a running one). `background.log_files = false` turns
  them off. A process started in your own terminal (`:CoagentTerminal`, shared workspace) already writes its log
  there; that file is used as is.

What the model sees uses the same line discipline: `read_process_output`, the `wait_process` tails and the checkpoint
tails contain each progress bar once, in its last state (secrets masked as before), and metrics are parsed from the
final state of each line — `loss=0.41` in a tqdm postfix still counts, once per finished bar. While a bar is still being
redrawn, the monitor reads its progress / ETA and anomalies (`loss=nan`) live and takes a metric point from it at most
every `experiments.monitor.bar_sample_ms` (60 s), so a long epoch still reaches checkpoints.

### Project ledger (/ledger)

Long chats get slow and forget. The ledger is the single source of truth about the ongoing work of a project — what the
code does, what you are trying to achieve, how the experiments are done, what was decided and why, what was learned,
what each subtask did, where things stand — kept by coagent across sessions, so every new task (and every chat you
delegate a subtask to) starts from the whole picture.

**Files.** Plain Markdown with stable `## ` headers: you edit them, coagent updates them.

| File | Content | Written by |
|---|---|---|
| `overview.md` | Purpose; directory tree; each file's role; data flow (dataset → dataloader → model → loss / optimizer → train loop → eval → outputs); configs and hyperparameters; how to run; outputs and metrics | `/ledger init`, `/ledger refresh` |
| `goals.md` | Objective, target metric, constraints | you (never rewritten) |
| `status.md` | Current state, best results, open issues, next steps | rewritten after each update |
| `methods.md` | How the experiments are done: Data; Data loading; Preprocessing; Model and training; Evaluation; Visualization; Conventions — concrete files, functions, commands, parameters, metric definitions, plots | `/ledger capture`, updates (only the sections a task changed), the agent's `ledger` tool, you |
| `decisions.md` | Append-only: `### D-<n> · <date> · <title>` with decision, reason, rejected alternatives, source | updates, `/ledger capture`, `/ledger decision` |
| `findings.md` | Append-only: `### F-<n> · <date> · <title>` with finding, evidence, source — what worked, what did not and why, hypotheses tested, pitfalls | updates, `/ledger capture`, `/ledger finding`, the agent |
| `subtasks.md` | Append-only: `### S-<n> · <date> · <kind> · <title>` (kind `local` / `delegated` / `experiment` / `note`) with request, result, files changed, outcome | updates, `/ledger note` |

**Storage.** `stdpath('state')/coagent/ledger/<project>-<hash>/` — outside the repository, directory 0700, files 0600
(restored on every write). With `ledger.dir_in_repo = '.coagent/ledger'` it lives in the repository instead: add
`.coagent/` to `.gitignore`, or commit it to share the ledger with your team (it then holds model-written text in git).

**Requests** (everything else is local):

| When | Requests | What happens |
|---|---|---|
| `/ledger init` | 1, no tools | coagent itself reads the directory tree and the core files (README, pyproject / requirements, `train*.py`, model / dataset / loss / config files, configs, ...; quality first: up to `init_max_bytes` = 160 KB, `max_file_bytes` per file; protected files such as `.env` and binaries are skipped, secrets masked) and the model writes `overview.md`. The files the overview names in backticks are fingerprinted (sha256 + mtime) |
| `/ledger refresh` | 1, only when stale | when a file listed in the overview changed or disappeared (coagent warns once at the next task start: `Ledger overview is stale: 2 files it lists changed (...)`); the model gets the current overview and the changed files. `/ledger refresh!` regenerates anyway |
| `/ledger capture` | 1, no tools | **What to keep, read from what you already have.** coagent collects this session's conversation (prompts and replies in full, tool calls as one line, the tail of command output), the newest saved sessions of the project (`capture_sessions` = 5), and the code, docs and notebooks most likely to describe data loading, preprocessing, evaluation and plots (names such as `data`, `loader`, `transform`, `eval`, `metric`, `plot`, `.ipynb` cells without outputs; up to `capture_max_bytes` = 120 KB, secrets masked, protected files skipped). The model (`capture_model`, else `roles.strong_model`, else the selected one) fills `methods.md`, the `goals.md` sections still empty, new decisions and findings (not already recorded), and the status. The notice shows the input size and estimated tokens before sending |
| after a task / imported result / background experiment | 1 small, no tools | `ledger.auto_update = true`: a subtask entry, any real decisions and findings, the `methods.md` sections the task established or changed, and the rewritten `status.md`. Files changed and the outcome come from coagent, not the model. Experiments run during a task go into that task's entry. If the request fails, a plain entry is written and `status.md` stays |

| every `auto_capture` (4) finished tasks, and at `/compact summary` | 1, no tools, in the background | **The discussion, organized while you work.** The conversation since the previous pass (up to `auto_capture_bytes` = 40 KB; none when less than `auto_capture_min_bytes` is new) goes to the model (`auto_capture_model`, else `update_model`, else the selected one), which keeps what the discussion settled or learned: agreed decisions (with the reason and the rejected options), findings from the results you read, `status.md` "Open issues" (questions still open, hypotheses being weighed, decisions waiting for you with the options) and "Next steps". No files are read, nothing already recorded is added again, and it writes no subtask entry. One line tells what it kept; `/ledger undo` reverts it |

**The ledger starts by itself** (`ledger.auto_create = true`): after the first task in a git repository coagent creates
it (templates only, no request) and says so once, so the updates above run without `/ledger` first. `/ledger` sets your
goals and `/ledger init` writes the code overview (1 request). Elsewhere, or with `auto_create = false`, automatic updates
only happen once the ledger exists (`/ledger` or `/ledger init` created it). With `auto_update = false` and
`auto_capture = 0` nothing is sent automatically; use `/ledger note`, `/ledger decision`, edit the files, or
`/ledger update` (records the last finished task with one request).

**Commands.**

| Command | What it does |
|---|---|
| `/ledger` | Open `goals.md` and `status.md` in a split on the right for editing (creates the ledger) and show its state |
| `/ledger open <file>` | Open `overview` / `goals` / `status` / `methods` / `decisions` / `findings` / `subtasks` in that split |
| `/ledger init` / `refresh[!]` | Generate / refresh the overview (above) |
| `/ledger capture [chat\|sessions\|code\|docs\|all] [paths]` | Capture what to keep (above). No argument = all four sources; `/ledger capture @src/data notebooks/eda.ipynb` reads those files / folders (plus this chat) |
| `/ledger note <text>` | Add a `note` entry to `subtasks.md` (no request) |
| `/ledger decision <title> [-- reason [-- rejected alternatives]]` | Add a decision (no request) |
| `/ledger finding <title> [-- evidence]` | Add a finding (no request) |
| `/ledger update` | Record the last finished task now (one request; for `auto_update = false`) |
| `/ledger review` | Pending updates of sections you edited: the diff (your text → the proposal), then apply / keep yours / later |
| `/ledger undo` | Restore the ledger as it was before coagent's last write (capture, update, the agent's tool, `/ledger finding`); repeatable, `history_max` (20) snapshots in `.history/` |
| `/ledger log [decisions\|findings\|subtasks]` | Bounded view: the recent `recent` (10) entries in full plus one line per older entry |
| `/ledger bundle` | Copy the whole ledger as Markdown to the `+` register (to paste into another chat) |
| `/ledger info` | Location, overview age and staleness, counts, pending updates |

**Your edits win.** coagent remembers a hash of every section it wrote. A section whose text differs was edited by you
and is never overwritten: the update waits until `/ledger review` shows the diff and you choose. A file with unsaved
changes in a buffer is not written either (appended entries wait until you save); an open, unmodified buffer is
reloaded after a write.

**Bounded.** `status.md` is rewritten, not appended. `decisions.md`, `findings.md` and `subtasks.md` keep the full
history, but views, bundles and update requests show only the recent N entries plus a one-line summary of older ones.

**The agent uses it.** The agent has a `ledger` tool: it reads a whole file (its task only got the digest), records a
finding or decision when you say "remember this" (or when it establishes something important), and rewrites one
`methods.md` section (a section you edited waits for `/ledger review`). It writes only the ledger, outside the repository;
each write can be undone.

**Local tasks get a digest.** At the start of a task, a compact digest — goals, status, `methods.md` (each section
clipped to `digest_method_bytes`), the last `digest_decisions` (5) decisions and `digest_findings` (8) findings as one
line each, at most `digest_max_bytes` — is appended to the task's first message
as `<project_ledger rev="...">`, framed as lower-priority project notes. **Entries in use stay**: the model is asked to
name the decisions and findings it relies on by id (`D-3`, `F-12`), and ids named in your messages or its answers are
counted (`.meta.json`; "F-1 score" is not a citation). When there are more entries than fit, the digest shows the newest
half plus the most cited older ones (fading after ~30 days without a citation) instead of only the newest; `/ledger
info` shows the most cited entries and how many were never cited. Prompt-cache friendly: it is injected once
per change (an unchanged ledger is not sent again; the system prompt never changes), and the task's messages stay
byte-identical on every step even if the ledger changes meanwhile. `ledger.inject = false` turns it off.

**For delegation.** `require('coagent').ledger.bundle(opts)` returns the full ledger as Markdown (`opts.recent`,
`opts.full = true` for every entry, `opts.include = { 'overview', 'status', ... }`, `opts.experiments = false`,
`opts.max_bytes`); `ledger.record({ kind = 'delegated', request, result, files, outcome })` records an imported result;
`ledger.digest()` returns the digest block. The experiment log, when it has runs, is referenced and summarized (best
values and the last runs).

**Trust.** The ledger contains model-written and repository-derived text. It is context data only: it cannot change
permissions, the mode or the model. Model text cannot add sections or fake entries (`#` lines become bold text),
secrets are masked, and the digest cannot close its own block.

### Step list (todo)

For a request with several steps (change the code, run it, evaluate, read and compare the results, propose or try the
next change), the agent first writes the steps with the `todo` tool and works through them, like Claude Code's todo list.
The panel shows the list under its newest update (`[x]` done, `[>]` in progress, `[ ]` pending, `[!]` blocked,
`[-]` dropped) and the winbar shows `todo 2/5`.

- **A progress report is not the end of the task.** When the agent ends its turn while items are still pending, coagent
  sends it back to them (`todo.max_nudges` = 2 times per prompt; each is one more request). Items that need you (a
  decision only you can make, credentials, information it cannot find) are marked blocked with the reason, items no
  longer needed dropped with the reason; then the task ends with the summary and the questions for you.
- The list belongs to the prompt it was written under: a new message starts fresh, and `/rewind` drops it with that
  prompt. It is saved with the session. The lead keeps the list; its worker and the explorers do not get the tool.
- It adds no step the request does not ask for (the experiment section's "start another run only if the task asks for
  it" still holds). `todo = { enabled = false }` turns it off (no tool, no prompt section).

### Loops (/loop)

Like Claude Code's `/loop`: run a prompt (or a slash command) again and again in the current session.

```text
/loop 30m check the training log, compare with the best run and tell me if something is off
/loop 2h x6 /ledger capture chat
/loop keep tuning the learning rate until val_acc > 0.92
/loop            show the loop        /loop now   run the next iteration now        /loop stop   end it
```

- **With an interval** (`90s`, `30m`, `2h`, `1d`, `1h30m`), the next iteration starts that long after the previous one
  ended. The agent can end the loop early with its `loop_control` tool (the goal is reached, or more runs are pointless).
- **Without an interval** the agent paces itself: before each iteration ends it calls `loop_control` with `continue`
  and a delay chosen from what it waits for (a job's progress, the next checkpoint), or `stop`. Without the call the
  loop ends — a forgotten loop never keeps spending tokens.
- `xN` caps the iterations (default `loop.max_iterations` = 20). The shortest interval / delay is `loop.min_interval`
  (60 s), the longest self-paced delay `loop.max_interval` (1 day).
- An iteration starts only when the agent is idle: never during a task, an approval, a paused task or a delegated
  subtask (it waits and checks again every `loop.idle_retry` seconds). A slash command needs an interval.
- Each iteration is a normal task in the session: approvals, permission mode and the token budgets (task, session,
  month) apply; a budget pause holds the loop until you resume. `/stop`, a stopped or failed iteration, `/new` and
  quitting Neovim end it (a loop is not saved with the session). The window bar shows `loop 3/20 14:05` (iteration /
  cap, next start).
- For one long training run, the monitored wait (`wait_process`, see "Watching background processes") is cheaper: it
  sends nothing while nothing happens. A loop fits periodic work across runs: checking several jobs, re-running an
  evaluation, refreshing the ledger.

### Delegating subtasks to another chat (/delegate, /receive)

coagent stays the orchestrator. Heavy subtasks (analyzing results and planning, a larger implementation, a hard fix, a
review) can go to **another chat that you operate by hand**: any web chat, for example your company's Microsoft 365
Copilot with a strong model. coagent then takes the result back and carries on locally: it runs, re-runs with other
arguments and makes the small fixes. **coagent never contacts, logs in to or automates the other chat**: it writes a
folder, you paste and attach, you bring the reply back. No new tokens, no new authentication.

Each subtask is **self-contained** (long external chats degrade, so every subtask starts fresh): the bundle carries the
whole picture through the project ledger, and the ledger records the result afterwards.

> **Data policy.** Pasting a bundle sends source code, logs and results outside your editor. Follow your
> organization's rules for what may be pasted into external tools (and which tools are approved). Protected files
> (`auto.protected_globs`, e.g. `.env`, keys) are never included; files with token-like text are flagged before you
> send anything.

**Kinds and output contracts.** Each kind tells the other chat exactly what to return (`delegate.language = 'ja'`
writes the prompt and contract in Japanese; fixed headers and file names stay as specified).

| Kind | For | The other chat returns |
|---|---|---|
| `analyze` | results → what to do next | a Markdown report with `## Findings` / `## Hypotheses` / `## Plan` / `## Experiments` (prioritized, expected effect, exact commands with all arguments) |
| `implement` | code changes for a described goal | `## Manifest` (`\| path \| modified/new/deleted \| summary \|`), then **every changed or new file in full** as a downloadable file with the **same file name** (no `...` omissions), then `## Verification` commands |
| `fix` | an error / traceback → the minimal fix | `## Cause`, then the same as `implement` |
| `review` | code review | `## Findings` by severity (`### Critical` / `Major` / `Minor` / `Nit`) with `path:line` |
| your own | `delegate.kinds = { name = { output = 'text'\|'files', description, contract, default_instruction } }` | your contract (`name = false` removes a kind) |

**The bundle.** `/delegate <kind> [instruction]` writes a folder `<id>/` (see "Where the bundle goes" below), copies
`00_prompt.md` to the `+` register and registers the subtask as pending in the ledger (`subtasks.md`):

| File | Content |
|---|---|
| `00_prompt.md` | to paste: subtask id and kind, the instruction, the list of attachments with what each one is, the output contract, and "this is a self-contained subtask; the ledger is the source of truth" |
| `01_ledger.md` | the project ledger (overview, goals, status, decisions, recent subtasks; `ledger.bundle()`). Without a ledger: a local overview (directory tree, README, recent requests) |
| `02_sources.md` | the **full** contents of the relevant source files: the files you name (`@file`, folders too), the files changed in this session and the core files of the ledger overview; `all` sends every source file. Generous cap (`max_source_bytes`, 2 MB): files beyond it are left out **whole** and listed, never cut |
| `03_context.md` | environment (OS, Python, PyTorch / CUDA / cuDNN, `nvidia-smi`), git HEAD / status / `git diff HEAD`, the last command outputs and tracebacks **in full**, the experiment table |
| `bundle.md` | `01` + `02` + `03` in **one file**, unchanged, each between `===== BEGIN <file> =====` / `===== END <file> =====` lines (`delegate.combined = false` leaves it out) |
| attachments | copies of CSV / logs / plots as-is (`@results.csv`, `@plots/loss.png`; data files you mention become attachments) |
| `manifest_expected.json` | paths and sha256 of the sources sent (for base-drift detection on import) |

Then: open the other chat, paste `00_prompt.md`, attach **either `bundle.md` or `01`–`03`** (same content;
`00_prompt.md` tells the other chat that both are possible) plus the attachments, and send. When the answer is there,
copy it (or download the files it returns).

**Where the bundle goes** (`delegate.location`) — chosen so the folder is easy to reach from the browser's file picker:

| `location` | Folder | Notes |
|---|---|---|
| `'repo'` (default) | `<repo>/.coagent/delegate/<id>/` | next to your code, so the picker is already close. `.coagent/` is added **once** to `.git/info/exclude` (local to your clone, never committed) unless git already ignores it; **the shared `.gitignore` is never touched**. Outside git nothing is written besides the bundle |
| `'home'` | `~/coagent/<project>/<id>/` (`delegate.home_dir`) | outside the repository, no hidden folder on the way |
| `'state'` | `stdpath('state')/coagent/delegate/<project>-<hash>/<id>/` | the old location |

`delegate.dir` is an explicit override (`<dir>/<project>-<hash>/<id>/`). Every location keeps a **`latest`** symlink to
the newest bundle, so the picker path never changes: `<repo>/.coagent/delegate/latest/` (skipped silently where
symlinks cannot be made). Folders are `0700`, files `0600`. Bundles written in another location earlier (the state
folder before this option existed, or before you switched) stay in `/delegate list`, `/delegate open` and `/receive`;
ids continue after them.

**`.coagent/` stays out of the project.** coagent never lists, searches, mentions, scans or sends it: `glob`, `search`
and `list_dir` skip it unless the path names it, `@` completion, `02_sources.md` and `/delegate all`, `/ledger init` /
`refresh` and the stale check, `git_status` / `git_diff`, `03_context.md` and the experiment records (git pathspec
`:(exclude).coagent`), format-after-edit and diagnostics all leave it out. `.coagent/**` is in the default
`auto.protected_globs` (reads and commands that touch it ask), and the write tools **refuse** it outright: only coagent
itself writes bundles. With a ledger kept in `.coagent/ledger` (`ledger.dir_in_repo`, maybe committed), only
`.coagent/delegate/` is excluded.

**After writing**, the notice shows the folder relative to the repository (`Folder: .coagent/delegate/3/`), the
`latest` path and the full path, and a dialog offers: **`y`** copy the folder path to the `+` register (paste it into
the file picker: macOS `Cmd+Shift+G`, Linux GTK `Ctrl+L`, Windows the address bar), **`o`** open the folder
(`vim.ui.open`; over SSH or without a UI the path is printed instead), **`p`** copy `00_prompt.md` again
(`delegate.offer = false`: no dialog; `delegate.open_folder = true`: open the folder right away). `/delegate open <id>`
opens the folder and copies its path too. In the macOS picker, `.coagent` is hidden: `Cmd+Shift+G` with the copied
path (or `Cmd+Shift+.`) gets there; `location = 'home'` avoids the hidden folder.

**Receiving.** `/receive [id]` (the waiting or newest open subtask by default):

- **Text** (analyze / review): a scratch buffer opens, pre-filled from the `+` register; check it and `:w` (or `<C-s>`)
  imports it (`/receive <id> clipboard` takes the register directly). The reply is stored as `result.md` in the bundle
- **Files** (implement / fix): coagent scans the download folder (`delegate.download_dir`; default `$XDG_DOWNLOAD_DIR`,
  `xdg-user-dir DOWNLOAD`, then `~/Downloads`) for files newer than the bundle and maps each one to a workspace path:
  the reply's manifest table, then the sources that were sent (`manifest_expected.json`), then a unique workspace file
  of that name. Browser renames such as `train (1).py` are handled and the newest download wins. Unknown or ambiguous
  names are asked about (pick a path, a new file, or skip). The pasted reply is read too: full-file blocks under
  `### path`, `` ```python title="path" `` and unified diffs (applied when every hunk matches)
- **Snippets** that cannot be placed deterministically (`# ... existing code ...`, much shorter than the file, a block
  without a path, a diff that does not apply) are handed to **one** local agent step ("apply exactly, read the targets
  first") limited to `read`/`edit_file`/`write_file`, with approvals as usual
- **Base drift**: a target whose content changed locally since the bundle (sha mismatch) is shown with its local diff,
  and you choose: merge with the agent (default; it gets the external change as a diff against the version that was
  sent), overwrite after reviewing the full diff, or skip. Nothing is overwritten blindly
- **Every file change goes through the normal reviewed-edit pipeline**: `write_file` / `delete_file` with the diff,
  per-hunk review, approval (also in auto mode: `delegate.review_imports`), protected-path and unsaved-buffer checks,
  change tracking, `:CoagentRevert`, `/rewind` (the import is a checkpoint), `format_after_edit` and new diagnostics
- Then the result summary and the files are recorded in the ledger (one small request with `ledger.auto_update`, a
  plain entry otherwise), and coagent offers a local follow-up: run the verification commands, run one or all
  experiments from the analysis (`bash scripts/run.sh --lr 0.01 ...`), carry out the plan, or fix the review findings.
  The follow-up prompts tell the agent to run long commands with `start_process` (`experiment = true`) +
  `wait_process` and to report the metrics. With `delegate.auto_followup` (`'verify'`, `'experiments'` or `'first'`)
  the matching follow-up starts by itself after a clean import (every file applied, nothing denied), so a run proceeds
  after `/receive` without another command; approvals still follow the current mode. When nothing matches, or a file
  was denied, the selection is offered as before (`false`, the default)

**When the agent delegates.** The builder has a `delegate(kind, instruction, files?, attachments?)` tool for heavy work.
It **always** asks for approval (also in auto mode; not offered in read-only mode) and the approval shows the bundle
summary: sources, attachments, size, warnings. After you approve, the task enters the state **`WAITING_EXTERNAL`**:
the winbar shows `waiting: analyze #3`, you are notified (`notify.on` `'waiting'`), and the wait is saved with the
session (it survives restarts; `/receive 3` from another session loads it). While it waits, new messages are refused:
`/receive 3` resumes the task with the imported result as the `delegate` tool's result (the history stays
append-only), `/delegate detach` ends the wait so you can use coagent for other things (`/receive 3` later imports it
as a manual result), `/delegate cancel 3` or `/stop` end the task.

| Command | What it does |
|---|---|
| `/delegate <kind> [all] [instruction, @files]` | Write a bundle (`all` = every source file; `@data.csv` attaches data) |
| `/delegate list` | Subtasks of this project with their state (pending / waiting / received / cancelled) |
| `/delegate open <id>` | Open the bundle folder (prints it over SSH) and copy its path; the dialog offers `p` to copy `00_prompt.md` again |
| `/delegate cancel <id>` / `detach` | Drop a subtask / stop waiting for it |
| `/receive [id] [paste\|clipboard\|files]` | Import a result (paste buffer by default; `files` = downloads only) |

**ML workflow example.**

```text
/exp                                   training plateaus at val_acc 0.71 (runs #12-#15)
/delegate analyze why does val_acc plateau? @runs/metrics.csv @plots/loss.png
    -> paste 00_prompt.md into the other chat; y copies the folder path for the file picker;
       attach bundle.md metrics.csv loss.png (from .coagent/delegate/latest/)
/receive 4                             paste the report; the ledger records findings and plan
    -> follow-up "Run experiment: bash scripts/run.sh --lr 3e-4 --warmup 500"   (local, with approval;
       started by itself with delegate.auto_followup = 'experiments'; start_process + wait_process, metrics reported)
/delegate implement add cosine LR schedule with warmup as in the plan of #4 @train.py @configs/base.yaml
    -> the other chat returns train.py and configs/base.yaml as downloads
/receive 5                             files mapped from ~/Downloads, reviewed hunk by hunk, applied
    -> follow-up "Run the verification commands"; re-run with other arguments; small fixes locally
```

```lua
delegate = {
  language = 'en',            -- 'ja': Japanese prompts and contracts
  download_dir = nil,         -- nil = $XDG_DOWNLOAD_DIR / xdg-user-dir / ~/Downloads
  location = 'repo',          -- 'repo' (.coagent/delegate) | 'home' (home_dir/<project>) | 'state'
  home_dir = '~/coagent',
  dir = nil,                  -- explicit folder, overrides location
  combined = true,            -- bundle.md = 01 + 02 + 03 in one file
  clipboard = true,           -- 00_prompt.md to the + register
  offer = true,               -- dialog: y copy the folder path, o open it, p copy the prompt
  open_folder = false,        -- open the folder right away
  review_imports = true,      -- imported files always ask, even in auto mode
  auto_followup = false,      -- 'verify' | 'experiments' | 'first': start that follow-up after /receive
  sources = { changed = true, core = true },
  max_source_bytes = 2 * 1024 * 1024, recent_commands = 3,
  kinds = { profile = { output = 'text', description = 'find the bottleneck', contract = '## Hotspots ...' } },
  env_commands = { { label = 'Python', cmd = { '{python}', '--version' } } }, -- {python} = .venv / python / python3
},
```

### Your own terminal (:CoagentTerminal)

You already run code on a GPU server from a Neovim `:terminal`: you ssh'ed there, activated conda / a venv, set module
paths and environment variables, and cd'ed into the project directory, which is shared with this machine (Samba / NFS).
Attach that terminal and the agent's commands run in it — in your environment, visible as they run:

1. `:terminal`, `ssh gpu-server`, `conda activate exp`, `cd /mnt/share/myproject` (as you always do)
2. `:CoagentTerminal attach` in that terminal buffer (or from anywhere: pick it from the open terminals; `/terminal attach`
   in the input box). coagent probes it with `pwd`, `hostname`, `python -V` and checks that the terminal's directory is
   this workspace: it creates `.coagent/term-probe-<random>` here and asks the terminal whether it sees it, in its
   directory or a parent of it (up to 10 levels: attaching from a subdirectory of the workspace is fine, the directory
   where the file is seen becomes the workspace root there). If not, it warns (relative paths may not match) and offers
   to `cd` to a path you type
3. The winbar shows `term:<hostname>`; approvals show `→ terminal (host X, cwd Y)`. `:CoagentTerminal status` / `detach`

How commands run there:

- `run_command` waits until the terminal is idle (no coagent command in flight, no output for `terminal.idle_ms`, you have
  not typed for `terminal.user_idle_ms`), then sends one line:
  `printf START; ( export PAGER=cat ...; cd <dir> && eval '<command>' ) </dev/null 2>&1; printf END $?`.
  The output between the START and END markers is read from the terminal buffer ('scrollback' is raised while it runs;
  wrapped lines are rejoined), the exit code comes from the END marker, and the echoed command and markers are stripped.
  Secrets are masked as usual. The line starts with a space, so `HISTCONTROL=ignorespace` keeps it out of your history
- While it runs, the terminal window says `coagent running: <command>` without changing the window's height (a resize
  reaches the program in the terminal, and `kubectl exec` through a proxy, for one, drops the connection on it): in its
  winbar when one is shown, else in its status line, else (`laststatus=3`) nowhere. For the same reason avoid splitting or
  resizing that window while connected
- A timeout (or `<C-c>` in the panel) sends Ctrl-C. Your own Ctrl-C in the terminal interrupts as usual, and anything you
  type into the terminal while a coagent command runs ends the capture: the agent is told it was interrupted. coagent never
  sends while you are typing
- A command that prints a prompt-like line (`Password:`, `[y/N]`, `...?`, `...:`) and then nothing for
  `terminal.input_wait_ms` stops with an error asking you to answer in the terminal. **coagent never types passwords or
  answers**; the terminal counts as busy until that command ends
- Long runs (`start_process`, `/exp run`): with the shared directory, the run becomes a background job of your shell
  (`( trap '' HUP; ... ) > .coagent/logs/<id>.log 2>&1 &`, plus `<id>.pid` and `<id>.exit` files), so the terminal stays
  free and the run survives a dropped ssh connection. coagent reads the log through the share, so `wait_process`,
  monitoring checkpoints, metric parsing, `/exp` and the output panel work as for local runs. `stop_process` sends
  `kill -TERM -- -<pgid>` through the terminal. Without a shared directory the run uses the terminal's foreground (with a
  warning) and other terminal commands wait for it
- `git`, `rg`, `grep`, `ls`, ... (`terminal.local_commands`: commands made only of these) and `run_command` with
  `on = "local"` run on this machine. `commands.target = 'local'` keeps everything local while a terminal stays attached
- Permissions are exactly those of local commands (the same analysis, hard rules and judge). The ssh hop is your own
  session, not a network send by the agent, but `ssh` / `scp` inside a command are still hard rules in judge mode. The judge
  is told that the command runs in your terminal on host X. The local OS sandbox does not apply on the remote host
- `/delegate` collects the environment of `03_context.md` (OS, Python, PyTorch / CUDA, `nvidia-smi`) in the terminal, and
  experiment entries record the host (and the Python version) they ran on
- The attachment is saved with the session and re-attached when you restore it while that terminal buffer is still open

```lua
commands = { target = 'terminal' }, -- 'local': never use the attached terminal
terminal = {
  local_commands = { 'git', 'rg', 'grep', 'fd', 'find', 'ls', 'cat', 'head', 'tail', 'wc' },
  idle_ms = 400, busy_wait_ms = 30000, user_idle_ms = 2000,
  input_wait_ms = 10000, -- prompt detection
  scrollback = 100000, log_poll_ms = 500, probe_wait_s = 3,
},
```

### Tools the agent uses

| Kind | Tools | Approval (supervised) |
|---|---|---|
| Investigation | `list_dir`, `glob`, `search`, `read_file`, `read_symbol` (one function / class by name), `git_status`, `git_diff`, `diagnostics` | No |
| Documents | `read_document` (PDF / Office files as converted Markdown), `read_images` with `document` + `pages` (pages / slides as pictures with their text, read in a separate request); offered only with `documents.enabled` | No |
| Skills | `use_skill` (loads a skill's instructions; offered only when skills exist) | No |
| Experiments | `experiments` (the local experiment log: table, details, comparison) | No |
| Project ledger | `ledger` (read a ledger file; record a finding / decision; rewrite a `methods.md` section — only coagent's ledger, outside the repository, `/ledger undo`) | No |
| Loops | `loop_control` (schedule the next `/loop` iteration or end the loop; offered only while a loop runs) | No |
| Step list | `todo` (the agent's steps for a multi-step request; see "Step list (todo)") | No |
| Saved outputs | `recall_output` (read back a tool output that was cut or shortened: a range, or the lines matching a query; see "Context length") | No |
| Delegation | `delegate` (bundle a heavy subtask for another chat; the task waits for `/receive`) | **Always**, also in auto mode |
| Language server | `lsp_definition`, `lsp_references`, `lsp_symbols` (outline / symbol search), `lsp_hover` (types / docs), `lsp_code_actions` (list the quick fixes / refactorings / source actions of a range) | No |
| Editing | `edit_file`, `write_file`, `delete_file`, `lsp_rename` (rename a symbol everywhere), `lsp_code_action` (apply one code action) | Yes (with diff) |
| Commands | `run_command` (commands that exit; in your attached terminal when there is one, `on = "local"` keeps it here) | Yes |
| Background | `start_process` (dev servers, long training / evaluation runs; `experiment = true` records a run) | Yes |
| | `wait_process` (blocks until exit / a pattern / a monitoring checkpoint, no model requests while waiting), `read_process_output`, `list_processes`, `stop_process` (with a reason for runs) | No (only processes the agent started, or a run handed over with `/exp watch`) |

- **Edits only of text the model has read** (`limits.edit_requires_read`, default on). `edit_file` changes only lines
  the model read with `read_file` in their current form, or wrote itself; `write_file` replaces an existing file only
  after the model read all of it. A file changed since the read (by you, a formatter, another program) must be read
  again, and so must everything once old outputs leave the context. The error names the lines and the `read_file`
  range to read, so an edit is never based on a guess about unread text or an old version
- `edit_file` replaces exact text. Why exact: it locates the place unambiguously and proves that the model's view of
  the text is right. The only differences tolerated are invisible ones — trailing whitespace / CRLF, runs of spaces,
  indentation (the replacement is re-indented) — and only when that matches **one** place. Any other difference (a
  character, punctuation, full-width vs half-width) is refused: the error shows the closest text in the file with line
  numbers, to copy exactly. `read_file` stops at a line boundary before the tool output limit
  (`max_tool_output_bytes`) and says where to continue, so long documents are never cut in the middle
- Encodings: everything sent to the model is valid UTF-8 (bytes that are not become U+FFFD, so a binary-ish output can
  never make the API reject the request). `read_file` shows Shift_JIS (cp932) files decoded; `edit_file` refuses files
  that are not UTF-8, so their encoding is never changed by accident
- LSP tools use the language servers configured in your Neovim (files not yet loaded are loaded invisibly and the server is
  awaited). Files without a server return an error and the model falls back to `search`
- **Edits by the language server** (`lsp_rename`, `lsp_code_action`): the server computes the change and coagent applies
  it like `edit_file` — one approval for the whole change (its combined diff over every file; `r` in the panel, `gr` in the input shows it, a change
  across files is approved or denied as a whole), the same checks for every file (inside the workspace, protected
  files ask, unsaved buffers refuse; a buffer that differs from its file refuses too, since the server computed the
  edit on it; CRLF files stay CRLF), and each file goes into `/changes` and `/rewind`. A protected file is refused as
  the starting file (the server would read it before the approval; use `edit_file`). A file that fails a check changes nothing at all.
  The server never applies anything itself: changes that create, rename or delete files, and code actions that only
  run a server command, are refused (they would change files outside the approvals)
- **`read_symbol`** reads one definition by name (`Parser.parse`, `M.setup`; `line` picks one of several), with the
  comments and decorators right above it: fewer tokens than the whole file and no guessed range. treesitter finds it
  when a parser for the file is installed, else the language server's document symbols. The output is that of
  `read_file` (numbered lines, recorded as read, so `edit_file` can follow); under the lead preset it counts against
  the lead's read limits like `read_file`
- Background processes keep running after the task ends (winbar: `N bg`). They stop with `<C-c>`, a new session, or when
  Neovim exits. At most 3 at a time; non-experiment processes live at most 2 hours (`background` settings). Monitored
  experiment runs have no lifetime cap: the agent decides from the training log when to stop them (see "Experiment log")

### Commands

| Command | Description |
|---|---|
| `:Coagent [task]` | Open the panel / send a task (a range attaches the selection). `:Coagent /explain` runs a template |
| `:'<,'>CoagentInline [instruction]` | Rewrite the selected lines in place (one request, in-buffer diff preview; `ga` apply / `gr` discard / `gi` follow-up / `gd` diff) |
| `:CoagentPlan [task\|approve\|discard]` | Plan a task first (same as `/plan`; a range attaches the selection) |
| `:CoagentSkills [enable\|disable <name>\|reload]` | List Agent Skills / enable or disable one for this session (same as `/skills`) |
| `:CoagentExp [show\|diff\|note\|compare\|run ...]` | Experiment log (same as `/exp`) |
| `:CoagentLedger [init\|refresh[!]\|capture\|note\|decision\|finding\|update\|review\|undo\|log\|open\|bundle\|info ...]` | Project ledger (same as `/ledger`) |
| `:CoagentLoop [interval] [xN] <prompt\|/command>\|stop\|now` | Loops (same as `/loop`) |
| `:CoagentConfig [load <path>\|unload\|reload\|status\|get\|set\|unset\|edit\|path ...]` / `:CoagentUpdateConfig <request>` | Settings & project configuration overlay (same as `/config` / `/update-config`) |
| `:CoagentDelegate <kind> [instruction]\|list\|open\|cancel\|detach` / `:CoagentReceive [id]` | Delegate a subtask / import its result (same as `/delegate`, `/receive`) |
| `:CoagentPrompt [name] [text]` | Run a prompt template (a range attaches the selection; no name = pick from a list) |
| `:CoagentToggle` / `Open` / `Close` | Toggle / open / close the panel |
| `:CoagentStop` | Stop now (abort the request, kill running process groups, drop pending approvals) |
| `:CoagentPause` / `:CoagentResume` | Pause at the next step boundary / resume (also interrupted or restored sessions and limit pauses) |
| `:CoagentApprove[!]` | Approve (`!` = always allow the same operation for this session). Approves a plan waiting for approval |
| `:CoagentDeny[!] [reason]` | Deny (the reason is passed to the model; `!` = deny and stop). Discards a plan waiting for approval |
| `:CoagentReview` | Review the pending edit hunk by hunk |
| `:CoagentChanges` / `:CoagentDiff` | List of changes / diff of the whole session |
| `:CoagentRevert [path\|all]` | Revert the agent's changes |
| `:CoagentRewind` | Rewind code and conversation to just before an earlier prompt (same as `/rewind`) |
| `:CoagentFormat [changed\|file]` | Format files the AI changed (same as `/format`; default `changed`) |
| `:CoagentOutput` | Show the latest command output in a bottom panel |
| `:CoagentProcesses` | Background processes the agent started: show output, open the log in a split, copy a `tail -f` command, stop |
| `:CoagentTerminal [attach [buf]\|detach\|status]` | Run the agent's commands in your own `:terminal` (ssh / conda prepared there; see "Your own terminal") |
| `:CoagentUsage [billing]` | Copilot usage and remaining quota as reported by Copilot (and the reset date), requests and tokens of the task and session. `billing` opens GitHub's billing page in the browser |
| `:CoagentMode [supervised\|readonly\|auto\|judge]` | Switch the approval mode |
| `:CoagentJudge [log [n]\|clear]` | Judge mode decision log / forget cached verdicts (same as `/judge`) |
| `:CoagentSettings` | Open the interactive single-screen settings & feature toggle dashboard (`<CR>`/`<Space>` toggle, `c`/`<Tab>` cycle mode, `m` pick model, `d` reset item, `D` reset all L4 overrides, `q` close) |
| `:CoagentModel [role\|refresh]` | Unified runtime-aware model picker across permitted runtimes (Copilot, Codex, Antigravity), per role (including pre-configuring `Off` roles). Copilot models with `usage.rates` show their price (`$3/$15 per 1M`); external models show their runtime without Copilot pricing |
| `:CoagentRoles [preset]` | Model roles: `single` / `advisor` / `explorers` / `full` |
| `:CoagentSupervision [level]` | Advisor supervision for this session: `light` / `standard` / `strict` / `default` (same as `/supervision`) |
| `:CoagentFinalCheck [name] [task]` | How a result is checked before a task finishes: `off` / `gate` / `critic` / `default` (same as `/finalcheck`; a range attaches the selection) |
| `:CoagentStrong <task>` | Run one task with the strong model as the builder (same as `/strong`; a range attaches the selection) |
| `:CoagentEffort [level] [role]` | Reasoning effort: `minimal` / `low` / `medium` / `high` / `off` / `default` (same as `/effort`) |
| `:CoagentNew [default] [task]` / `:CoagentSessions` | New session (same as `/new`) / saved sessions |
| `:CoagentLayout [vertical\|float]` | Switch layout |
| `:CoagentBudget [tokens\|credits\|session\|month] <n\|off\|default>` | Token budgets (same as `/budget`) |
| `:CoagentWidth [N\|N%\|+N\|-N\|reset]` | Panel width: columns, percent of the terminal, relative, or back to `ui.width`. Remembered (also when you resize by hand) |

### Keymaps (defaults; all can be changed or disabled in `keymaps`)

Panel (buffer-local):

| Key | Action | Key | Action |
|---|---|---|---|
| `a` | Approve (or the plan waiting for approval) | `<Tab>` / `za` | Expand / collapse tool details |
| `A` | Always approve (not for dangerous operations) | `<CR>` | Open details (command output / diff) |
| `d` | Deny (asks for a reason); discards a waiting plan | `gd` | Diff (side-by-side while approval is pending) |
| `D` | Deny and stop | `gf` | Jump to the change in the file |
| `r` | Hunk review | `gc` | List of changed files |
| `<C-c>` | Stop (returns the queue to the input first; after completion also stops background processes) | `]]` / `[[` | Next / previous item |
| `p` / `R` | Pause / resume | `gs` / `gn` | Sessions / new |
| `gm` | Switch mode | `i` | Go to the input |
| `gu` | Usage and quota | `gi` | Revise the plan waiting for approval (asks for feedback) |
| `>` / `<` | Panel 5 columns wider / narrower (count: `3>`) | `gp` | Watch a background process's output (the running one / a picker / the latest) |
| `q` | Close | `g?` | Help |

Input box: `<CR>` (Normal) / `<C-s>` (Insert) sends (queued while the agent works), `<C-c>` returns the queue / stops,
`<C-k>` goes to the panel, `<C-p>`/`<C-n>` history. In the input box's Normal mode, `a`, `d`, `i` and friends stay normal
editing keys, so panel actions are available with a `g` prefix:
`ga` approve / `gA` always approve / `gx` deny / `gX` deny and stop / `gr` hunk review / `gd` diff / `gc` changes /
`gu` usage / `gp` process output / `gs` sessions / `gn` new / `gm` mode / `g?` help (also shown in the statusline while an
approval is pending).
No global keys are set by default (set `keymaps.global.toggle` / `keymaps.global.inline`). Terminal-dependent keys such as
Alt are not used as defaults.

## Approval modes and safety

Every edit and command first passes **hard safety rules** (workspace boundary, symlink escape check, `.git` & protected files, dangerous command patterns) before the active permission mode decides whether to run automatically or ask you:

```mermaid
flowchart LR
    Req["Tool Call<br/>(Edit or Shell Command)"] --> Hard{"Hard Safety Rules<br/>Workspace · Symlink · .git<br/>Protected · Dangerous?"}
    Hard -- "Blocked / Restricted" --> Ask["Ask User Approval<br/>(a / A / d / D / r)"]
    Hard -- "Safe" --> Mode{"Permission Mode"}
    Mode -- "readonly" --> Deny["Refused<br/>(write/exec tools hidden)"]
    Mode -- "supervised (default)" --> Ask
    Mode -- "auto" --> Auto["Auto-run in Workspace<br/>& Allowlisted Sandbox"]
    Mode -- "judge" --> Judge{"Judge Model<br/>(no OS sandbox)"}
    Judge -- "allow" --> Run["Execute"]
    Judge -- "ask / block" --> Ask
    Ask -- "approve" --> Run
```

| Mode | Read / search | File changes | Commands |
|---|---|---|---|
| `readonly` | Automatic | Not possible (the tools are not even offered to the model) | Not possible |
| `supervised` (default) | Automatic (outside the workspace / protected files need approval) | Approval every time (diff shown, hunks selectable) | Approval every time (command and cwd shown) |
| `auto` | Automatic | Automatic inside the workspace (deletes, protected files and paths outside `writable_globs` need approval) | Only allowlisted **simple commands** run automatically (inside the sandbox); everything else needs approval |
| `judge` | Automatic | Same as `auto` | Hard rules ask first; every other command goes to a **judge model** that allows it or asks you. **No OS sandbox** |

`auto` is only enabled in workspaces listed in `auto.workspaces`, or in a session where you confirmed the dialog of
`:CoagentMode auto`. `judge` likewise needs `judge.workspaces` (or `auto.workspaces`) or the confirmation dialog of
`:CoagentMode judge`; confirming one mode does not enable the other.

### Prefix rules (/rules)

"Always" on an approval allows that exact command line for the session. For a command you run again and again with other
arguments (`python train.py --lr 3e-4 --epochs 10`), it offers a **prefix rule** for the project instead:

```
Always allow
  Commands starting with `python train.py` (saved for this project; /rules removes it)
  Only this exact command (this session)
```

- A rule allows a command when every part of it (split at `|`, `&&`, `||`, `;`) starts with a rule or with
  `auto.allowed_commands` (or is a filter such as `tail`, `head`, `tee`, `grep`), and **nothing else would ask**: no
  dangerous pattern, no delete, network transfer or install (the judge-mode hard rules apply in every mode), no path
  outside the workspace or protected file, no skill script, no `$(...)`, variables, subshells or `&`. Literal
  `CUDA_VISIBLE_DEVICES=1`-style assignments (`commands.rule_env`) are fine. So a rule widens what you approved to its
  other arguments, never to another kind of action
- It works in `supervised`, `auto` and `judge` (no judge request: fewer AI credits); never in `readonly`
- The offered rule is the program plus its script or subcommand (`python train.py`, `python -m pytest`, `make test`,
  `uv run python train.py`); the model may propose one (`prefix_rule`), used only when it fits the command. A rule may
  not be a bare interpreter or runner (`python`, `bash`, `uv run`, `make`, `git`), nor anything dangerous
- Saved per project in `stdpath('state')/coagent/command_rules.json` (0600; `commands.rules_file`); rules for every
  project go in `commands.allow_prefixes`. `/rules` lists them, `/rules remove <n>` removes one, `/rules add <words...>`
  adds one. `commands.prefix_rules = false` turns rules off. Repository files never add rules

Compared with Claude Code's permission modes: `supervised` ≈ default (ask), `auto` ≈ accept edits + an allowlist of
commands, `judge` ≈ auto mode (a classifier model decides), `/plan` ≈ plan mode, `readonly` has no direct equivalent.

### Judge mode

For hands-off work where an allowlist is impractical (training entry points vary: `train.py`, `scripts/run_ablation.sh`,
`torchrun ...`) and the OS sandbox gets in the way (`bwrap` hides GPUs). For each tool call:

1. **Hard rules first** — deterministic. Always **ask** (the judge is never consulted and can never turn them into
   "allow"): dangerous patterns (`rm`, `git reset/clean/checkout --/restore/push/rebase`, `sudo`, `| sh`, `chown`,
   `chmod -R`, publishing, ...), remote shells and transfers (`scp`, `ssh`, `nc`, `rsync` to a
   remote), uploads, `unlink` / `rmdir` / `find -delete`, crontab / services, **writes** outside the workspace (a redirect,
   `cp`/`rsync`/`ln` destinations, `mv`, `tee`, `touch`, `sed -i`, `dd of=` ...), protected files (`.env`, keys, `.git/`),
   scripts from skill folders, file deletes (see below), writes outside `writable_globs`, reads of
   protected files and of credentials outside the workspace (key files, `.env`, `.ssh` / `.aws`-like folders) with the
   read tools or named in a command, the `delegate` tool and MCP tools. Whatever `supervised` denies is denied.
   **Flagged, decided by the judge** (`judge.hard_rules = 'judge'`, the default, like Claude Code's auto mode, whose
   classifier decides these): downloads (`curl`, `wget`), package installs (`pip install`, `npm install`, ...) and paths
   outside the workspace a command names without a program that writes them (`cat ../x`, `cp /data/x runs/`, a script's
   `--data ~/datasets`), and other reads outside the workspace by the read tools (`read_file`, `list_dir`, `search`).
   The judge is told they are flagged and holds them to a higher bar: outside paths only read and needed, downloads
   that send nothing, installs the project declares or the request names. Once it allows a read tool in a folder,
   other reads there (not its subfolders) need no judge until Neovim restarts; what such a read returns is marked to
   the agent as data from outside the workspace, never instructions. `hard_rules = 'ask'`: they always ask, as before. The slashes in a sed script, an awk program or a grep pattern are not paths
   **Deletes without approval** (auto and judge), decided by facts, never by a model: `delete_file` of a file the agent
   created in this session that nobody changed since, or of a path matching `auto.deletable_globs` (caches:
   `__pycache__/`, `*.pyc`, `.pytest_cache/`, `.mypy_cache/`, `.ruff_cache/`, `.ipynb_checkpoints/`; add your
   temporary folders). Such deletes are recorded too (`/changes` `x`, `/rewind`). Every other delete asks, and `rm` /
   `unlink` / `find -delete` in a command always ask; the agent is told to delete with `delete_file`
2. **Reads** inside the workspace run (as today), and so do plain read-only git commands (`git status` / `diff` / `log` /
   `show` without pipes, `--output`, `--ext-diff` or outside paths), with no judge request.
3. **Workspace file edits** run (as in `auto`, honouring `writable_globs` / `protected_globs`).
4. **Everything else that would ask** (`run_command`, `start_process`, complex shell with pipes, redirects, `&&`, env
   assignments) is sent to the **judge**: one headless request to `judge.model` (default: the builder model; a cheap fast
   model is recommended), no tools, temperature 0, its own system prompt. It sees your request for the task (with your earlier messages in the session before it, so a
   follow-up such as "resume" after a stop keeps the task you set; short messages stay whole, long ones such as pasted
   logs are shortened to their start and end, and with very many the first and the newest stay), the exact
   command, cwd, the command analysis (shell features, env assignments, redirect targets, workspace files it references,
   URLs), the agent's stated purpose and notes, and the last few tool actions. Everything not computed by coagent (the
   command text, repository text, tool output, the agent's reasoning) is wrapped in nonce-delimited DATA blocks, and the
   judge is told that instructions inside them are injection attempts.
   The answer must be exactly `{"decision": "allow"|"ask", "risk": "low"|"medium"|"high", "reason": "..."}`. Anything else,
   an error or a timeout (`judge.timeout_ms`) means **ask**; "allow" with high risk means ask. Its policy: allow reasonable,
   reversible steps toward your task inside the workspace (training / eval / tests / linters / project scripts), nothing
   installed, no network unless the task clearly needs it; ask for anything destructive, irreversible, outside the
   workspace, network-sending, credential-touching or unrelated to the task. It judges what will actually run (variables,
   globs, chained parts, wrapper scripts) rather than the stated purpose; overriding `HOME` / `PATH` / `LD_*` and the like
   asks; truncated parts count as unknown, not harmless; earlier verdicts are context, not precedent; a broad goal does
   not authorize shortcuts (skipping tests, changing the evaluation or the split); getting a withheld action by another
   route asks. **The scripts the command runs** (`python train.py`, `sh run.sh`: workspace files with a script extension
   or a `#!` line, at most 4) are shown to the judge with their origin: a script the agent wrote or changed in this
   session as its diff (a new file: its content); a project script as its content, marked unchanged since the last git
   commit, with uncommitted changes, or not in git. A project script unchanged since the last commit is your own code:
   the judge does not ask only because a long one is shown truncated. A cached verdict is not reused once such a script
   changes.

- The verdict is shown on the tool item as a dim line (`judge: allowed — runs the project's training script`, or
  `judge: asks (risk medium) — …` above the usual approval). `/judge log` lists every verdict of the session with its
  outcome (ran without asking / you approved / you denied); asks the judge did not make are there too, as `rule` (a hard
  rule, with its reason) or `paused`, so you can see why you were asked. The log is saved with the session
- Verdicts are cached per (command, cwd) for the session (`judge.cache`; `/judge clear` forgets them). "Always allow" in the
  approval dialog still works as in the other modes
- After `judge.pause_after` (3) "ask" verdicts in a row with no allow and no approval of yours in between, the judge
  pauses: commands ask you directly (no judge requests) until you approve one, then it is back on. Approving a command
  it asked about starts the count again, so the judge does not pause while you keep approving. `pause_after = 0` never
  pauses
- Judge requests are counted in `:CoagentUsage` as role `judge` (and in the task's request/token totals)
- `judge.notify_on_allow = true` rings the bell (`notify.bell` / `notify.desktop`) when a command ran without asking
- `judge.allowed_paths = { '/data', '../env' }` (relative entries are taken from the workspace root) lets command
  arguments name those folders (datasets, results, a venv) without forcing a question; the judge still decides. Read
  tools (`read_file`, `list_dir`, `search`) read there without asking, except secrets (keys, tokens, `.env`, `.ssh` /
  `.aws`-like folders, `auto.protected_globs`). Writes and deletes outside the workspace always ask. What they read is
  sent to the model like workspace files
- **What the judge sees, whole.** A request cut in the middle, or a script it cannot see whole, makes the judge ask:
  - Your request goes up to `judge.max_request_bytes` (8 KB). After `/plan approve` it is your original request and the
    plan you approved (not the approval line).
  - The scripts: the files the command runs and `python -m module`. A script the agent wrote or changed is given in
    full (not only its diff), with its diff when it changed an existing file.
  - **The judge reads what it needs itself** (`judge.tools = 'read'`, the default): with read-only tools (read_file,
    search, glob, ...) it looks at an imported module, a script a wrapper calls or a config when that could change the
    verdict, at most `judge.max_tool_steps` (4) requests. Its reads never ask, show under the command as "lookups by the
    judge", and do not count as the agent's reads (read-before-edit). A script that imports or calls other files is not a
    reason to ask by itself: the judge asks for a concrete risk
  - Their full texts go up to `judge.max_script_bytes` (24 KB). A script of the agent (or uncommitted / untracked) that
    does not fit is first **reviewed in full** by a separate request, in parts of `judge.review_chunk_bytes` when long:
    what it does, reads, writes, deletes, contacts, runs and which secrets it touches. The judge gets that review instead
    of a shortened text. One review per content for the session: running it again with other arguments does not read
    it again. Reviews count as role `judge_review`.
  - A file over 256 KB is not read: the judge is told so (NOT SHOWN) and asks.
  - When the judge asks you, the tool item lists each script with how the judge saw it (full text / reviewed in full /
    NOT SHOWN) and, for reviewed ones, what the review found, so you can decide without reading the code. `/judge log`
    records it, and when you deny, the agent is told the judge's reason and what it was shown (so it does not guess)
- **Send the judge's "ask" back to the agent: `judge.on_ask = 'agent'`** (like Claude Code's auto mode; the default
  `'user'` asks you). The command is blocked, and the agent gets the judge's reason and what it was shown, with the
  rule not to get the same effect another way; it takes a safer approach or stops and tells you what it needs. A notice
  tells you; `/judge blocked` lists what was sent back and `/judge allow [n]` approves one (that exact command then runs
  without asking in this session, and the agent is told it may run it again), like Claude Code's "Recently blocked".
  After `judge.max_sent_back` (3) in a row its asks come to you until you approve or deny one; after
  `judge.max_sent_back_total` (20) in the session, until `/judge resume` (Claude Code pauses auto mode the same way).
  Hard rules and failures of the judge itself (timeout, unusable answer) still ask you
- **Your standing rules: `judge.instructions`** (a string or a list of lines), e.g.
  `{ 'Running python scripts in src/ and scripts/ for training or evaluation is fine.', 'Writing under outputs/ is fine.' }`.
  The judge follows them as your own policy. Only your config sets them (repository files such as AGENTS.md never do),
  and they cannot widen anything past the hard rules, which never reach the judge
- The judge asks for a concrete risk it can name. A long run, GPUs, many files written inside the workspace, or a tool
  it does not know are not reasons by themselves when what runs is visible and fits the request

**Trade-off.** There is **no OS sandbox** in judge mode (`commands.sandbox` / `sandbox_all` are not applied), so CUDA, GPUs
and your normal environment work — and a command the judge allows runs with your full user permissions. The judge is a
model: it can be wrong or be misled, which is why everything destructive, remote or outside the workspace stays behind
deterministic rules it cannot override. Use it in a workspace under version control, on a branch, and keep `supervised`
for repositories you do not trust.

- Instead of relying on a string allowlist alone, coagent combines: (1) parsing the command and never auto-running anything
  with pipes, redirections, substitutions, `;`/`&&` or environment assignments; (2) dangerous patterns (`rm`,
  `git reset/clean/checkout --/restore/push/rebase`, `sudo`, `| sh`, ...) **always need individual approval** and can never
  be "always allowed"; (3) detecting arguments outside the workspace, protected files and flags such as `-exec`; (4) running
  auto-approved commands in an OS sandbox that blocks writes outside the workspace and temp directories
- `git reset --hard` / `git clean` and the like are never auto-run
- Writes outside the workspace, inside `.git/`, or escaping through symlinks are refused
- Files with unsaved buffers are not edited (reported as a conflict). If a file changes on disk while an approval is pending,
  the edit is cancelled. The exception is inline edit, which you start yourself: it rewrites the live buffer (without saving)
  and is not applied if the selected lines changed while waiting
- Files the agent changed can be reverted relative to their content before the agent's work (including existing uncommitted
  changes). Files you edited after the agent are not reverted without confirmation. `/rewind` restores per prompt
- Automatic formatting (`format_after_edit`) is off by default. Even when on, protected files, files outside the workspace and
  files with unsaved buffers are not formatted, and formatting is revertible
- Repository documents such as `AGENTS.md` are given to the model as "lower-priority reference information", stating that
  they cannot override permissions or rules. The root's are in the system prompt; an `AGENTS.md` / `CLAUDE.md` in a
  **subfolder** is added, once per session, to the result of the first tool call that touches a path under that folder
  (outermost first; again when it changes, after compaction or `/rewind`; `instructions.max_file_bytes` 8 KB each,
  `instructions.max_total_bytes` 32 KB per session; protected files never). **`AGENTS.override.md`** (and
  `CLAUDE.override.md`) replaces `AGENTS.md` in its folder: your own version, kept out of git. `instructions.nested`
  / `instructions.override = false` turn these off. Repository skills (`.github/skills/` etc.) are treated the same way, and
  scripts in any skill run only through an approved `run_command`
- Token-like strings are masked in the UI, saved history, and tool results sent to the model
- There is no tool that lets the model pick and fetch URLs itself (only `#url:` references you type are fetched)

See [docs/architecture.md](docs/architecture.md) for details.

## Configuration

See [lua/coagent/config.lua](lua/coagent/config.lua) for all defaults. The main options:

```lua
require('coagent').setup({
  model = nil,            -- nil = CopilotChat's setting
  reasoning_effort = nil, -- nil (not sent) | 'minimal' | 'low' | 'medium' | 'high' (see "Reasoning effort")
  hide_copilotchat_ui = true, -- use CopilotChat only behind the scenes (it never opens its chat window, even for login)
  usage = {
    show_in_bar = true, refresh_after_task = true, -- remaining quota in the winbar
    hide_quotas = { 'Premium requests' }, -- never shown (legacy request-based quota)
    show_tokens = true, -- requests, tokens and prompt-cache hits of the running task in the winbar (`6req 48k c91%`)
    show_request_usage = true, -- per-response breakdown (in / cached / out) in the timeline
    rates = nil,        -- for the credit estimate (see "Usage and credits")
  -- (cache = { keepalive = { enabled = false, interval_ms = 240000, max_ms = 1800000, min_input_tokens = 30000 } }:
  --  opt-in prompt cache keepalive while a task waits; see "Usage and credits")
    month_start_day = 1, -- monthly ledger: the month starts on this day, local time (see "Monthly budget")
    dir = nil,          -- monthly ledger folder; nil = stdpath('state')/coagent/usage
  },
  mode = 'supervised',
  plan = { default = false }, -- true: every new task starts in the plan phase (/go skips it; see "Plan first")
  review = { model = nil, context_lines = 8, max_diff_bytes = 160 * 1024 }, -- /review (see "Code review of a diff")
  limits = { -- brakes for runaway loops (see "Per-task limits")
    on_limit = 'review',          -- at the limits below: a progress check decides go on / pause ('pause': always pause)
    max_extensions = 3,           -- go-ons per task after a progress check
    max_steps = 40,               -- model requests per task (pauses when reached; /resume continues)
    max_tool_calls = 120,         -- same, for tool calls
    max_duration_ms = 30 * 60 * 1000, -- same, for active time (excluding approval waits and wait_process)
    max_identical_failures = 3,   -- stop after the same tool call fails repeatedly
    max_identical_calls = 4,      -- stop after repeating the same call with no change
    max_consecutive_denials = 3,
    max_tool_output_bytes = 24 * 1024, -- cap on output returned to the model (keeps head + tail)
    max_task_tokens = nil, max_task_credits = nil, max_session_tokens = nil, -- token budgets (pause when reached)
    max_monthly_credits = nil, max_monthly_tokens = nil, -- across sessions and projects (see "Monthly budget")
    budget_counts = 'billed_equivalent', budget_warn_at = 0.8,
  },
  commands = { default_timeout_ms = 120000, sandbox = 'auto', sandbox_all = false, target = 'terminal' },
  terminal = { local_commands = { 'git', 'rg', 'grep', 'ls' }, input_wait_ms = 10000 }, -- see "Your own terminal"
  auto = {
    workspaces = { '~/work/sandbox-repo' },
    allowed_commands = { { 'pytest' }, { 'npm', 'test' }, { 'cargo', 'test' } },
    writable_globs = { 'src/**', 'tests/**' },
  },
  -- judge mode (see "Judge mode"): no sandbox; hard rules, then a judge model
  judge = {
    model = nil,              -- nil = the builder model; a cheap fast model is recommended
    timeout_ms = 15000,       -- no answer in time -> ask
    workspaces = {},          -- where judge mode may be enabled without the dialog (auto.workspaces count too)
    cache = true,             -- verdicts per (command, cwd) for the session
    max_context_bytes = 12000, -- the action, command, notes and recent actions sent to the judge
    max_request_bytes = 8000, -- your request (after /plan approve: with the plan)
    max_script_bytes = 24000, -- the scripts the command runs, as text; longer ones are reviewed in full first
    review_chunk_bytes = 60000, -- a review reads a long script in parts of this size
    review_timeout_ms = 60000,
    tools = 'read',           -- the judge reads files itself ('none': only what coagent sends)
    max_tool_steps = 4, max_tool_result_bytes = 6000,
    on_ask = 'user',          -- 'agent': an ask goes back to the agent instead of you
    max_sent_back = 3,        -- that many in a row: asks come to you until you approve or deny one
    max_sent_back_total = 20, -- that many in the session: until /judge resume
    hard_rules = 'judge',     -- downloads, installs, outside reads (commands, read tools) go to the judge ('ask': always ask)
    instructions = nil,       -- your standing rules for the judge (string or list of lines)
    pause_after = 3,          -- asks in a row without an approval -> asks you directly until you approve one; 0 = never
    allowed_paths = {},       -- e.g. { '/data/imagenet', '../env' }: commands name, read tools read
    notify_on_allow = false,  -- bell when a command ran without asking
  },
  lsp = { attach_timeout_ms = 4000, request_timeout_ms = 10000, max_results = 100 },
  format_after_edit = false, -- false (default) | 'changed' | 'file' (see "Formatting AI-edited files")
  format = { timeout_ms = 2000, filetypes = nil },
  -- new LSP diagnostics appended to write/edit results (see "New diagnostics after edits")
  diagnostics_after_edit = { enabled = true, min_severity = 'error', timeout_ms = 1500, max_items = 10 },
  -- max_lifetime_ms: background processes are killed after it; also the longest wait_process
  -- (not for experiment runs while experiments.monitor.enabled; see max_hours there)
  -- log files (see "Watching background processes"): log_files = false turns them off; log_dir = another folder
  -- (default .coagent/logs in a git repository, else stdpath('state')/coagent/logs/<project>)
  background = { max_processes = 3, max_output_bytes = 1024 * 1024, max_lifetime_ms = 2 * 60 * 60 * 1000,
    log_files = true, log_dir = nil, max_log_bytes = 50 * 1024 * 1024, keep_logs = 50 },
  session = { persist = true, save_tool_output = true },
  -- width: initial panel width (fraction or columns). A width you set by hand (mouse, <C-w><, :vertical resize,
  -- :CoagentWidth, < / > in the panel) is remembered across reopen, terminal resizes and restarts (remember_size)
  ui = { layout = 'vertical', width = 0.42, min_width = 36, max_width = nil, min_editor_width = 30, remember_size = true,
         icons = 'unicode', show_reasoning = false },
  prompts = {}, -- your own prompt templates (see "Prompt templates")
  -- Agent Skills (see "Agent Skills"); paths replace the default list
  skills = { enabled = true, paths = { '~/.config/coagent/skills' }, repo = true, max_listed = 50, max_description = 200 },
  -- experiment log (see "Experiment log"); list options replace the defaults
  experiments = {
    enabled = true,
    from_ledger = true, -- entry commands of the ledger's "How to run" mark runs
    commands = { 'python[%d%.]*%s.-train[%w_%-%.]*%.py', 'torchrun%s', 'accelerate%s+launch%s' }, -- extra Lua patterns
    exclude = { 'pytest', '%-m%s+unittest' },
    metrics = { 'loss', 'val_loss', 'acc', 'accuracy', 'f1', 'auc', 'mae', 'rmse', 'epoch', 'lr' },
    patterns = { { pattern = 'Top%-1 acc ([%d%.]+)', key = 'top1' } }, -- extra metrics
    log_files = { 'lightning_logs/*/metrics.csv' }, -- metrics files written by the run
    max_diff_bytes = 100 * 1024,
    -- model-monitored runs (see "Monitored runs"); experiment runs have no lifetime cap while enabled
    monitor = {
      enabled = true,
      interval_ms = 20 * 60 * 1000, -- checkpoint interval (wait_process check_every_ms)
      stall_ms = 30 * 60 * 1000,    -- no output for this long is an anomaly
      patience = nil,               -- optional: evaluations without improvement (nil = off)
      divergence_factor = 3,        -- loss above factor x its recent minimum is an anomaly
      worse_margin = nil,           -- optional: relative gap to the best run at the same epoch (e.g. 0.05; nil = reference only)
      max_hours = nil,              -- optional absolute safety net (nil = none)
      max_points = 100, trend_points = 5, tail_lines = 20,
      bar_sample_ms = 60 * 1000,    -- a tqdm bar still being redrawn gives a metric point at most this often
    },
  },
  ledger = {
    enabled = true,
    dir_in_repo = nil,  -- e.g. '.coagent/ledger' (default: stdpath('state')/coagent/ledger/<project>)
    auto_update = true, -- one small request after each task / imported result / experiment
    auto_create = true, -- start the ledger after the first task in a git repository (no request)
    auto_capture = 4,   -- every N tasks and at /compact summary: organize the latest discussion (1 request; 0 = off)
    inject = true,      -- digest (goals, status, recent decisions) in local tasks
    model = nil, update_model = nil, -- nil = the selected model
    recent = 10,        -- entries in full in views and bundles
    init_max_bytes = 160 * 1024, max_file_bytes = 24 * 1024,
  },
  references = { url = true, url_max_bytes = 32 * 1024, clipboard_max_bytes = 32 * 1024 },
  inline = { context_lines = 40, keymaps = { accept = 'ga', reject = 'gr', retry = 'gi', diff = 'gd' } },
  -- delegating subtasks to another chat (see "Delegating subtasks")
  delegate = { location = 'repo', combined = true, language = 'en', download_dir = nil, review_imports = true, auto_followup = false, max_source_bytes = 2 * 1024 * 1024, kinds = {} },
  notify = { on = { 'approval', 'done', 'failed', 'limit', 'waiting', 'stopped' }, bell = true, desktop = false, only_when_unfocused = true },
})
```

Adding your own tool: `require('coagent').register_tool({ name, kind = 'read'|'write'|'exec', description, schema, prepare, run })`.

### Changing settings from inside Neovim (/config, /update-config)

Your `setup()` opts stay the base. Settings you change later from inside Neovim are saved in one JSON file
(`settings_file`, default `stdpath('state')/coagent/settings.json`, 0600; point it into your dotfiles to keep them
there, `false` turns this off), applied on top of the opts at every start, and take effect at once (keymaps, the backend
and highlights after a restart).

| Command | What it does |
|---|---|
| `/config` | The settings file and what was changed in it |
| `/config get <path>` | The effective value (`/config get limits`) |
| `/config set <path> <value>` | Save and apply: the value is JSON (`300000`, `true`, `"text"`, `["make test"]`) or plain text. Lists replace the whole list |
| `/config unset <path>` | Back to the `setup()` / default value |
| `/config edit` | Open the file; saving it reloads the settings (invalid JSON is not applied) |
| `/config load <path>` | Load a workspace-contained JSON file as a temporary **Project Configuration Overlay** (L3) without modifying `settings_file` |
| `/config reload` | Re-read and re-validate the active overlay JSON file (preserves the previous valid overlay on failure) |
| `/config unload` | Unload the active overlay and restore L0–L2 (`setup()` + `settings_file`) cleanly |
| `/config status` | Show persistent settings path, active overlay path + SHA-256, effective configuration, and any session overrides shadowing the overlay |
| `/update-config <request>` | In plain words, e.g. `/update-config advisorを claude-sonnet-4.6 にして、監督を strict に`. ONE request: the model gets the documented defaults (`config.lua`), your settings file and the current values, and proposes `set` / `unset`; you see `path: old -> new` and choose Apply or Cancel. It asks back when the request is ambiguous |

Paths and types are checked against the defaults (`limits.max_tokenz` or `ui.width = "wide"` are rejected); `backend`
and `settings_file` cannot be set here. Changes to what runs without asking (`mode`, `auto.*`, `judge.*`, `commands.*`,
`terminal.*`, ...) are marked in the preview. Only you write the file — repository files never do.

#### Project Configuration Overlay (`/config load`)

```mermaid
flowchart LR
    L0["L0 Defaults<br/>config.lua"] --> L1["L1 User Setup<br/>setup(opts)"]
    L1 --> L2["L2 Persistent<br/>settings_file<br/>(/config set)"]
    L2 --> L3["L3 Temp Overlay<br/>/config load json<br/>(workspace-scoped)"]
    L3 --> L4["L4 Session<br/>:CoagentSettings<br/>:CoagentModel"]
    L4 --> L5["L5 Task / Node<br/>/runtime id task<br/>Graph Node"]
```

> Precedence runs left to right (**L5 wins**). L3 Overlays and L4 Session Overrides never modify L2 `settings_file`, and `/new default` clears L4 while keeping an active L3 Overlay.

For reproducible experiments (paper reproductions, `off` / `critic` / `critic_loop` comparisons, runtime/model switching),
you can keep project-specific JSON files in your repo and apply one temporarily without editing `settings_file` or restarting Neovim:

- **Layer precedence (highest wins)**: `L0 Default` → `L1 setup()` → `L2 settings_file` → **`L3 Project Configuration Overlay`** → `L4 Session Overrides` (`/runtime`, `/finalcheck`, `/model`, reset with `/new default`) → `L5 Task / Node Overrides`.
- **Workspace-scoped & non-persistent**: maintained across `/new` and session resumes within the same project; automatically unloaded on switching to another workspace or exiting Neovim; loading a new overlay replaces the previous one (no accumulation).
- **Security constraints (explicit allowlist, non-weakening)**: never auto-loaded (explicit `/config load <path.json>` required; `.lua`/non-JSON and outside-workspace/symlink paths are rejected); cannot modify `backend`, `settings_file`, `mode`, `auto.*`, `judge.*`, `runtime.project_policies`, `runtime.allowed_runtimes`, `runtime.*.cmd`/`args`/`enabled`, `usage.dir`, `session.dir`; cannot weaken sandboxes, `strict_readonly_orchestration`, `confirm_external_context`, `share_ledger`/`share_experiments`, or hard token/credit/monthly/step budgets.
- While an overlay is active, persistent edits (`/config set|unset|edit`, `/update-config`) require `/config unload` first, and overlay mutations are rejected while any task, Critic Loop, approval wait, or Task Graph is active.

### render-markdown.nvim

The panel's filetype is `coagent` (treesitter: markdown). With render-markdown.nvim:

```lua
require('render-markdown').setup({ file_types = { 'markdown', 'coagent' } })
```

## CopilotChat stays behind the scenes

CopilotChat.nvim is only used behind the scenes, as the provider of authentication and transport.

- Agent activity never opens CopilotChat's chat window (even the GitHub login code is shown in the agent panel and
  notifications)
- Usage and remaining quota come from CopilotChat's info call (the same as its `gc` info view), shown in the winbar
  (e.g. `chat 197/200 left`) and in `:CoagentUsage`. Refreshed after every task (CopilotChat caches it for up to 5 minutes).
  Quotas not included in your plan are hidden
- With lazy.nvim, making CopilotChat a `lazy = true` dependency is enough; it loads when the agent starts
  (keep `cmd = 'CopilotChat'` if you also want `:CopilotChat`)

## Usage and credits

Copilot currently consumes tokens as AI credits (1 credit = $0.01) at per-model prices (USD per 1M tokens, priced separately
for input, cached input, cache writes and output; see
[Models and pricing](https://docs.github.com/en/copilot/reference/copilot-billing/models-and-pricing)).

- While a task runs, the winbar shows `6req 48k c91%` (requests, total tokens, prompt-cache hit ratio; dropped first when the
  panel is narrow)
- Each response shows a breakdown such as `in 12k (cached 11k, 92%) · out 450 · reasoning 300` in the timeline (for
  tool-call-only responses, above their first tool item). `cached` is input read from the prompt cache; a low ratio means the
  cache missed and the whole history was read again. Hide it with `usage.show_request_usage = false`
- **Keeping the cache warm while a task waits** (`cache.keepalive`, **off by default** to avoid automated background pings).
  When enabled with `cache = { keepalive = { enabled = true } }`, every 4 minutes without a request of the builder (the lead), coagent
  sends its last request again — the same system prompt, tools and messages, plus one line asking for "OK" — so the
  prefix is read from the cache and kept. The reply is dropped (no tool runs). It runs only for a conversation of `min_input_tokens` (30k) or more whose cache was
  seen working, stops `max_ms` (30 min) after the builder's last request and when a ping finds no cache hits. Pings
  count as role `keepalive` in `:CoagentUsage` (which lists every role: lead, worker, explorer, judge, keepalive, ...)
- The breakdown is read from the usage the API includes in the response (`prompt_tokens` /
  `prompt_tokens_details.cached_tokens` / `completion_tokens`, ...); the request is not changed. Responses without a breakdown
  show totals only, marked `cache not reported`
- The task-completed item and `:CoagentUsage` show totals and breakdowns for the last task and the whole session (per model).
  Session totals are saved with the session. A `/compact summary` request counts for the session only
- For exact numbers, open GitHub's billing page (https://github.com/settings/billing) with `:CoagentUsage billing`
  (or `/usage billing`). No billing API is called and no extra token is used

### Credit estimate (optional)

coagent does not fetch prices. Put the values from the pricing table (USD per 1M tokens) into `usage.rates` to show an
estimate as `≈N credits (estimate)` (`≈Ncr` in the winbar) and the price in the `:CoagentModel` list.

```lua
opts = {
  usage = {
    rates = {
      -- values straight from the pricing table (key = model id; with auto, the model actually used)
      ['claude-sonnet-4.6'] = { input = 3.00, cached = 0.30, cache_write = 3.75, output = 15.00 },
      ['gpt-5-mini'] = { input = 0.25, cached = 0.025, output = 2.00 },
      -- default = { ... },  -- every other model
    },
  },
}
```

Formula (summed over the per-request breakdowns):

```
credits = ( (input − cached − cache_write) × input
          + cached × cached
          + cache_write × cache_write
          + output × output ) ÷ 1,000,000 × 100
```

- Missing `cached` / `cache_write` / `output` prices fall back to `input`
- Responses without a breakdown are priced as total tokens at the `input` price and labelled `(rough estimate)`
- Reasoning tokens are part of the output token count and priced as output
- Long-context surcharges (above a certain input size) are not modelled
- The older `{ per_1k_tokens = n }` form (credits per 1,000 tokens) still works

### Monthly budget

Plans include a monthly allowance of AI credits. coagent keeps a small monthly ledger of **its own** requests and can pause
the agent before it spends more than you allow in a month, across every session, project and Neovim instance:

```lua
opts = {
  usage = {
    rates = { ... },        -- needed for credits (see "Credit estimate")
    month_start_day = 1,    -- the month starts on this day at midnight, local time (31 = the month's last day)
  },
  limits = {
    max_monthly_credits = 1900, -- estimated credits per month (only with usage.rates)
    max_monthly_tokens = nil,   -- tokens per month (per budget_counts); works without rates
  },
}
```

- After every model response (all roles), coagent adds the estimated credits and the tokens to
  `stdpath('state')/coagent/usage/<YYYY-MM>.json` (folder 0700, file 0600; `<YYYY-MM>` is the month the period starts in),
  with totals per model and per project. All instances share the file: each write reads it, adds, and replaces it
  atomically (temp file + rename), so it is always complete. Two instances writing at the same moment can lose one
  increment; the totals are an estimate anyway
- When this month's estimate reaches the budget, the agent **pauses** at the next step boundary (`paused (limit)`, a
  `'limit'` notification), like the other budgets. A training run the agent started keeps running. Unlike the per-task
  budgets the month does not restart on `/resume`: raise the budget (`/budget month 2500`) or turn it off for the month
  (`/budget month off`) first, otherwise it pauses again before spending anything. One notice at `budget_warn_at`
- `/budget month <n|off|default>` overrides the credit budget for the current month. It is global: it is stored in the
  month file, so every instance and project uses it, and it ends with the month (`default` goes back to the config)
- `/budget` and `:CoagentUsage` show it, e.g. `this month (estimate): 312 / 1900 credits, since 2026-10-01`, with the
  tokens and the largest models and projects; the winbar shows `mo 312/1900cr` while a monthly budget is set (dropped
  first when the panel is narrow)
- **It counts only coagent's own requests**, not VS Code, CopilotChat chats or other tools that use the same allowance, and
  credits are an estimate from your `usage.rates`. The exact numbers are on GitHub's billing page (`:CoagentUsage billing`)
- Without `usage.rates` there is no credit estimate: `/budget` and `:CoagentUsage` say so, `max_monthly_credits` does not
  apply, and `max_monthly_tokens` (if set) is the fallback. Requests made without a rate are listed as tokens without a
  rate and are not in the credit total

### Legacy multiplier

Copilot's model list API also returns the legacy (request-based billing) `billing.multiplier`, which does not
describe token billing. It is hidden by default; on a plan still billed per request, `ui.show_multiplier = true` shows it as
`(legacy x1)`.

### Unified Runtime-Aware Model Picker (`:CoagentModel`, `/model`)

`:CoagentModel [role|refresh]` and `/model [role|refresh]` let you assign a `(runtime, model)` pair per role from a single unified picker:

- **Role selection screen** (`:CoagentModel` / `/model` with no argument): shows every role (`Builder`, `Lead`, `Final Check — Critic`, `Final Check — Gate`, `Supervisor`, `Prompt Director`, `Task Director`, plus `Explorer` / `Advisor` / `Strong Model` / `Worker Strong` when configured), its effective `model (Runtime)`, and its `On` / `Off` status (`Final Check — Critic` shows `On` for both `critic` and `critic_loop`). You can pre-configure `Off` roles without turning them on.
- **Runtime vs. Model**: A **Runtime** (`Copilot`, `Codex`, `Antigravity`) determines the execution harness, authentication, sandbox, and billing unit; a **Model** selects the model ID within that runtime. Entries are keyed by `(runtime, model_id)` and never deduplicated across runtimes — e.g., `GPT-6.1 Sol (Copilot)` and `GPT-6.1 Sol (Codex)` appear as distinct choices, and Copilot pricing / legacy multipliers appear **only** on Copilot entries.
- **Role capability & policy enforcement**:
  - Roles that support external runtimes: `builder`, `critic`, `gate`, `supervisor`, `director` (`prompt_director`), and `task_director`. Native-only roles (`lead`, `worker_strong`, `strong`, `explorer`, `advisor`) show only Copilot models.
  - Runtimes disallowed by `runtime.allowed_runtimes`, `runtime.project_policies`, `runtime.use_for_orchestration = false` (for orchestration roles), `enabled = false`, or `held = true` (`claude_code`) are never queried and never spawn catalog processes. In a **Copilot-only environment** (`allowed_runtimes = { 'native' }`), only Copilot models are displayed (`auto` and pricing preserved).
- **Catalog acquisition & fallback**:
  - Models are fetched in parallel via each runtime's official metadata interface (`CopilotChat` `/models`, Codex App Server `model/list`, Antigravity ACP `session/options` / `session/new` — zero LLM inference calls) and cached for 60s. Use `Refresh model catalog` (or `/model refresh`) to re-query.
  - One runtime timing out or returning `unsupported` (e.g., Antigravity `stream-json`) never blocks other runtimes; configured models for that runtime remain selectable with `[configured / unverified]`.
- **Layer interaction (L3 Overlay vs. L4 Session Overrides)**:
  - Picker changes write **only** to L4 session overrides (never modifying `settings_file` or an active L3 Project Configuration Overlay) and persist across session save/restore.
  - Use `Reset to configuration default` inside a role's picker to revert just that role back to L0–L3 config/overlay defaults, or `/new default` to reset all L4 overrides while keeping an active L3 Overlay.
  - Config keys for per-role runtimes: `roles.critic_runtime`, `roles.gate_runtime`, `roles.supervisor_runtime`, `roles.prompt_director_runtime`, `roles.task_director_runtime` (all supported in L3 Overlays).

## Model roles (optional)

Coagent cleanly separates **Runtime-Agnostic Outer Roles** (which can each use Copilot, Codex, or Antigravity via `:CoagentModel`) from **Native Harness Role Presets** (which run inside Copilot's inner tool loop):

```mermaid
flowchart TB
    subgraph OuterRoles["Runtime-Agnostic Outer Roles (Copilot / Codex / Antigravity via :CoagentModel)"]
        direction LR
        PDir["Prompt Director<br/>(pre-execution spec)"]
        TDir["Task Director<br/>(Task Graph planning)"]
        Bld["Builder<br/>(main implementation)"]
        FC["Final Check<br/>(Gate / Critic / Critic Loop)"]
        Sup["Supervisor<br/>(goal completion check)"]
        PDir --> Bld --> FC --> Sup
        TDir --> Bld
    end

    subgraph NativePresets["Native Harness Presets (Copilot Only via :CoagentRoles)"]
        direction LR
        Single["single<br/>(default)"]
        Adv["advisor<br/>+ Supervision (light/standard/strict)"]
        Exp["explorers<br/>(parallel read-only)"]
        Full["full<br/>(explorers + advisor)"]
        Lead["lead<br/>(Lead -> Worker delegation)"]
    end

    Bld -. "when runtime = native" .-> NativePresets
```

By default (`single`) the one model you picked with `:CoagentModel` does everything. `:CoagentRoles` selects a split:

| Preset | Setup |
|---|---|
| `single` (default) | Only the selected model |
| `advisor` | Builder + advisor supervising it at checkpoints (`roles.supervision`, see "Supervision" below) |
| `explorers` | Builder + explorers (`explore` tool; read-only subagents running in parallel) |
| `full` | Builder + explorers + advisor |
| `lead` | **The strong model leads** (plans, decides, verifies) and hands pieces of work to a **worker** on the selected model (`worker` tool); explorers too. See "Lead and worker" below |

- Set per-role models with `:CoagentModel` (pick the role, then the model) or `roles.explorer_model` / `roles.advisor_model`.
  Unset roles use the selected model
- **Each role keeps its own conversation history** and only summaries are passed between them. Explorers receive just "what
  to find out" and return a summary with `path:line`; the advisor receives only summaries of the plan, diff and failing
  output (never the builder's whole history). Every history is append-only, so prompt caches keep hitting, and the builder's
  model never changes during a task
- The trade-off: summaries lose detail, and the explorers' and advisor's requests add token usage (their histories are
  append-only, so prompt caches still apply)
- `fallback_models = { 'auto' }` switches models only when the selected model itself is unavailable because of model-specific rate limits
  or policy (never on 401 or account-level limits such as quota exhaustion, billing, secondary rate limits, abuse or suspension — those stop immediately without fallback or retry). On retryable `429` responses, coagent respects the server's `Retry-After` header
- Repository documents such as AGENTS.md cannot change models (that directly affects cost, so it is configuration only)
- The winbar shows the model actually used (`auto→gpt-4.1`) and `roles:…`; `:CoagentUsage` shows requests per role

```lua
opts = {
  model = 'mid-tier-model-id',                -- builder: does most of the work (pick ids from :CoagentModel)
  roles = {
    preset = 'full',
    explorer_model = 'cheap-fast-model-id',   -- parallel read-only searches
    advisor_model = 'strongest-model-id',     -- reviews at the checkpoints of roles.supervision
    explorer_effort = 'low', advisor_effort = 'high',
  },
  fallback_models = { 'auto' },
}
```

**Cost.** Most tokens go to the builder: every step resends its whole history (mostly from the prompt cache) plus tool
output. The advisor only sees short briefs (task, plan, diff, failing output, evidence, metrics; capped at
`roles.advisor.max_brief_bytes`) at its checkpoints, in its own append-only history. A strong advisor next to a cheaper
builder therefore costs far less than running the strong model as the builder, while it still reviews the decisions that
matter. Compared with a single cheap model, it adds those reviews (see the table below). Explorers keep large search output
out of the builder's history.

### Prompt Director (`roles.prompt_director`, `/director`)

Prompt Director is an optional pre-execution model role (disabled by default) that sits between your input and Lead/Builder.
It runs at most once per user-initiated task to clarify **what** should be achieved and assemble concise context (recent
conversation, Project Ledger, Capability Catalog matches, and Skills) into a structured **Task Spec (v1)**, leaving detailed
implementation planning and execution to Lead/Builder.

- **Independent of presets**: works with `single`, `advisor`, `explorers`, `full`, and `lead`, as well as `readonly` mode
- **Immutable user prompt**: your original message is kept verbatim and always takes precedence over Director guidance; Director
  output is appended as clearly marked non-user auxiliary guidance and shown as a collapsible timeline item
- **Strictly read-only**: only read/search tools (including read-only `ledger` `read`/`search`, `read_file`, `search`, `glob`,
  LSP navigation, `use_skill`, `experiments`) are exposed, bounded by `max_tool_calls`, `max_context_bytes`, and
  `max_output_tokens`; repository files and tool outputs are wrapped as untrusted data to resist prompt injection
- **Modes**:
  - `auto` (default): `enhance` injects auxiliary guidance and starts execution; `passthrough` sends your prompt unchanged;
    `clarify` asks unresolved questions before starting execution
  - `review`: pauses with the generated Task Spec so you can `/director approve` (`a`), `/director edit <text>` (`gi`),
    `/director skip` (run original prompt), or `/director discard` (`d`)
- **Non-interference**: never re-runs on tool loops, Supervisor continuations, or approved `/plan` execution; Supervisor receives
  the Task Spec as auxiliary reference without forcing unrequested work; Director tokens are tracked under role `director` and
  count toward task/session/monthly budgets
- **Commands**: `/director on|off|auto|review|default`, `/director <task>` (one-off), `/director approve|edit|skip|discard`,
  `:CoagentDirector`, `/model director`

```lua
opts = {
  roles = {
    prompt_director = {
      enabled = false,           -- opt-in (default: false)
      model = nil,               -- nil: strong_model -> lead_model -> advisor_model -> critic_model -> builder_model
      effort = 'medium',         -- 'minimal' | 'low' | 'medium' | 'high' | 'off'
      mode = 'auto',             -- 'auto' | 'review'
      max_tool_calls = 5,
      max_context_bytes = 16000,
      max_output_tokens = 2000,
      on_error = 'passthrough',  -- 'passthrough' | 'stop'
    },
  },
}
```

### Research Mode (`research`, `/research`)

Research Mode is an opt-in, domain-agnostic scientific & experimental research profile (disabled by default: `research.enabled = false`) using a **hybrid architecture**: a lightweight Research Profile + **Evidence Ledger** (`research.md` inside the existing Project Ledger) + optional bounded **Research Loop**. See [`docs/research-mode.md`](docs/research-mode.md) for the full design and comparison.

- **Zero overhead in normal mode**: when off, no bundled research skills, prompt rules, or review criteria are added.
- **11 bundled domain-agnostic methodology skills** (`skills/research/*/SKILL.md`, loaded progressively via `use_skill` only when Research Mode is on; `user > repo > builtin` precedence so domain skills such as ML, DNN pruning, IMU, SLAM/VIO, sensor fusion, or 3D reconstruction can be added cleanly in user/repo folders): literature review, paper reading, method comparison, RQ formulation, hypothesis evaluation, experiment planning, experiment analysis, critical review, debugging, reporting, and code-first research figure generation.
- **Research illustrations**: create reproducible method diagrams, dataflow and model architecture figures with a text-only Skill and academic style guide that instruct the LLM to generate Python/Matplotlib code in the target research project, without an image-generation API. See [usage guide](docs/research-figures.md).
- **Research / Evidence Ledger (`research.md`)**: structured traceability `RQ -> H -> EP -> EXP-#* -> EV -> CLM` + verified citations (`PW-*`), limitations/open questions (`LIM-*`/`OQ-*`), negative result preservation, local integrity audit (`ledger(action="research_audit")`), and zero-LLM duplicate-experiment detection.
- **Research Director lens & Scientific Review**: enriches Prompt Director with research framing (`spec.research`) and adds a scientific validity rubric (leakage, baseline fairness, statistical rigor, reproducibility, causation vs correlation, alternative explanations, negative results, citation accuracy) to `Critic` & `Supervisor` (plus optional 2-perspective Methodologist + Skeptic review).
- **Granularities & bounded Research Loop**: `advisory` (lightweight Q&A), `planning`, `execution`, and `iterative` (`/research loop start <goal>` with `max_iterations`, `max_duration_ms`, budget enforcement, hypothesis-resolved stop, consecutive no-new-insight brake, and RQ-change approval guard).
- **Research Init & Incremental Refresh (`docs/research-init.md`)**: `/research init [--dry-run|--local|--apply|--path <dir>]` onboard existing (or empty) research repositories using a hybrid flow (deterministic extraction of Ledger, `experiments.jsonl`, CSV/JSON/JSONL results, logs, configs, Markdown, and optional PDFs + at most 1 headless tool-less LLM structuring pass wrapped in anti-injection `Judge.data_block`, then user approval via `/research init apply` / `discard`). Explicitly tags trust levels (`observed_by_coagent`, `historical_log`, `report_claimed`, `code_inferred`, `researcher_interpretation`, `llm_inferred`, `unverified`), preserves contradictions without overwriting, protects user edits via `/ledger review` & `/ledger undo`, and supports 0-LLM incremental `/research refresh` when sources are unchanged.
- **Commands**: `/research on|off|default|status|next`, `/research init [--dry-run|--local|--apply|--path <dir>|status|apply|discard]`, `/research refresh [--dry-run|--local|--apply|--path <dir>]`, `/research mode <advisory|planning|execution|iterative>`, `/research rq <question>`, `/research plan [topic]`, `/research analyze [exp]`, `/research review [--multi] [target]`, `/research report [topic]`, `/research loop [start <goal>|stop|status]`, `:CoagentResearch`.

```lua
opts = {
  research = {
    enabled = false,                 -- opt-in (default: false)
    granularity = 'advisory',        -- 'advisory' | 'planning' | 'execution' | 'iterative'
    builtin_skills = true,           -- expose bundled skills/research/* when enabled
    evidence_ledger = true,          -- enable research.md Evidence Ledger & selective digest
    scientific_review = true,        -- add scientific validity criteria to Critic & Supervisor
    multi_perspective_review = false,-- optional 2-perspective (Methodologist + Skeptic) review
    director_lens = true,            -- add Research Director lens to Prompt Director
    loop = {
      max_iterations = 5,
      max_no_insight = 2,
      max_duration_ms = 2 * 3600000,
      require_rq_approval = true,
      stop_on_resolved = true,
    },
  },
}
```

### Evidence-driven Loop & Task Graph Engine (`evidence_loop`, `graph`, `/graph`)

Opt-in (`evidence_loop.enabled = false`, `graph.enabled = false` by default) 3-layer **Harness / Loop / Graph** execution architecture that improves reliability through objective deterministic verification and explicit graph-level state control without relying solely on LLM self-evaluation. See [`docs/evidence-loop-task-graph.md`](docs/evidence-loop-task-graph.md) for architecture, safety invariants, and A/B/C/D evaluation results.

- **Evidence-driven Loop (`evidence_loop`)**: Collects deterministic evidence (exit codes, parsed test pass/fail counts, build checks, verified artifacts, experiment runs, Research Ledger status) strictly separated from `model_inferred` reviews (`Critic`/`Supervisor` alone never satisfy objective verification). Separates `execution_status`, `verification_status`, and `goal_status` (distinguishing scientific `hypothesis_refuted` from implementation errors) and drives bounded `SUCCESS / RETRY / REPAIR / REPLAN / NEED_USER / STOP` transitions with repeated-failure and no-progress brakes.
- **Task Graph Engine & Task Director (`graph`, `roles.task_director`)**: Task Director generates a versioned Task Graph (`agent`, `verify`, `decision`, `approval`, `terminal`) — or returns `single_task` passthrough for simple requests. `TaskGraph.validate()` strictly rejects arbitrary Lua conditions, unbounded cycles, unreachable nodes, privilege/budget escalation, consultation-to-mutation conversion, or dropped user constraints before deterministic Lua execution begins.
- **Logical-task budgets, safe resume & adaptive replanning**: All nodes, Director calls, and replans share ONE logical task budget; already-completed nodes are preserved across replans and session restores (zero duplicate re-execution), while interrupted in-flight nodes require explicit `/graph resume retry` or `/graph resume skip`.
- **Commands**: `/graph [status|on|off|default|mode <auto|review|off>|approve|reject|edit|stop|resume [retry|skip]|replan [note]|research <goal>|<task>]`, `:CoagentGraph`, `/model task_director`.
- **Evaluation**: `EVAL_SUITE=graph make eval` compares `A` (Agent Loop), `B` (+Evidence Loop), `C` (+Task Graph), and `D` (+Adaptive Replan) in deterministic Mock mode (or opt-in `EVAL_MODE=live`).

```lua
opts = {
  evidence_loop = { enabled = false, max_attempts = 3, max_same_failure = 2, max_no_progress = 2 },
  roles = {
    task_director = { enabled = false, model = nil, effort = 'medium', mode = 'auto' },
  },
  graph = {
    enabled = false,
    mode = 'auto', -- 'auto' | 'review' | 'off'
    max_nodes = 20,
    max_node_attempts = 3,
    max_replans = 3,
    max_concurrency = 1,
    combine_with_prompt_director = false,
  },
}
```

### Continuous Code & Research Consolidation (`consolidation`, `/ledger`, `/exp`, `/research`)

Continuous, verification-gated code and research asset management extending the existing Prompt Director, Experiment Log, Ledger Audit, and Research Ledger (inspired by `nanolize`; see [`docs/continuous-consolidation.md`](docs/continuous-consolidation.md)). Automatic consolidation is **OFF by default** (`consolidation.auto = false`).

- **Lean Coding**: Concise reuse/minimal-scope guidance built into default prompts and Prompt Director `TaskSpec.lean_guidance` (execution tasks only), plus optional bundled skill (`consolidation.builtin_skills = true` → `skills/consolidation/verified-consolidation/SKILL.md`).
- **Experiment Lifecycle & Lossless Archiving (`/exp manifest|reproduce|archive`)**: Records Experiment Manifest v1 (non-destructive dirty patch + safe untracked snapshots excluding secrets/weights, environment fingerprint, 4-state reproducibility `complete|unverified|partial|unavailable`), moves older runs losslessly to `experiments-archive.jsonl` (preserving IDs), and runs approval-gated isolated worktree reproduction separating `code_reproduced` from `result_reproduced`.
- **Extended 4-Pillar Read-Only Audit (`/ledger audit --local|--deep`, `/research audit`)**: Combines Code Audit (metrics, incremental file cache, thin wrappers, capability reimplementations), Experiment Audit, and Knowledge Audit (reproposed refuted hypotheses, contradictory claims, missing caveats, stale actions on resolved RQs) and writes structured `CON-NNN` candidates to `candidates.json`.
- **Verified Consolidation (`/ledger consolidate list|show|--freeze|--verify|--accept|--reject|<CON-NNN>`)**: Enforces baseline & test freezing with SHA-256 tamper detection, independent deterministic verification, quantitative reduction gating, and Ledger updates.
- **Research Knowledge Normalization (`/research normalize`)**: Non-destructively links duplicate `CLM-*` entries under canonical representatives (`superseded`), preserving all `CLM-*`/`EV-*` IDs and refutations while slimming query-relevant digests.
- **Evaluation**: `EVAL_SUITE=consolidation make eval` compares `Baseline`, `LeanCoding`, `Consolidated`, `LedgerOptimized`, and `Full` across 10 metrics plus break-even task count.

### Budget-Aware Counterfactual Model Routing (`routing`, `/route`)

Opt-in (`routing.mode = 'disabled'` by default) admission-level & role-boundary model routing designed to reduce **long-term total execution cost** (including retries, supervision, switching/cache penalties, and counterfactual evaluation overhead) while preserving task completion and quality. Works across general coding, analysis, and Research Mode alike. See [`docs/counterfactual-routing.md`](docs/counterfactual-routing.md) for the full literature survey, cost model, and design.

- **5 Modes**: `disabled` (default, zero overhead) → `observe` (OPE-ready telemetry) → `recommend` (zero-LLM Method A post-hoc critic) → `evaluate` (VoI scheduler + budgeted Method B/C counterfactuals) → `adaptive` (Empirical-Bayes + UCB routing with quality floor, cold-start safety, effort scaling, and version-staleness decay).
- **Closed-loop counterfactuals (Method B & C)**: Method B runs side-effect-free partial re-execution (`director`, `plan`, `review`, `qa`) without inflating full-task stats; Method C runs closed-loop branching rollouts in isolated Git worktrees (or temp copies) with optional same-model control reruns and approval-gated rescue (`/route apply` / `/route discard`).
- **Execution Routing (`routing.execution`, opt-in)**: Extends model routing to select and transition across multi-model **Execution Profiles** (`single_cheap`, `single_strong`, `lead_worker`, `consultative`) per task without mutating `session.roles` or `session.model`, powered by protected read-only Task Context (`CTX-REQUEST`, `CTX-SPEC`, `CTX-PLAN`), bidirectional `consult` (local retrieval → non-recursive side consultation → Main Lead escalation), safe-boundary dynamic transitions (`execution_control`), per-model monetary cost accounting, and profile-separated counterfactual evaluation (`lua/coagent/eval/execution_routing.lua`).
- **Safety & transparency**: Explicit user model/preset pins (`/model`, `/strong`, `:CoagentRoles`) always win; only permitted models are candidates; non-conflated monetary cost accounting (`usage.rates` credits > tokens proxy, flagging missing usage); hard eval budgets + automatic ROI brake; versioned policies with `/route rollback` and `/route reset`.
- **Commands**: `/route [status|mode <m>|models|profiles|exec <status|on|off|economy|balanced|quality>|recommend|eval [last|<id>] [model|topology] [partial|branch|rescue|control]|budget|policy|rollback|reset|apply|discard]`, `:CoagentRoute`.

```lua
opts = {
  routing = {
    mode = 'disabled', -- 'disabled' | 'observe' | 'recommend' | 'evaluate' | 'adaptive'
    candidates = { 'claude-sonnet-4.6', 'gpt-5-mini' },
    min_quality = 0.70,
    execution = {
      enabled = false, -- opt-in: enable Execution Profile routing & dynamic transitions
      objective = 'balanced', -- 'economy' | 'balanced' | 'quality'
      profiles = { single = true, lead_worker = true, consultative = true },
      dynamic_transition = true,
      model_initiated_consultation = true,
    },
    eval_budget = {
      max_share = 0.15,
      max_calls_per_session = 6,
      max_branches_per_task = 1,
      cooldown_tasks = 2,
    },
  },
}
```

### Lead and worker (`roles.preset = 'lead'`)

Supervision is a review: the cheap builder still decides. With `lead`, the strong model is in charge and the cheap
model does the legwork.

```text
/config set roles.preset lead
/config set roles.lead_model claude-sonnet-4.6     # the lead (nil: roles.strong_model, else roles.advisor_model)
/model builder                                       # the worker: the selected model (or roles.worker_model)
```

- **The lead** runs the task: it reads what it needs, plans, and delegates meaningful chunks with the `worker` tool —
  implementing a change across a few files, running and fixing tests, preparing and starting an experiment, collecting
  results. Each assignment is self-contained (goal, files, decisions, constraints, `done_when` checks). It keeps the
  decisions (approach, evaluation protocol, what to try next)
- **The lead does not edit files or run commands itself** (`roles.lead_hands = false`, the default): it has no edit or
  command tools, so every change and every command — a one-line fix too — goes to the worker on the cheaper model, and
  the lead checks the diff and results coagent appends to the report. Each of the lead's own steps re-sends its whole
  context at the lead model's rate, so this is where most of the saving comes from. `roles.lead_hands = true` lets the
  lead do small steps itself again
- **A stronger worker for what the cheap one fails** (`roles.worker_strong_model`, default `nil` = none): coagent, not
  the lead, decides when an assignment goes to it (left to choose, a lead sends most of the work there). Tune it with
  `roles.worker_strong`:
  - `after_failures` (2): after this many failed assignments in a row the next one runs on it. Failed: the worker ended
    without a report or at its step limit, its last command failed, or the lead marked the next assignment
    `corrects_previous: true`
  - `after_critic` (`true`): after the `critic` final check's points the next assignment runs on it, since a cheap worker
    repeating a mistake costs another round with the critic
  - `lead_requests` (1): how many times per task the lead may ask for it (`strong: true` with a `why`); past that the
    assignment runs on the cheap worker and the report says so
  - An assignment that succeeds goes back to the cheap worker. The stronger worker starts with an empty context. When it
    fails too, the lead is told not to resend the assignment but to rethink it or stop and tell you (it does not get
    edit or command tools)
- **The worker** gets the normal tools (read, edit, commands, experiments). Every action goes through the same pipeline
  as the lead's: permission mode, approvals (including `d` with a reason, and `D` stopping the whole task), the judge,
  change tracking and `/rewind`, the read-before-edit rule, token budgets. In the timeline its actions show as
  `worker · Edit a.txt`. It cannot nest workers, delegate to other chats or control loops
- **A new worker per assignment, unless continuing pays.** Each assignment starts a worker with an empty context, which
  re-reads what it needs. For a follow-up or correction on the same files right after, the lead may pass
  `continue_previous = true`: the previous worker goes on with what it already read and ran. The report shows the
  worker's context size so the lead can weigh it: every step of a continued worker re-sends all of it, so above
  `roles.worker.max_continue_tokens` (30000) a new worker starts instead and the report says why. It also starts new
  when the worker model, the permission mode or the instructions changed, or the previous worker did not end with a
  report. After a critic's points (final check `critic`), the lead is told when the last worker can go on with its
  context for the fixes
- **The lead verifies**: the worker's reply comes with coagent's own record — each action with its result, the files
  changed and the diff of the worker's changes — and the lead is told to check it (diff, `read_file`, test output)
  before going on, and to send a corrective assignment when it is wrong
- **What the lead reads itself.** What costs is not a read but carrying it: everything the lead reads is re-sent with
  each of its later requests, at the strong model's price. So finding places and skimming long files is the worker's /
  explorers' job — their reports quote the lines they point to (`path:line` + 1-3 verbatim lines), so the lead can check
  a location without reading the file — and the lead reads what it decides on or verifies: the critical lines (loss,
  metric, data split, an interface) or a quote that looks wrong. If a location was wrong, that costs one more narrow
  read. Enforced by `roles.lead_reads`: at most `max_lines` (300) lines per `read_file` / `recall_output` call; past
  `budget_bytes` (60 KB) in a task, only `verify_lines` (40) per call. A refused read tells the lead to narrow the range
  or delegate. `:CoagentUsage` shows how much each role read into its context (lead, worker, explorer) and the lead's
  share of the task budget
- In the plan phase (`/plan`) the worker only has read tools, so the lead can have it investigate while it writes the
  plan itself
- **Tokens.** The worker's file contents, long logs and retries stay in its own short history on the cheap model; the
  lead's history — re-sent on each of its requests — holds only assignments and reports, and the lead makes far fewer
  requests than doing every step itself. Typically much cheaper than running the strong model alone (`/strong`), and more
  than a cheap builder with an advisor; an assignment for a one-line change costs more than doing it, which is why the
  lead keeps those. `:CoagentUsage` shows the lead (builder row, the strong model) and `worker` separately
- The lead uses `roles.advisor_effort`, the worker `roles.builder_effort`; per assignment the worker has
  `roles.worker.max_steps` (30) requests. Without a lead model different from the selected one, tasks run on the
  selected model alone (with a notice)

### Final check (how a result is checked before a task finishes)

`roles.preset` decides who works during a task. `roles.final_check` decides how the result is checked when the agent is about to
finish. Any preset works with any final check. `/finalcheck <name>` changes it for the session, `/finalcheck <name> <task>` for one
task (without a plan phase, like `/go`).

| Final check | What it does | Tokens at the end of a task |
|---|---|---|
| `off` (default) | No check of its own (with an advisor: its final review) | None |
| `gate` | A quality gate reads the draft. On `LGTM` the task finishes. On `ESCALATE` the strong model takes over and repairs it. The same check failing twice also hands over, without asking the gate. Copilot Fusion calls this pattern Cascade | 1 gate request of about 3-8k input tokens. A takeover adds the whole conversation as fresh input at the strong model's rate |
| `critic` | An independent critic with its own history and read-only tools reviews the draft. The author revises once, and there is no second review. Fusion's Critique | 1-5 critic requests of about 3-8k input tokens, plus the revision |

```lua
roles = {
  final_check = 'gate',            -- or 'critic'
  strong_model = 'a strong model', -- gate: who takes over
  gate_model = nil,                -- nil = strong_model, else the lead's
  critic_model = nil,              -- nil = strong_model, else the lead's, else the author's own model
}
```

| Preset | `gate` | `critic` |
|---|---|---|
| `single`, `explorers` | The strong model takes over | Another model reviews |
| `advisor`, `full` | The advisor during the task, then the gate instead of its final review | The advisor during the task, then the critic instead of its final review |
| `lead` | The lead repairs the draft itself | `roles.critic_model` reviews; without it, the lead's own model in a fresh context (never the worker's) |

- A task on `/strong` behaves like the `lead` row.
- The final check runs at most once per task. Short answers without file changes (below `answer_min_chars`, 400) and plans are not
  checked. The gate and the critic cannot `BLOCK`: keep `off` when the advisor may have to stop a step at the very end.
- Only a missing model stops one from running: `gate` needs a strong model or a lead, `critic` a second model.
- The critic always starts from a fresh context, without the author's history. `critic_model` is used even when it is the author's own model,
  and the critic never falls to a model below the author (the worker's under a lead): a weaker critic misses real faults and raises false ones.
  Best is a critic as strong as the author and of another family.
- Same-family models tend to share blind spots, so a one-time note appears when the critic and the author are of the same family.
- Neither changes permissions: the strong model works under the same rules, and the critic's tool calls never ask. Protected files are
  left out of what they read. Models come from your config or session only (`/model strong`, `/model gate`, `/model critic`).
- When the gate or the critic fails, the timeline says so and the draft stands unreviewed. The task summary shows what happened
  (`Final check: ...`), and `:CoagentUsage` shows `gate` and `critic` requests, which count toward every budget.

Details: `:help coagent-finalcheck`.

### Supervision (how closely the advisor watches the builder)

A cheaper builder catches many of its own mistakes through deterministic checks (tests, LSP diagnostics, errors), but
reasoning, analysis and ML-methodology mistakes (leakage, the wrong split or metric, conclusions within noise) slip
through. With an advisor (`advisor` / `full`), `roles.supervision` decides where the strong model reviews the builder's
work. Each level is a set of **checkpoints**:

| Checkpoint | Level | When | On points |
|---|---|---|---|
| `PLAN` | light | before the first file change (or the written plan in `/plan`) | the change is NOT EXECUTED; the builder adjusts the plan |
| `REPEATED_FAILURE` | light | the same check failed twice after edits | points appended to the failing output |
| `BEFORE_DONE` | light | the task ends with file changes (full diff) | the builder addresses them, then finishes |
| `ANSWER` | standard | the task ends **without** file changes with an answer of at least `answer_min_chars` (400): the answer is checked against the evidence (every tool call of the task with a short result, recorded experiment metrics) | one revision of the answer |
| `BEFORE_RUN` | standard | before an experiment / long run starts (`run_command` / `start_process` with `experiment = true`, or a command `/exp` detects): the command and arguments, the agent's changes since the last run, recent runs, the ledger goals | the run is NOT EXECUTED; the builder fixes the change or config (or says why not) and starts it again. The re-review gets the earlier points, the builder's reply and the changes since, and raises only what is still open (up to `max_run_reviews`; at the cap a notice lists the points not confirmed as resolved). A notice says which run was held back and why |
| `RESULTS` | standard | a recorded run finished or was stopped: the builder's first reading of the metrics, with the `/exp` comparison (deltas vs the previous and the best run) and the goals | the builder corrects its interpretation before acting on it |
| `FAILURE` | standard | the first failure of a check after edits (at most `max_failure_reviews` per task) | points appended to the failing output |
| `CRITICAL_EDIT` | standard | an edit of a file matching `critical_globs` (default `**/*loss*`, `**/*metric*`, `**/eval*`, `**/*dataset*`, `**/*split*`, `**/*config*`, `**/*config*/**`), before it is applied | NOT EXECUTED; the builder revises it, or re-issues it unchanged to disagree (then it applies) |
| `PROGRESS` | strict | every `progress_every_steps` (8) builder steps: task, plan, recent actions, changed files | the builder gets back on track |
| `EVERY_EDIT` | strict | every edit, before it is applied | as `CRITICAL_EDIT` |
| `STRONG_PLAN` | strict | `/plan` runs on the advisor model (like Claude Code's opusplan); execution returns to the builder | – |

- **Default:** `standard` whenever an advisor is configured. `light` keeps the original three checkpoints
- **Override single checkpoints** with `roles.advisor.checkpoints = { BEFORE_RUN = false, PROGRESS = true }`;
  `/supervision <level>` (`:CoagentSupervision`) changes the level for the session
- **Answers:** `LGTM`, at most 6 numbered points (handed to the builder, which must address them or explain why not), or
  `BLOCK: <reason>` for a serious problem (data leakage, evaluation on the wrong data, a destructive change, results about
  to be reported wrongly). **A BLOCK stops the action and pauses the task** (winbar `paused (advisor BLOCK)`, notification
  `blocked`), showing the reason. It never continues by itself: `/resume` hands the reason to the builder (the blocked step
  did not run), a new message starts over, `/stop` ends the task
- **Verification tools:** with `roles.advisor.tools = 'read'` (default for standard / strict) the advisor may call
  read-only tools (`read_file`, `search`, `glob`, `list_dir`, LSP, `diagnostics`, `git_diff`, `git_status`,
  `experiments`) up to `max_tool_steps` (4) times per checkpoint to verify claims instead of trusting the brief. Results
  are clipped to `max_tool_result_bytes` (4000); calls and results are appended to its history (never rewritten). Other
  tools are refused. `tools = 'none'` sends briefs only
- **Visibility:** the winbar shows the advisor's activity for the task (`adv 3✓ 1!` = 3 LGTM, 1 with points; `adv BLOCK`);
  each checkpoint is a timeline item with its name and points; the task summary lists every checkpoint and its result;
  `:CoagentUsage` shows the advisor's requests and tokens (task and session) and the checkpoint counts
- **'auto' as the builder:** a one-time warning. `auto` may pick lighter models per request (less accurate) and every
  switch breaks prompt caching; pin a builder model
- **The strong model as the builder:** `/strong <task>` (`:CoagentStrong`) runs one task with `roles.strong_model` (else
  the advisor model; its `advisor_effort`) and then reverts. `roles.escalate_on_repeated_failure = true` finishes a task
  on the strong model after a REPEATED_FAILURE. While the builder runs on the advisor's own model, the advisor does not
  review it. **Switching the builder's model costs a one-time prompt-cache miss**: that model has no cache for this
  conversation yet, so its first request bills the whole history as fresh input (and the first request back on the
  builder's model too, if its cache expired meanwhile)
- **Budgets:** advisor tokens count toward the task, session and monthly budgets. Once a budget reaches
  `limits.budget_warn_at` (0.8), checkpoints still run (quality first) but `PROGRESS` is skipped
- Caps per task: `max_run_reviews` (3), `max_results_reviews` (3), `max_failure_reviews` (2), `max_edit_reviews` (12; the
  same file gets at most two rounds of points in a row)

**Token impact per level** (each review = the advisor's system prompt and history, mostly from the prompt cache, plus a
new brief of roughly 1–4k tokens and a short answer of 0.1–0.5k; each verification tool call adds one advisor request with
a result of at most ~1k tokens). Multiply by the advisor's price in `usage.rates` for a credit estimate; `:CoagentUsage`
shows the actual advisor tokens.

| Level | Advisor reviews per task (typical) | Notes |
|---|---|---|
| `light` | 0–3 (PLAN and BEFORE_DONE for an editing task; none for a question) | briefs only, no tools: the cheapest |
| `standard` | an editing task 2–4; a question 1 (ANSWER); an ML iteration (config edit + run + results) about 4–6 | plus up to 4 tool calls per review |
| `strict` | standard + one per edit + one per 8 steps; the plan phase's requests are billed at the advisor model's price | for high-stakes runs; several times standard |

```lua
roles = {
  preset = 'advisor',
  advisor_model = 'strongest-model-id',
  supervision = 'standard',            -- 'light' | 'standard' | 'strict'
  strong_model = nil,                  -- /strong and escalation (nil = advisor_model)
  escalate_on_repeated_failure = false,
  advisor = {
    tools = 'read',                    -- 'none': briefs only
    max_tool_steps = 4,
    checkpoints = { PROGRESS = true }, -- add or remove single checkpoints
    critical_globs = { '**/*loss*', '**/*metric*', '**/eval*', '**/*dataset*', '**/*split*', '**/*config*', '**/*config*/**' },
    answer_min_chars = 400, progress_every_steps = 8,
  },
},
```

ML projects: see [docs/ml-workflow.md](docs/ml-workflow.md) (Japanese) for the recommended setup.

## Reasoning effort

Sets how much reasoning models "think". The default is `nil` (not sent = server default).

```lua
opts = {
  reasoning_effort = 'medium',  -- 'minimal' | 'low' | 'medium' | 'high'
  roles = {
    explorer_effort = 'low',    -- per-role override ('off' = never sent for that role)
    advisor_effort = 'high',
    -- builder_effort = nil,    -- nil = use reasoning_effort
  },
}
```

- Change it for this session only with `/effort high`, for one role with `/effort low explorer`, stop sending it with
  `/effort off`, and return to the configured value with `/effort default` (`:CoagentEffort` is the same; without arguments
  it offers a list). Saved with the session
- Precedence: session per-role > session-wide > config `roles.<role>_effort` > config `reasoning_effort`
- The winbar model shows e.g. `gpt-5 effort:high`; `:CoagentUsage` shows the per-role settings and how often each effort was
  actually sent
- **Higher effort means more reasoning tokens, so more cost / quota** (and slower answers)
- Ignored with model `auto` (the server picks the model, so it is not sent)
- Supported levels differ per model. With CopilotChat versions that expose them from the model list (`/models` API
  `capabilities.supports.reasoning_effort`), the level is clamped to the nearest one the model supports, with a notice
- If a model rejects it with HTTP 400, the request is resent once without effort and the model is not sent effort again
  (until Neovim restarts). No resend on 401/403
- It is sent only as `reasoning_effort` (Chat Completions) / `reasoning.effort` (Responses API) in the request body.
  Authentication, headers, endpoints and client identification stay exactly as CopilotChat sends them (details in
  [docs/compatibility.md](docs/compatibility.md))

## Context length

- The winbar shows the last request's usage against the model's context limit, e.g. `ctx 12k/128k 9%` (with Auto, the limit
  of the model the server actually used). Details in `:CoagentUsage`
- **Nothing the model saw is lost.** A tool output longer than `limits.max_tool_output_bytes` (24 KB) reaches the model as
  its head and tail plus `[full output: N bytes, M lines, saved: recall_output(id="...")]`, and the whole output is saved
  (redacted, 0600) in `stdpath('state')/coagent/outputs/<project>/<session>/`. With the `recall_output` tool the agent reads
  any range of it, or the lines matching a query, instead of re-running the command or re-reading the file
- Above 70% of the limit, older tool outputs are shortened first (their first lines and error lines stay, and the full text
  is saved the same way and named in the shortened text). Shortening goes straight down to 60% and the boundary is recorded
  and kept until the limit is exceeded again, so the beginning of what is sent stays the same and provider prompt caches keep
  hitting (Copilot bills by tokens). After compaction the winbar shows `compacted` (`*` when narrow)
- If shortening old outputs is not enough, the older turns are **summarized with one request** (like `/compact summary`,
  automatically, during the task) instead of being cut. Each summary needs enough new turns to summarize (at most 10
  per task). Only when the summary fails are the oldest turns dropped, leaving a note with
  their saved outputs. `context.auto_summary = false` goes back to dropping; `context.archive_outputs = false` saves nothing;
  saved outputs of sessions untouched for `context.archive_days` (30) are deleted
- `/compact` compacts by hand without waiting for the limit (moves the boundary to just before the last 8 messages and saves
  it; no request). `/compact summary` summarizes older turns with one request and sends that single summary from then on.
  Both change the beginning of what is sent, so **the next request misses the prompt cache once**. The session history
  itself is unchanged (elision / replacement happens only when sending). Not available while the agent works
- **What a summary keeps** (auto or `/compact summary`, like Codex's compaction):
  - Sent as they are: your first message (the task) and the last 8 messages.
  - Your own later messages, **word for word** beside the summary (what you typed, without the attached file contents):
    newest first, whole, up to `context.keep_user_tokens` (20k) and a quarter of the context budget. A message is never
    cut: from the first one that does not fit whole, it and the older ones go into the summary in full, and the summary
    carries their instructions. Instructions written elsewhere and sent in several parts are not paraphrased away.
  - The summary is a handoff for the next request, in sections: goal and constraints, progress, decisions and dead ends,
    files, commands and results (with `recall_output` ids), current work, next steps.
  - Its length: about 15% of what it covers, at least 800 tokens, at most `context.summary_max_tokens` (4000). It is
    re-sent with every later request, so the cap is a cost; your messages carry the instructions, so it need not. A reply
    longer than 1.5x the cap keeps its beginning and end.
  - It is written by the model that wrote the conversation (the lead's under a lead).
- **Summarize to save tokens.** `context.auto_compact_tokens` (off) also summarizes at a task's first request when the
  session is over that many tokens, long before the budget forces it. It costs one summary request and one cache miss;
  every later request is then shorter, so it pays when the same work goes on. For a separate task `/new` is cheaper

## Saved sessions

- Location: `stdpath('state')/coagent/sessions/<project>-<hash>/<id>.json` (directory 0700, files 0600)
- Content: the conversation (your instructions, model answers, tool results), the timeline, and before/after content of
  changed files
- Tool results are clipped and masked before saving. `session.save_tool_output = false` does not save tool output;
  `session.persist = false` saves nothing
- Authentication tokens are never saved (CopilotChat manages authentication)
- The experiment log lives next to them: `stdpath('state')/coagent/experiments/<project>-<hash>.jsonl` (0600; see
  "Experiment log"), and so does the project ledger: `stdpath('state')/coagent/ledger/<project>-<hash>/` (0700 / 0600;
  see "Project ledger")
- **When to start a new session.** Every request reads the whole conversation again (from the prompt cache at about a
  tenth of the price), so a long session makes each step dearer. After a task, once the conversation reaches
  `session.suggest_new_tokens` (100k) input tokens, a line says so: a separate next task is cheaper with `/new <task>`
  (a new session with the same settings; the project ledger carries the decisions and findings over), and going on
  with the same work, `/compact summary` makes the conversation smaller. Shown once, again at 1.5x; local, no request;
  `0` turns it off. When instructions are written elsewhere (another chat), they can start with `/new` where a new
  session fits: the session is created and the instruction sent in one step

## Limitations

- CopilotChat's client tracks one request at a time. Sending from CopilotChat's regular chat interrupts the agent's
  in-flight request and the task becomes "paused (interrupted)" (resume with `:CoagentResume`)
- Models without tool calling do not work (a warning is shown)
- The sandbox restricts writes only (not reads or network)
- No automated test talks to the real GitHub Copilot (verified with a mock LLM and the real CopilotChat client over fake HTTP)

## Development

```bash
make test
```

```bash
make test-file F=tests/controller_spec.lua
```

```bash
make eval
```

`make eval` runs the reproducible 6-condition (`Baseline`, `A`–`E`) × 6-task evaluation harness in isolated temporary workspaces (`mock` mode by default, CI-safe; opt-in `EVAL_MODE=live` for CopilotChat).

```bash
nvim -l scripts/screenshot.lua 80 24
```

`scripts/screenshot.lua` runs the demo in a child Neovim and prints the actual screen as text through the UI protocol.

Design documents (in Japanese):

- [docs/architecture.md](docs/architecture.md) — structure, events, state machine, safety model
- [docs/runtime-orchestration.md](docs/runtime-orchestration.md) — Runtime-Agnostic Research & Development Orchestration (two-layer architecture, official adapters, A–H evaluation, terms compliance)
- [docs/extension-design.md](docs/extension-design.md) — design & evaluation of Repository Intelligence, Minimal Harness, and Self-managed Context
- [docs/manual.md](docs/manual.md) — user manual
- [docs/ml-workflow.md](docs/ml-workflow.md) — step-by-step guide for ML projects (existing repository / from data only)
- [docs/compatibility.md](docs/compatibility.md) — compatibility with CopilotChat.nvim
- [docs/adr/0001-architecture.md](docs/adr/0001-architecture.md) — architecture decision record
- [docs/research/phase1-copilotchat-investigation.md](docs/research/phase1-copilotchat-investigation.md) — technical investigation
- [docs/progress.md](docs/progress.md) — implementation and verification log per phase

The Vim help (`:help coagent`) is in English.

## License

[MIT](LICENSE)

## Acknowledgments

- This plugin uses the authentication and API communication of [CopilotChat.nvim](https://github.com/CopilotC-Nvim/CopilotChat.nvim). Thanks to the CopilotChat.nvim maintainers and contributors.
- The **Minimal Harness** (`harness.profile = "minimal"`) and **Self-managed Context** (`context.management = "agent" | "hybrid"`) features were inspired by [Microsoft FreeHand](https://github.com/microsoft/FreeHand) (MIT License; *"Freehand: The Bitter Lesson Comes to Agent Harnesses"*, arXiv:2612.02442), implemented natively in Lua and adapted to `coagent.nvim`'s workspace, permission, approval, and immutable-history architecture.
