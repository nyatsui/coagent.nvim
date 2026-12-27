---@class Coagent.Config
local defaults = {
  -- Model id from CopilotChat (`:CoagentModel` to pick). nil = CopilotChat's configured model.
  model = nil,
  temperature = 0.1,
  -- Reasoning effort sent with model requests: nil (do not send) | 'minimal' |
  -- 'low' | 'medium' | 'high'. Higher effort spends more reasoning tokens
  -- (cost/quota). Ignored for the 'auto' model; models that do not support it
  -- get the request without it. Per role: roles.<role>_effort. `/effort`.
  reasoning_effort = nil,

  -- Model roles (opt-in). preset: 'single' (default: the selected model does
  -- everything) | 'advisor' | 'explorers' | 'full' | 'lead' (the strong model
  -- leads - plans, decides, verifies - and hands pieces of work to a worker on
  -- the selected model with the `worker` tool; lead_model, else strong_model /
  -- advisor_model; the lead uses advisor_effort, the worker builder_effort). Each role keeps its own
  -- history; only summaries/briefs travel between roles (cache friendly).
  -- Models default to the selected model. Repository files cannot set these.
  roles = {
    preset = 'single',
    explorer_model = nil,
    advisor_model = nil,
    lead_model = nil, -- preset 'lead': the lead (nil = strong_model, else advisor_model)
    worker_model = nil, -- preset 'lead': the worker (nil = the selected model)
    -- preset 'lead': per assignment
    -- max_continue_tokens: the largest worker context the lead may continue
    -- with continue_previous (each step re-sends it; past this a new worker
    -- that re-reads a few files costs less).
    -- share_ledger: include the stable project ledger digest in the worker's
    -- fixed system prefix (prompt-cache friendly across worker steps/assignments).
    -- shared_board: enable the task-scoped `task_board` tool (title index in
    -- briefs + on-demand full reads between lead and workers).
    worker = {
      max_steps = 30,
      plan_max_steps = 8,
      max_report_bytes = 6000,
      max_diff_bytes = 12000,
      max_continue_tokens = 30000,
      share_ledger = true,
      shared_board = true,
    },
    -- preset 'lead': a stronger worker for the assignments the cheap one fails
    -- (nil = none; e.g. the lead's model). coagent picks it, the lead does not
    -- choose freely: after `after_failures` failed assignments in a row (the
    -- worker ended without a report or at its step limit, its last command
    -- failed, or the lead marked the next one corrects_previous), after the
    -- critic's points (after_critic), and at most `lead_requests` times per
    -- task when the lead asks for it (strong: true). Back to worker_model
    -- after an assignment that succeeds. It starts with an empty context.
    worker_strong_model = nil,
    worker_strong = { after_failures = 2, after_critic = true, lead_requests = 1 },
    -- preset 'lead': what the lead reads itself (read_file / recall_output).
    -- Finding things and skimming long files is the worker's / explorers' job;
    -- the lead reads what it decides on or verifies. max_lines per call;
    -- past budget_bytes in a task, only reads up to verify_lines lines.
    lead_reads = { max_lines = 300, budget_bytes = 60 * 1024, verify_lines = 40 },
    -- preset 'lead': may the lead edit files and run commands itself? false
    -- (default): every edit and command goes to the worker on the cheaper
    -- model; the lead reads, plans, delegates and verifies (its requests
    -- re-send its whole context at the lead model's rate). true: the lead
    -- also does small steps itself.
    lead_hands = false,
    -- With an advisor (presets 'advisor' / 'full'): how closely it supervises
    -- the builder. nil = 'standard'. Each level is a set of checkpoints (more
    -- checkpoints = more advisor requests, each a brief of a few k tokens plus
    -- the advisor's growing, prompt-cached history):
    --   'light'    PLAN, REPEATED_FAILURE, BEFORE_DONE
    --   'standard' + ANSWER, BEFORE_RUN, RESULTS, FAILURE, CRITICAL_EDIT
    --   'strict'   + PROGRESS, EVERY_EDIT, STRONG_PLAN (/plan runs on the advisor model)
    -- `/supervision` changes it for the session.
    supervision = nil,
    -- Builder for `/strong <task>` and escalation. nil = advisor_model.
    strong_model = nil,
    -- After REPEATED_FAILURE, finish the task on the strong model.
    escalate_on_repeated_failure = false,
    -- How the result is checked when the agent is about to finish; the preset
    -- decides who works during the task, so any preset works with any of these.
    -- `/finalcheck` changes it for the session; `/finalcheck <name> <task>` for one task.
    --   'off'         no check of its own (with an advisor, its final review)
    --   'gate'        a quality gate (gate_model) checks the draft in one request; if
    --                 it fails, or the same check failed twice, the strong model
    --                 takes over (the switch costs a one-time cache miss)
    --   'critic'      an independent read-only critic (critic_model) reviews the
    --                 draft with its own history; the author revises it once
    --   'critic_loop' independent iterative review loop: structured Review Ledger,
    --                 isolated independent verification, incremental + final full
    --                 review rounds, fail-closed stop conditions (opt-in)
    -- Any non-'off' mode replaces the advisor's final review (BEFORE_DONE / ANSWER).
    final_check = 'off',
    -- Optional per-role runtime overrides (all nil by default = inherit session/default runtime
    -- or Runtime Routing; works 100% on GitHub Copilot native runtime when unset).
    -- Precedence: explicit task/node override > session role runtime > config role runtime
    --             > Runtime Routing > session runtime > config.runtime.default > 'native'.
    -- Deprecated / native-only: Lead/Worker preset runs strictly on the native harness;
    -- setting a non-native `lead_runtime` fails closed rather than silently falling back.
    lead_runtime = nil,
    builder_runtime = nil,
    critic_runtime = nil,
    gate_runtime = nil,
    supervisor_runtime = nil,
    prompt_director_runtime = nil,
    task_director_runtime = nil,
    gate_model = nil, -- nil = strong_model, else the lead's
    critic_model = nil, -- nil = strong_model, else the lead's, else the author's own (fresh context); best another family
    gate = { max_brief_bytes = 24000, answer_min_chars = 400 }, -- shorter answers without changes are not checked
    critic = {
      max_brief_bytes = 24000,
      tools = 'read',
      max_tool_steps = 4,
      max_tool_result_bytes = 4000,
      -- Iterative review loop options (`final_check = 'critic_loop'`):
      max_rounds = 5,
      max_no_progress = 2,
      max_same_failure = 2,
      independent_verification = true,
      allow_unsandboxed_verify = false, -- fail-closed: refuse potentially mutating verify commands when OS sandbox is unavailable
      final_full_review = true,
      blocking_severities = { 'P0', 'P1' },
      -- nil = 120000 ms on native Copilot runtime, or runtime.<rt>.timeout_ms on external runtimes.
      -- Set an explicit number to override for all runtimes.
      timeout_ms = nil,
      idle_timeout_ms = nil, -- nil = inherit runtime.<rt>.idle_timeout_ms (0 = disable idle timeout)
    },
    -- Unified trigger gate shared by `critic` and `supervisor` (no answer-length
    -- heuristics). When files were edited, both run immediately (0 extra calls).
    -- When no files were edited, decides whether review/supervision is needed:
    -- skips pure dialogue/consultations and ambiguous tasks where the agent is
    -- legitimately asking the user to clarify/confirm.
    --   'auto'       (default): lightweight check on a cheap model
    --   'edits_only' : only trigger critic & supervisor when files were edited
    --   'always'     : always run critic & supervisor
    review_gate = {
      mode = 'auto', -- 'auto' | 'edits_only' | 'always'
      model = nil, -- nil = judge.model, else worker_model, else builder_model
      timeout_ms = 10000,
    },
    -- Autonomous supervisor (`/supervise [on|off|default|<task>]`, `:CoagentSupervise`):
    -- acts on your behalf toward the overall goal (continues premature stops,
    -- re-reviews lightweight judge blocks on supervisor_model, and guides
    -- step/tool/time limit auto-resumes). Never overrides hard rules, manual
    -- /stop, token/credit budgets, or /plan approval waits.
    supervisor = false, -- boolean (or table { enabled = true, max_rounds = 5, ... })
    supervisor_model = nil, -- nil = critic_model, else strong_model, else lead_model, else advisor_model
    supervisor_opts = {
      max_rounds = 5, -- max autonomous CONTINUE nudges per task
      max_judge_overrides = 3, -- max lightweight-judge blocks Supervisor may allow per task (never hard rules)
      allow_judge_override = true, -- re-review lightweight judge blocks on supervisor_model
      auto_resume = true, -- use supervisor_model + ledger goal context for step/tool/time limit auto-resume
      max_extensions = 5, -- max limit extensions when supervisor is active
      tools = 'none', -- 'none' (default: 1 request per round, no tool schema overhead) | 'read'
      max_tool_steps = 4,
      max_tool_result_bytes = 4000,
      max_brief_bytes = 24000,
      judge_timeout_ms = 25000,
    },
    -- Prompt Director (`/director [on|off|auto|review|default|<task>]`, `:CoagentDirector`):
    -- pre-execution role that clarifies WHAT should be achieved and gathers
    -- concise context (conversation, Project Ledger, Capability Catalog, Skills)
    -- with bounded read-only tools into a structured Task Spec (v1) before Lead
    -- or Builder starts. Independent of role presets; disabled by default.
    prompt_director = {
      enabled = false,
      model = nil, -- nil = strong_model -> lead_model -> advisor_model -> critic_model -> builder_model
      effort = 'medium',
      mode = 'auto', -- 'auto' (inject guidance & run) | 'review' (approve / edit / skip before running)
      max_tool_calls = 5,
      max_context_bytes = 16000,
      max_output_tokens = 2000,
      on_error = 'passthrough', -- 'passthrough' (fallback to original prompt) | 'stop'
    },
    -- Task Director (`roles.task_director`, `graph`, `/graph`, `:CoagentGraph`):
    -- translates Task Spec / user request into a validated Task Graph (v1) and
    -- handles bounded adaptive replanning. Disabled by default (opt-in).
    task_director = {
      enabled = false,
      model = nil, -- nil = strong_model -> lead_model -> advisor_model -> critic_model -> builder_model
      effort = 'medium',
      mode = 'auto', -- 'auto' | 'review' | 'off'
    },
    -- Per-role reasoning effort (nil = use `reasoning_effort`; 'off' = never send).
    builder_effort = nil,
    explorer_effort = nil,
    advisor_effort = nil,
    explorer = { max_steps = 8, max_concurrent = 2, max_summary_bytes = 6000 },
    advisor = {
      max_brief_bytes = 16000,
      -- Override single checkpoints of the level: { BEFORE_RUN = false, PROGRESS = true, ... }
      checkpoints = {},
      -- 'read': the advisor may verify claims with read-only tools (read_file,
      -- search, glob, lsp, git_diff, experiments); 'none': briefs only.
      -- nil = 'read' for standard/strict, 'none' for light.
      tools = nil,
      max_tool_steps = 4, -- advisor tool calls per checkpoint
      max_tool_result_bytes = 4000, -- each result is clipped to this
      answer_min_chars = 400, -- ANSWER: shorter answers are not reviewed
      max_failure_reviews = 2, -- FAILURE reviews per task
      max_run_reviews = 3, -- BEFORE_RUN reviews per task
      max_results_reviews = 3, -- RESULTS reviews per task
      max_edit_reviews = 12, -- CRITICAL_EDIT / EVERY_EDIT reviews per task
      progress_every_steps = 8, -- PROGRESS: every N builder steps
      -- CRITICAL_EDIT: edits of matching files (workspace-relative) are
      -- reviewed before they are applied
      critical_globs = { '**/*loss*', '**/*metric*', '**/eval*', '**/*dataset*', '**/*split*', '**/*config*', '**/*config*/**' },
    },
  },
  -- Switch to these models (in order) when the selected model itself is
  -- unavailable or temporarily rate limited. Account-level limits, quota
  -- exhaustion, billing or access restrictions always stop instead of falling
  -- back. Empty = never switch automatically.
  fallback_models = {},

  -- Use CopilotChat.nvim only behind the scenes: never let agent activity open
  -- CopilotChat's chat window (e.g. for the GitHub login code). Messages appear
  -- in the agent panel and via vim.notify instead.
  hide_copilotchat_ui = true,

  usage = {
    show_in_bar = true, -- remaining Copilot quota in the panel status bar
    -- quotas never shown (status bar and :CoagentUsage). "Premium requests" is
    -- the legacy request-based quota and does not describe token billing.
    hide_quotas = { 'Premium requests' },
    refresh_after_task = true, -- re-fetch after every task (CopilotChat caches it for 5 minutes)
    show_tokens = true, -- requests/tokens of the running task ("6req 48k c91%") in the status bar
    -- token breakdown of each model response in the timeline
    -- ("in 12k (cached 11k, 92%) · out 450"), when the API reports it
    show_request_usage = true,
    -- Optional credit ESTIMATE (1 AI credit = $0.01). Copy the per-model prices
    -- (USD per 1M tokens) from GitHub's "Models and pricing" page; coagent does
    -- not fetch prices. Keyed by model id (the resolved model when using auto);
    -- `default` covers other models:
    --   rates = {
    --     ['claude-sonnet-4.6'] = { input = 3.00, cached = 0.30, cache_write = 3.75, output = 15.00 },
    --     ['gpt-5-mini'] = { input = 0.25, cached = 0.025, output = 2.00 },
    --   }
    -- (The older { per_1k_tokens = credits } form still works.)
    rates = nil,
    -- Monthly ledger (:CoagentUsage, /budget month, limits.max_monthly_*):
    -- coagent's own requests summed across sessions, projects and Neovim
    -- instances in stdpath('state')/coagent/usage/<YYYY-MM>.json (0600).
    -- The month starts on this day (1-31, clamped to the month's last day) at
    -- midnight local time.
    month_start_day = 1,
    dir = nil, -- nil = stdpath('state')/coagent/usage
  },

  -- Get the user's attention when the agent needs it. on: 'approval' | 'done'
  -- | 'failed' | 'paused' | 'limit' (a step/tool-call/time limit paused the task)
  -- | 'waiting' (the task delegated a subtask to another chat and waits for its result)
  -- | 'stopped' (the agent stopped a monitored training run)
  -- | 'blocked' (the advisor BLOCKed a step; the task is paused for you).
  -- bell: BEL to the terminal (tmux flags the window).
  -- desktop: notify-send (Linux) / osascript (macOS); generic text only, never
  -- prompt or code. only_when_unfocused: needs terminal focus reporting
  -- (tmux: `set -g focus-events on`), otherwise Neovim always counts as focused.
  notify = {
    on = { 'approval', 'done', 'failed', 'limit', 'waiting', 'stopped', 'blocked' },
    bell = true,
    desktop = false,
    only_when_unfocused = true,
  },

  -- 'supervised' (default): read tools run automatically, edits and commands need approval.
  -- 'readonly': only read/search tools are offered to and executable by the model.
  -- 'auto': workspace auto mode, only usable in workspaces listed in `auto.workspaces`
  --         (or enabled explicitly for the session with `:CoagentMode auto`).
  -- 'judge': a judge model decides whether commands run without asking (see `judge`);
  --          only in workspaces listed in `judge.workspaces` / `auto.workspaces` (or
  --          enabled explicitly with `:CoagentMode judge`).
  mode = 'supervised',

  -- Harness profile & feature toggles:
  --   'standard' (default): all feature groups enabled (100% backward compatible).
  --   'compact':  concise prompt + file/git tools (diff & hunk review) + shell +
  --               ledger/recall/skills + meter (omits LSP, background, experiments,
  --               todo, delegate to reduce per-request token overhead).
  --   'minimal':  FreeHand-inspired concise prompt + shell-centric toolset.
  -- Individual feature blocks can be overridden via `harness.features` or in a
  -- session with `/harness +<feature> | -<feature>`.
  -- Safety: in readonly/plan mode, run_command is never exposed.
  harness = {
    profile = 'standard',
    -- Optional overrides on top of the selected profile (nil = follow profile preset):
    features = {
      prompt_style = nil, -- 'full' | 'compact'
      fs = nil, -- read_file, edit_file, write_file, delete_file, list_dir, glob, search, read_symbol, diagnostics, git_*
      lsp = nil, -- lsp_* navigation & refactoring tools (7 tools)
      background = nil, -- start_process, wait_process, read_process_output, list_processes, stop_process
      experiments = nil, -- experiments tool + monitored-run prompt section
      todo = nil, -- todo tool + prompt + auto-nudges
      delegate = nil, -- delegate tool
      ledger = nil, -- ledger tool
      recall = nil, -- recall_output tool
      skills = nil, -- use_skill tool + <skills> section
      meter = nil, -- append a compact 1-line resource meter to tool outputs
    },
    -- Legacy / minimal-specific convenience options (still respected when profile == 'minimal'):
    minimal = {
      extra_tools = { 'ledger', 'use_skill', 'context', 'recall_output' },
      background = false,
      meter = true,
    },
  },

  -- Plan phase (/plan <task>, :CoagentPlan): the agent first investigates with
  -- read/search tools only and writes a plan (steps, files, verification,
  -- risks) that you approve, revise or discard before anything changes.
  -- default = true: every new task starts with a plan (/go <task> skips it).
  plan = {
    default = false,
  },

  -- Research Mode (`/research [on|off|mode|rq|plan|analyze|review|status|next|report|loop]`,
  -- `:CoagentResearch`): opt-in scientific/experimental research profile (hybrid
  -- architecture: Research Profile + Evidence Ledger + optional bounded Research Loop).
  -- Disabled by default (`enabled = false`); zero impact on normal mode.
  research = {
    enabled = false,
    granularity = 'advisory', -- 'advisory' | 'planning' | 'execution' | 'iterative'
    builtin_skills = true, -- expose bundled domain-agnostic `skills/research/*` when enabled
    evidence_ledger = true, -- use `research.md` Evidence Ledger inside existing Ledger
    scientific_review = true, -- append scientific validity criteria to Critic & Supervisor
    multi_perspective_review = false, -- optional 2-perspective (Methodologist + Skeptic) Critic pass
    director_lens = true, -- enrich Prompt Director with Research Director lens when enabled
    loop = {
      max_iterations = 5, -- hard cap on iterative research cycles
      max_no_insight = 2, -- stop after N consecutive cycles without new insight
      max_duration_ms = 2 * 3600000, -- 2h wall-clock limit
      require_rq_approval = true, -- RQ changes require explicit user approval
      stop_on_resolved = true, -- stop automatically when target hypothesis is supported/refuted
    },
    init = {
      use_llm = true, -- hybrid (deterministic-first + optional 1-request LLM structuring); false = --local
      auto_apply = false, -- false = preview proposal and require `/research init apply`
      max_files = 60, -- max candidate repo files scanned per run
      max_total_bytes = 120000, -- total byte budget read per run
      max_file_bytes = 16000, -- per-file byte cap
      max_pdf_files = 5, -- cap on PDF/Office documents converted when documents.enabled = true
      max_llm_requests = 1, -- hard cap on LLM requests per init/refresh run
      include_git_log = true, -- read recent commit subjects (read-only)
      git_log_limit = 20,
    },
  },

  -- Evidence-driven Loop (`evidence_loop`): opt-in deterministic verification
  -- & bounded repair/retry loop on top of the Agent Loop (disabled by default).
  evidence_loop = {
    enabled = false,
    max_attempts = 3,
    max_same_failure = 2,
    max_no_progress = 2,
    require_verification_on_edits = true,
  },

  -- Task Graph Engine (`graph`, `/graph`, `:CoagentGraph`): opt-in explicit
  -- DAG/bounded-cycle task execution engine driven by Task Director.
  -- Disabled by default (`enabled = false`); zero overhead on simple tasks.
  graph = {
    enabled = false,
    mode = 'auto', -- 'auto' | 'review' | 'off'
    max_nodes = 20,
    max_node_attempts = 3,
    max_replans = 3,
    max_concurrency = 1,
    combine_with_prompt_director = false,
  },

  -- Continuous Code & Research Consolidation (`/ledger audit`, `/ledger consolidate`,
  -- `/exp manifest|reproduce|archive`, `/research audit`): automatic consolidation
  -- is strictly disabled by default (`auto = false`).
  consolidation = {
    auto = false, -- never auto-consolidate without explicit user command/approval
    builtin_skills = false, -- opt-in bundled verified-consolidation skill
    default_strategy = 'refactor', -- 'refactor' | 'rebuild' | 'archive'
  },

  -- Budget-Aware Counterfactual Model Routing (`/route`, `:CoagentRoute`):
  -- Opt-in task-admission & role-boundary model routing with Model Performance
  -- Ledger, Method A (zero-LLM post-hoc critic), Evaluation Scheduler,
  -- Method B (partial re-execution), and Method C (isolated worktree branching).
  -- Disabled by default (`mode = 'disabled'`); zero impact on normal mode.
  routing = {
    mode = 'disabled', -- 'disabled' | 'observe' | 'recommend' | 'evaluate' | 'adaptive'
    candidates = {}, -- curated candidate model ids (empty = derive from configured roles/fallbacks)
    allowed_models = nil, -- optional strict allowlist of permitted candidate models
    respect_explicit_model = true, -- explicit /model, /strong, or opts.model always wins
    min_quality = 0.70, -- absolute empirical quality floor for adaptive cost optimization
    max_quality_drop = { low = 0.12, medium = 0.06, high = 0.02 }, -- max allowable quality drop vs default model by difficulty
    explore_rate = 0.08, -- epsilon exploration floor (also keeps OPE propensities > 0)
    ucb_c = 0.25, -- UCB exploration bonus coefficient
    stale_version_weight = 0.25, -- weight multiplier for records from older model versions
    budget_pressure_ratio = 0.80, -- increase cost sensitivity / lower effort past this budget ratio
    dir = nil, -- optional override for routing ledger storage directory
    weights = {
      quality = 1.0,
      cost = 0.25,
      latency = 0.05,
    },
    eval_budget = {
      max_share = 0.15, -- max share of session token budget spent on counterfactual evals (0 = disable eval spend)
      max_calls_per_session = 6, -- max counterfactual LLM calls per session
      max_tokens_per_session = nil, -- optional hard token cap for evals per session
      max_credits_per_session = nil, -- optional hard estimated credits cap for evals per session
      max_branches_per_task = 1, -- max Method C branches per task
      cooldown_tasks = 2, -- minimum primary tasks between automatic evals
      min_voi = 0.22, -- minimum Value-of-Information score to trigger automatic eval
      random_sample_rate = 0.05, -- small unbiased random audit rate to avoid failure-only bias
      control_rate = 0.15, -- fraction of branches paired with a same-model control rerun
      roi_warmup_evals = 6, -- evals before ROI brake may throttle
      roi_halt_evals = 12, -- evals before negative ROI auto-pauses automatic evals
      auto_branch = false, -- automatic post-task Method C branching (opt-in; manual `/route eval` always works)
    },
    -- Counterfactual Execution Routing: optimizes execution topology
    -- (single_cheap / single_strong / lead_worker / consultative) + dynamic
    -- mid-task transitions + bidirectional model consultation (opt-in).
    execution = {
      enabled = false, -- opt-in; when false, preserves model-only routing behavior
      objective = 'balanced', -- 'economy' | 'balanced' | 'quality' (preset resolving onto weights/floors)
      profiles = {
        single = true,
        lead_worker = true,
        consultative = true,
      },
      dynamic_transition = true, -- allow model-initiated safe-boundary transitions
      model_initiated_consultation = true, -- allow `consult` tool in lead_worker & consultative topologies
    },
  },

  -- Workspace root. nil = git root of cwd, or cwd.
  root = nil,

  -- Long conversations: nothing the model saw is lost.
  -- Prompt cache. keepalive (opt-in, disabled by default to avoid automated
  -- background pings): when enabled = true, while a task waits (an approval,
  -- a worker assignment, a long command), re-send the builder's (lead's) last
  -- request every interval_ms with one short line asking for "OK", so its
  -- prefix stays in the cache. Only when the request had min_input_tokens or
  -- more and the cache was seen working; stops max_ms after the builder's last
  -- request, or when a ping finds no cache hits. Pings count as role "keepalive".
  cache = {
    keepalive = { enabled = false, interval_ms = 4 * 60000, max_ms = 30 * 60000, min_input_tokens = 30000 },
  },

  context = {
    -- Context management mode:
    --   'auto'   (default): coagent manages compaction automatically (100% backward compatible).
    --   'agent': expose the `context` tool (inspect / drop_outputs / replace / compact / restore)
    --            so the model manages its own active context; automatic proactive summarization
    --            is off (a hard-budget safety net remains).
    --   'hybrid': expose the `context` tool with an advisory hint at `agent_hint_ratio` of budget,
    --             while keeping auto-compaction as a safety net.
    management = 'auto',
    agent_hint_ratio = 0.65,
    -- Tool outputs cut at limits.max_tool_output_bytes, or shortened when the
    -- conversation nears the context budget, are saved in full (redacted) in
    -- stdpath('state')/coagent/outputs/<project>/<session>/ (0600); the
    -- shortened text names them and the agent reads any part back with the
    -- recall_output tool (no re-run).
    archive_outputs = true,
    archive_days = 30, -- saved outputs of sessions untouched this long are deleted
    archive_dir = nil, -- nil = stdpath('state')/coagent/outputs
    -- When shortening old outputs is not enough, summarize the older turns
    -- with ONE request (like /compact summary) instead of truncating or
    -- dropping them. false: drop the oldest turns (a short note remains).
    auto_summary = true,
    -- Also summarize at a task's first request when the session's context is
    -- over this many tokens (to save tokens, long before the budget forces
    -- it). One summary request and one cache miss, then every later request
    -- is shorter: worth it when the same work goes on. nil = off.
    auto_compact_tokens = nil,
    -- A summary (auto or /compact summary) is a handoff: goal and
    -- constraints, progress, decisions and dead ends, files, commands and
    -- results, current work, next steps. About 15% of what it covers, at
    -- least 800 tokens, at most summary_max_tokens: it is re-sent with every
    -- later request.
    summary_max_tokens = 4000,
    -- Your own messages in the summarized turns stay word for word beside the
    -- summary (newest first, at most this many tokens and a quarter of the
    -- context budget, whole: from the first that does not fit, it and the
    -- older ones go into the summary; the first message always stays).
    -- 0 = summary only.
    keep_user_tokens = 20000,
  },

  -- Settings changed from inside Neovim (/config set, /update-config,
  -- /config edit) are saved here as JSON and applied on top of setup() opts
  -- at every start. nil = stdpath('state')/coagent/settings.json; false = off.
  -- Point it into your dotfiles to keep the changes there.
  settings_file = nil,

  limits = {
    -- Brakes against runaway loops (every request resends the history and
    -- costs tokens). Reaching one of these three PAUSES the task (after the
    -- progress check below);
    -- :CoagentResume / /resume continues it with fresh counters.
    -- At max_steps / max_tool_calls / max_duration_ms, one progress check
    -- (role "progress", a few thousand tokens) first looks at what the agent
    -- did: making progress -> it goes on with fresh counters (at most
    -- max_extensions times); going in circles or needing you -> it pauses.
    -- on_limit = 'pause': always pause. Token and monthly budgets always pause.
    on_limit = 'review',
    max_extensions = 3,
    review_model = nil, -- nil = judge.model, else the selected model
    max_steps = 40, -- LLM requests per task
    max_tool_calls = 120, -- tool executions per task
    max_duration_ms = 30 * 60 * 1000, -- active wall clock per task (approval waits and wait_process excluded)
    max_identical_failures = 3, -- same tool+args failing repeatedly -> stop
    max_identical_calls = 4, -- same tool+args with the same result, no edit in between -> stop (warned once before)
    max_consecutive_denials = 3, -- user rejected N actions in a row -> stop
    max_request_retries = 2, -- transient API errors
    -- A request that cannot reach the model (network errors, a 502/503/504,
    -- or a model list CopilotChat could not fetch -> "Model not found") waits
    -- and tries again (2s, 4s, ... up to 1 min apart) for at most this long,
    -- then fails as before. No tokens are spent while waiting; /stop ends it.
    -- 0 = do not wait.
    network_wait_ms = 10 * 60 * 1000,
    max_tool_output_bytes = 24 * 1024, -- tool result size sent back to the model
    -- Token budgets (nil = none). Reaching one pauses the agent at the next step
    -- boundary (resumable with /resume; a running training process keeps going).
    -- `/budget` overrides them for the session.
    max_task_tokens = nil, -- per task (all roles: builder, explorers, advisor, judge, ledger, monitor checkpoints)
    max_task_credits = nil, -- per task, from the usage.rates estimate (only with rates)
    max_session_tokens = nil, -- per session
    -- Monthly budgets across sessions and projects (see usage.month_start_day).
    -- Only coagent's own requests count (not VS Code, CopilotChat chats or other
    -- tools). `/budget month` overrides the credit budget for the current month
    -- in every instance.
    max_monthly_credits = nil, -- from the usage.rates estimate (only with rates)
    max_monthly_tokens = nil, -- works without rates (counted per budget_counts)
    -- 'billed_equivalent': uncached input + cache writes + output + 0.1 x cached input
    -- (what drives the bill); 'total': all tokens
    budget_counts = 'billed_equivalent',
    budget_warn_at = 0.8, -- one notice at this fraction of a budget
    max_read_bytes = 256 * 1024, -- largest file the model may read at once
    -- edit_file only changes lines the model read (read_file) in their current
    -- form, or wrote itself; write_file only replaces a file it read in full.
    -- Stops edits based on guesses about unread text or an old version.
    edit_requires_read = true,
    context_budget = nil, -- tokens; nil = 70% of model max input tokens (fallback 64k)
  },

  commands = {
    shell = nil, -- nil = $SHELL if bash/zsh/sh, else /bin/sh
    default_timeout_ms = 120 * 1000,
    max_timeout_ms = 15 * 60 * 1000,
    max_output_bytes = 2 * 1024 * 1024, -- kept for display; the model gets a truncated view
    env = { PAGER = 'cat', GIT_PAGER = 'cat', GIT_TERMINAL_PROMPT = '0', NO_COLOR = '1' },
    -- Automatically detect a workspace-local Python venv (.venv / venv / .conda / env)
    -- and prepend its bin/ to PATH (with VIRTUAL_ENV) for local run_command / start_process,
    -- so the agent can invoke python/pytest directly without `source .../activate`.
    auto_venv = true,
    -- Optional OS sandbox for commands: 'off' | 'auto' (use sandbox-exec/bwrap when available).
    -- Applied to auto-approved commands in auto mode, and to every command when `sandbox_all` is true.
    sandbox = 'auto',
    sandbox_all = false,
    sandbox_writable = {}, -- extra writable paths besides workspace and temp dirs
    -- With a terminal attached (:CoagentTerminal attach): 'terminal' runs
    -- run_command / start_process in it (except terminal.local_commands and
    -- on = 'local'); 'local' keeps every command local.
    target = 'terminal',
    -- Prefix rules ("always allow commands starting with `python train.py`"):
    -- when you press "always" on a command, you can save a rule for this
    -- project instead of allowing only that exact line. A rule allows the
    -- command with other arguments; anything that would ask anyway (dangerous
    -- patterns, deletes, network transfer, installs, outside or protected
    -- paths, skill scripts, $(...), variables, subshells, &) still asks.
    -- /rules lists / adds / removes them. Lists replace.
    prefix_rules = true,
    allow_prefixes = {}, -- rules for every project: { { 'python', 'train.py' }, { 'make', 'test' } }
    rules_file = nil, -- nil = stdpath('state')/coagent/command_rules.json (0600); false = do not save rules
    rule_env = nil, -- NAME=value prefixes a rule-allowed command may carry; nil = CUDA_VISIBLE_DEVICES, OMP_NUM_THREADS, ...
  },

  -- /review [session|uncommitted|staged|base <branch>|commit <sha>] [focus] [-- paths]:
  -- a code review of a diff in one request (no tools). Findings: timeline +
  -- quickfix list (:copen); /review fix [n ...] hands them to the agent.
  review = {
    model = nil, -- nil = roles.strong_model, else the selected model
    context_lines = 8, -- unchanged lines around each change
    max_diff_bytes = 160 * 1024, -- larger diffs are refused (narrow with -- paths)
    max_untracked_bytes = 64 * 1024, -- untracked files larger than this are left out (uncommitted)
    language = nil, -- language of the findings; nil = the focus's language, else the change's comments, else English
    open_quickfix = false, -- open the quickfix list (:botright copen) when there are findings
  },

  -- Your own terminal (:CoagentTerminal attach): run the agent's commands in a
  -- Neovim :terminal you prepared (ssh to a GPU server, conda / venv, cd to
  -- the project directory shared with this machine). Same permission checks
  -- as local commands; the OS sandbox does not apply there. coagent never
  -- types passwords or answers prompts.
  terminal = {
    -- programs that always run locally (a command made only of these)
    local_commands = { 'git', 'rg', 'grep', 'fd', 'find', 'ls', 'cat', 'head', 'tail', 'wc' },
    idle_ms = 400, -- no output for this long: the shell is at its prompt
    busy_wait_ms = 30000, -- wait this long for an idle terminal, then fail
    user_idle_ms = 2000, -- never send within this long after you typed into it
    -- no output for this long and a prompt-like last line ("Password:",
    -- "[y/N]", "...?"): stop and ask you to answer in the terminal
    input_wait_ms = 10000,
    scrollback = 100000, -- 'scrollback' of the terminal while a command runs
    poll_ms = 100,
    log_poll_ms = 500, -- background runs: read .coagent/logs/<id>.log this often
    probe_wait_s = 5, -- attach probe: wait for the probe file to show up (network share / CIFS caching)
  },

  lsp = {
    attach_timeout_ms = 4000, -- wait for a language server to attach to a freshly loaded file
    request_timeout_ms = 10000,
    max_results = 100,
  },

  -- Format files after the agent edits them (ALEFix-like). Default false:
  -- never automatic; /format or :CoagentFormat formats on demand.
  --   'changed'  only the lines the agent changed (range formatting; skipped
  --              when the formatter cannot format ranges)
  --   'file'     the whole file
  -- Uses conform.nvim when installed (lsp_format = 'fallback'), else an LSP
  -- client that formats. Results are recorded as agent changes (revertible).
  format_after_edit = false,
  format = {
    timeout_ms = 2000,
    filetypes = nil, -- e.g. { 'python', 'lua' }; nil = every filetype
  },

  -- After write_file/edit_file (and auto-format), wait briefly for the
  -- language server and append only NEW diagnostics to the tool result
  -- ("Diagnostics after this edit (new): path:line:col [source] message"), so
  -- the agent sees type errors / undefined names without running tests.
  -- Nothing is added (no tokens) when nothing new appears, no server is
  -- attached, or the server does not report within timeout_ms.
  diagnostics_after_edit = {
    enabled = true,
    min_severity = 'error', -- 'error' | 'warn'
    timeout_ms = 1500,
    max_items = 10,
    max_bytes = 2000,
  },

  background = {
    max_processes = 3, -- concurrent background processes (start_process)
    max_output_bytes = 1024 * 1024, -- retained output per process (tail)
    -- killed automatically after this (also the longest wait_process); not for
    -- experiment runs while experiments.monitor is enabled (see max_hours there)
    max_lifetime_ms = 2 * 60 * 60 * 1000,
    -- full raw output of every process in a log file, for `tail -f` in another
    -- terminal: <workspace>/.coagent/logs/<id>-<date>-<time>.log in a git
    -- repository (git-ignored locally, never searched by the agent), else
    -- stdpath('state')/coagent/logs/<project>/; log_dir = another folder
    log_files = true,
    log_dir = nil,
    max_log_bytes = 50 * 1024 * 1024, -- then rotated once (<name>.log.1 has the previous part)
    keep_logs = 50, -- logs of the newest runs kept after they end; older ones are deleted
    -- How a background process's output is shown (gp, <CR> on its item,
    -- :CoagentProcesses): 'terminal' = a Neovim terminal fed from
    -- the process's log, so colors, tqdm bars and \r updates look exactly as in your
    -- terminal; 'text' = the plain output panel.
    view = 'terminal',
    -- Environment for background processes, on top of commands.env: unbuffered
    -- Python output (otherwise logs arrive in large blocks), colors and a
    -- terminal width for progress bars. NO_COLOR = '' re-enables colors
    -- (commands.env turns them off for short commands).
    env = { PYTHONUNBUFFERED = '1', FORCE_COLOR = '1', NO_COLOR = '', TERM = 'xterm-256color', COLUMNS = '160' },
  },

  auto = {
    -- Absolute paths of workspaces where 'auto' mode may be enabled.
    workspaces = {},
    -- Commands that may run without approval in auto mode. Matched against the parsed argv
    -- prefix of a *simple* command (no pipes, redirects, substitutions, `;`, `&&`, ...).
    allowed_commands = {
      { 'pytest' }, { 'python', '-m', 'pytest' }, { 'python3', '-m', 'pytest' },
      { 'npm', 'test' }, { 'npm', 'run', 'test' }, { 'npm', 'run', 'lint' }, { 'npm', 'run', 'build' },
      { 'pnpm', 'test' }, { 'yarn', 'test' }, { 'npx', 'tsc' }, { 'npx', 'eslint' },
      { 'cargo', 'test' }, { 'cargo', 'build' }, { 'cargo', 'check' }, { 'cargo', 'clippy' },
      { 'go', 'test' }, { 'go', 'build' }, { 'go', 'vet' },
      { 'make', 'test' }, { 'make', 'lint' }, { 'make', 'check' },
      { 'ruff' }, { 'mypy' }, { 'eslint' }, { 'stylua', '--check' }, { 'luacheck' },
      { 'git', 'status' }, { 'git', 'diff' }, { 'git', 'log' }, { 'git', 'show' }, { 'ls' },
      -- File viewers (cat/grep/find...) are intentionally absent: the read_file/search/glob
      -- tools cover them with workspace and protected-file checks.
    },
    -- File writes allowed without approval in auto mode (globs relative to root). Empty = all.
    writable_globs = {},
    -- auto / judge: delete_file runs without approval only for files the agent
    -- created in this session (unchanged since) and files matching these globs
    -- (caches, temporary files); every other delete asks. `rm` and other
    -- deleting commands always ask. Lists replace.
    deletable_globs = { '**/__pycache__/**', '**/*.pyc', '**/.pytest_cache/**', '**/.mypy_cache/**', '**/.ruff_cache/**', '**/.ipynb_checkpoints/**' },
    -- Never auto-approved, even inside the workspace.
    protected_globs = { '.git/**', '.coagent/**', '.env', '.env.*', '**/*.pem', '**/*.key', '**/id_rsa*', '**/.ssh/**' },
  },

  -- Judge mode (:CoagentMode judge, like Claude Code's "auto" permission mode).
  -- Reads and workspace edits behave as in auto mode. Commands run WITHOUT the
  -- OS sandbox (GPUs, CUDA and your normal environment work) and without an
  -- allowlist: deterministic hard rules always ask first (dangerous patterns,
  -- deletes, writes outside the workspace, protected paths, remote shells
  -- and transfers, uploads, delegate); every other command is shown to a
  -- separate judge model that answers allow (run now) or ask. Downloads,
  -- package installs and outside reads (by commands and by read tools; not
  -- credentials) go to the judge flagged (see hard_rules). The judge can never override a hard rule, and any failure,
  -- timeout or malformed answer means ask. Trade-off: a command the judge allows runs with your full user
  -- permissions; the judge is a model and can be wrong.
  judge = {
    model = nil, -- nil = the builder model; a cheap fast model is recommended
    timeout_ms = 15000, -- no answer in time -> ask
    workspaces = {}, -- absolute paths where judge mode may be enabled (auto.workspaces count too)
    cache = true, -- remember verdicts per (command, cwd) for the session
    max_context_bytes = 12000, -- the action, command, notes and recent actions sent to the judge
    -- Budgets of their own: a request cut in the middle, or a script the judge
    -- cannot see whole, makes it ask. Scripts are sent only for commands that
    -- run them, each whole while they fit (about +7k tokens at most).
    max_request_bytes = 8000, -- your request (with an approved /plan: the plan too)
    max_script_bytes = 24000, -- the workspace scripts the command runs, as text
    -- Scripts of the agent (or uncommitted / untracked) that do not fit in
    -- max_script_bytes are reviewed IN FULL first by a separate request (in
    -- parts of review_chunk_bytes): what they read, write, delete, contact,
    -- run and the secrets they touch. Once per content for the session; the
    -- judge (and you, when it asks) get that review. Role "judge_review".
    review_chunk_bytes = 60000,
    review_timeout_ms = 60000,
    -- 'read': the judge may read workspace files itself (an imported module,
    -- a script a wrapper calls, a config), at most max_tool_steps requests;
    -- 'none': only what coagent sends. Its reads never ask and do not count
    -- as the agent's (read-before-edit).
    tools = 'read',
    max_tool_steps = 4,
    max_tool_result_bytes = 6000,
    -- Who gets the judge's 'ask': 'user' (you approve or deny) or 'agent'
    -- (like Claude Code's auto mode: the command is blocked and the agent gets
    -- the reason, then takes a safer way or stops and tells you; /judge
    -- blocked lists them, /judge allow <n> approves one for a retry). After
    -- max_sent_back in a row its asks come to you until you answer one
    -- (approve or deny);
    -- after max_sent_back_total in a session, until /judge resume. Hard rules
    -- and judge failures still ask you.
    on_ask = 'user',
    max_sent_back = 3,
    max_sent_back_total = 20,
    -- 'judge' (like Claude Code's auto mode): downloads (curl / wget),
    -- package installs and paths outside the workspace a command only reads
    -- go to the judge, flagged and held to a higher bar. Writes outside the
    -- workspace, deletes, remote shells and transfers, uploads, protected
    -- files and skill scripts always ask. 'ask': all of them always ask.
    hard_rules = 'judge',
    -- Your standing rules for the judge (a string or a list of lines), e.g.
    --   { 'Running python scripts in src/ and scripts/ for training or evaluation is fine.',
    --     'Writing under outputs/ and runs/ is fine.' }
    -- Only from your config: repository files never set them. They cannot
    -- widen anything past the hard rules (those never reach the judge).
    instructions = nil,
    -- Allow simple, workspace-only commands matching auto.allowed_commands (pytest,
    -- cargo test, ruff, mypy, git status/diff/log/show, ls, ...) directly without a
    -- judge LLM round-trip. Dangerous patterns, outside/protected paths, denied flags
    -- and complex shell expressions still follow the normal judge/hard-rule path.
    allow_safe_commands = true,
    -- After this many 'ask' verdicts in a row (no judge allow and no approval
    -- of yours in between) the judge pauses: commands ask you directly until
    -- you approve one. 0 = never pause.
    pause_after = 3,
    -- Folders outside the workspace (datasets, results, a venv: { '/data',
    -- '../env' }; relative to the workspace root) that command arguments may
    -- name without forcing a question (the judge still decides), and that
    -- read tools (read_file, list_dir, search) read without asking, except
    -- secrets there (keys, tokens, .env, ~/.ssh-like folders). Writes and
    -- deletes outside the workspace always ask.
    allowed_paths = {},
    notify_on_allow = false, -- bell (notify.bell / notify.desktop) when a command ran without asking
  },

  -- Prompt templates, usable as /name in the input or :CoagentPrompt Name [text].
  -- Built-ins: explain, codereview, fix, optimize, docs, tests, commit.
  -- { Name = { prompt = '...', mode = 'readonly'|nil, description = '...', context = true } }
  -- The prompt is prepended to your text; #selection (visual) or #buffer is added
  -- unless the text names a source (context = false disables that). mode = 'readonly'
  -- limits that task to read/search tools; templates never raise the mode.
  -- Name = false removes a built-in. Only this config defines templates.
  prompts = {},

  -- `#references` in prompts.
  references = {
    url = true, -- #url:https://... fetches the page (GET, no cookies/auth) and attaches its text
    url_max_bytes = 32 * 1024, -- page text attached at most
    clipboard_max_bytes = 32 * 1024, -- #clipboard text attached at most
  },

  -- Images sent with a message: #image:path, #image (the clipboard), @shot.png,
  -- or the input's paste_image key. The model must accept images; each image
  -- costs input tokens (roughly 100-1500) every time the conversation is sent.
  images = {
    max_bytes = 5 * 1024 * 1024, -- larger files are refused (crop or shrink them)
    max_per_message = 5,
    dir = nil, -- nil = stdpath('state')/coagent/images (copies of the attached images)
    keep_days = 30, -- copies not used for this long are deleted
    -- the header the Copilot API expects on requests with images
    -- (Copilot-Vision-Request: true, as VS Code sends it); false = never sent
    vision_header = true,
    -- roles.preset = "lead": false = the lead's model gets the images' names
    -- only (no image tokens on every lead step); it has them read when needed
    -- (read_images: the worker model, or its own with reader "self"; worker
    -- images). true = they go to the lead with the conversation
    to_lead = false,
  },

  -- Documents (opt-in): PDF, Word (.docx; .doc through LibreOffice), PowerPoint
  -- (.pptx) and Excel (.xlsx, .xls) read as Markdown converted by MarkItDown.
  -- Needs Python with MarkItDown installed by you (coagent never installs it):
  --   python3 -m venv ~/.local/share/coagent-markitdown
  --   ~/.local/share/coagent-markitdown/bin/pip install 'markitdown[pdf,docx,pptx,xlsx,xls]' pypdfium2
  -- With enabled = true, @report.pdf / #file:report.pdf attach the converted
  -- Markdown (an overview and the first lines past max_attach_chars), the
  -- read_document tool reads any part (slides / sheets by name), and
  -- #docimage:<path>:<n> attaches one embedded image. false: no tool is
  -- offered and documents stay binary files, as before. The conversion runs
  -- locally (no network, no OCR, no image descriptions by a model, no macros).
  documents = {
    enabled = false,
    python = 'python3', -- the Python that has MarkItDown (e.g. '~/.local/share/coagent-markitdown/bin/python')
    timeout_ms = 120 * 1000, -- per conversion (a .doc includes the LibreOffice step); /stop cancels it
    max_file_bytes = 50 * 1024 * 1024, -- larger documents are not converted
    max_attach_chars = 12000, -- @file / #file attach the whole Markdown up to this, else an overview + the first lines
    extract_images = true, -- keep the embedded images of DOCX / PPTX / XLSX / PDF (listed; sent only with #docimage, as PNG when the model cannot take their type)
    max_images = 100, -- per document
    max_image_bytes = 20 * 1024 * 1024, -- per image (larger ones are skipped)
    max_images_total_bytes = 100 * 1024 * 1024, -- per document
    -- read_images with document + pages: pages / slides as pictures with their
    -- text, read by the worker model (or reader "self"); PDF needs pypdfium2
    -- in documents.python, PPTX / DOCX / DOC also LibreOffice
    max_pages_per_read = 10,
    -- .doc (Word 97-2003): converted to .docx by LibreOffice first (headless,
    -- a throwaway profile); converter = the soffice command or its full path
    legacy_doc = { enabled = true, converter = 'soffice' },
    -- converted Markdown and images, keyed by the file's content + settings +
    -- MarkItDown version (a changed file converts again)
    cache = {
      enabled = true, -- false: kept only until Neovim exits
      dir = nil, -- nil = stdpath('state')/coagent/documents
      keep_days = 30, -- entries not used for this long are deleted
      max_bytes = 500 * 1024 * 1024, -- past this the least recently used entries go
    },
  },

  -- PlotScope (https://github.com/nyatsui/plotscope): local-first interactive
  -- visualization server integration.
  --   'auto' (default): enabled automatically when the `plotscope` Neovim
  --     plugin is installed or `<workspace>/.plotscope/server.json` exists.
  --   true: always expose `plotscope` (read/visualize), `plotscope_export`
  --     (write), `/viz` commands, and `#viz[:<plot_id>]` references.
  --   false: disabled (zero tool schema overhead; `/viz on` still overrides
  --     per session).
  plotscope = {
    enabled = 'auto', -- 'auto' | true | false
    server_url = nil, -- nil = auto-discover (.plotscope/server.json, plotscope.nvim, $PLOTSCOPE_URL, or host:port)
    token = nil, -- nil = auto-discover (.plotscope/server.json, plotscope.nvim, or $PLOTSCOPE_TOKEN)
    cli_cmd = nil, -- nil = auto-resolve via plotscope.nvim or 'plotscope' on PATH
    auto_start = true, -- auto-start PlotScope daemon if server is unreachable
    host = '127.0.0.1',
    port = 8765,
    timeout_ms = 30 * 1000,
    default_selection_limit = 200,
  },

  -- Repository instruction files injected as *untrusted, lower-priority* project notes.
  instruction_files = { 'AGENTS.md', '.github/copilot-instructions.md', 'CLAUDE.md' },
  instructions = {
    -- AGENTS.md / CLAUDE.md in a subfolder: added (once per session) to the
    -- result of the first tool call that touches a path under that folder
    nested = true,
    -- AGENTS.override.md (CLAUDE.override.md, ...) replaces AGENTS.md in its
    -- folder: your own version, kept out of git
    override = true,
    max_file_bytes = 8000, -- per subfolder file
    max_total_bytes = 32 * 1024, -- subfolder notes per session (until compaction)
  },

  -- Agent Skills (SKILL.md folders, the format of Claude Code / VS Code
  -- Copilot). Only `name: description` of each skill is in the system prompt
  -- (sorted, capped, stable); the model loads a skill with use_skill and
  -- reads its other files with read_file. Skills in `paths` are yours
  -- (trusted; readable even outside the workspace, read-only). With repo =
  -- true, .github/skills/, .claude/skills/ and .agents/skills/ are read too,
  -- as UNTRUSTED lower-priority notes like AGENTS.md. No skill can change
  -- permissions, models or modes; allowed-tools only narrows the write and
  -- command tools; scripts run only through run_command (approval as usual).
  -- /skills lists them and enables/disables one for the session;
  -- /skill <name> [task] uses one for a task.
  skills = {
    enabled = true,
    paths = { '~/.config/coagent/skills' },
    repo = true,
    max_listed = 50, -- skills listed in the system prompt
    max_description = 200, -- bytes of each description in the system prompt
    -- /skills extract [user|repo] [focus]: ONE request drafts SKILL.md files
    -- from the conversations, the ledger and the experiment log
    extract_model = nil, -- nil = ledger.capture_model, else roles.strong_model, else the selected model
    extract_max = 5, -- drafts per request
  },

  -- Experiment log (ML training / evaluation runs). Runs through
  -- run_command / start_process (detected as below, minus `exclude`), and
  -- every `/exp run <cmd>`, are recorded per project in stdpath('state')/coagent/experiments/<project>.jsonl
  -- (0600, outside the repo, secrets redacted): command, cwd, git HEAD and a
  -- hash of `git diff HEAD` (the diff kept up to max_diff_bytes), duration,
  -- exit code and metrics from the output (`key=value` / `key: value` for
  -- `metrics` names, optionally with a `metric_prefixes` prefix such as
  -- val_acc / train/loss; JSON lines; extra `patterns`; the last value per
  -- key wins) and from `log_files` the run wrote (CSV / JSON / JSONL globs
  -- relative to the run's cwd). /exp shows them; the agent reads them with
  -- the read-only `experiments` tool. Nothing here sends a model request.
  experiments = {
    enabled = true,
    dir = nil, -- nil = stdpath('state')/coagent/experiments
    -- Runs are recorded when the agent passes experiment = true to
    -- run_command / start_process, when the command starts like an entry
    -- command of the project ledger (the commands in backticks under "How to
    -- run" in overview.md: `bash scripts/run.sh`, `python -m pkg.train`, ...;
    -- re-read when the ledger changes), or when it matches one of these Lua
    -- patterns (an extra; the launchers are always runs).
    from_ledger = true,
    commands = {
      'python[%d%.]*%s.-train[%w_%-%.]*%.py',
      'python[%d%.]*%s.-eval[%w_%-%.]*%.py',
      'python[%d%.]*%s.-test[%w_%-%.]*%.py',
      'python[%d%.]*%s+%-m%s+[%w_%.]*train',
      'python[%d%.]*%s+%-m%s+[%w_%.]*eval',
      'python[%d%.]*%s+%-m%s+torch%.distributed%.run',
      'python[%d%.]*%s+%-m%s+torch%.distributed%.launch',
      'python[%d%.]*%s+%-m%s+accelerate%.commands%.launch',
      'torchrun%s',
      'accelerate%s+launch%s',
      'deepspeed%s.-%.py',
    },
    exclude = { 'pytest', '%-m%s+unittest' },
    metrics = { 'loss', 'val_loss', 'acc', 'accuracy', 'f1', 'auc', 'mae', 'rmse', 'epoch', 'lr' },
    metric_prefixes = { 'train', 'val', 'valid', 'validation', 'test', 'eval' },
    -- extra Lua patterns: 'pattern with (key) and (value) captures', or
    -- { pattern = 'Top%-1 acc ([%d%.]+)', key = 'top1' }
    patterns = {},
    json_lines = true, -- numeric fields of output lines that are JSON objects
    log_files = {}, -- e.g. { 'lightning_logs/*/metrics.csv', 'outputs/**/metrics.json' }
    lower_is_better = { 'loss', 'mae', 'rmse', 'mse', 'error', 'err', 'perplexity', 'ppl', 'wer', 'cer' },
    neutral = { 'epoch', 'lr', 'step', 'steps', 'iter', 'time', 'batch', 'learning_rate', 'grad_norm', 'global_step' }, -- no "best"
    columns = nil, -- metric columns of /exp (nil = automatic)
    max_columns = 5,
    primary = nil, -- metric that picks the best run for /exp compare (nil = first column)
    compare_runs = 5, -- runs in /exp compare without ids (plus the best run)
    max_diff_bytes = 100 * 1024,
    max_output_tail = 8 * 1024,
    max_entries = 500, -- per project; the oldest are dropped
    -- Model-monitored runs. While an experiment run goes, its metrics are
    -- kept as a per-step/epoch series. wait_process on the run returns to the
    -- model only at checkpoints: every interval_ms once new metrics arrived,
    -- and right away on an anomaly (NaN/Inf loss, loss above
    -- divergence_factor x its recent minimum, CUDA out of memory, a Python
    -- traceback, no output for stall_ms) or when the process exits. The model
    -- then continues waiting or stops the run with a reason (recorded in /exp
    -- and the ledger). No requests are made while waiting; each checkpoint is
    -- one request (it resends the conversation, mostly from the cache) and the
    -- requests of one wait chain count as a single step of limits.max_steps.
    -- Experiment runs have no lifetime cap while monitoring is on
    -- (background.max_lifetime_ms still applies to other processes).
    monitor = {
      enabled = true,
      interval_ms = 20 * 60 * 1000, -- default check_every_ms of wait_process
      stall_ms = 30 * 60 * 1000, -- no new output for this long is an anomaly
      patience = nil, -- optional: evaluations without improvement before the model should stop (nil = off)
      divergence_factor = 3, -- loss (mean of the last 3 points) above factor x its recent minimum
      divergence_window = 50, -- points that make up the "recent minimum"
      min_points = 5, -- loss points needed before divergence is checked
      worse_margin = nil, -- optional: relative gap to the best run at the same epoch/step called "clearly worse" (e.g. 0.05; nil = off, reference only)
      max_hours = nil, -- optional absolute safety net for experiment runs (nil = none)
      max_points = 100, -- points per metric stored in the experiment entry
      trend_points = 5, -- last k points per metric in a checkpoint
      tail_lines = 20, -- output lines in a checkpoint
      -- a progress bar line counts once it ends (\n); while it is redrawn with \r
      -- its metrics give a point at most this often (long epochs still checkpoint)
      bar_sample_ms = 60 * 1000,
      max_keys = 8, -- metrics shown in a checkpoint
    },
  },

  -- Project ledger: the single source of truth about the ongoing work, kept
  -- per project across sessions as Markdown files you can edit (overview,
  -- goals, status, methods, decisions, findings, subtasks) in
  -- stdpath('state')/coagent/ledger/<project>/ (0700/0600, outside the repo).
  -- /ledger init generates overview.md with ONE request (coagent reads the
  -- core files itself; no tools); /ledger refresh regenerates it when files it
  -- lists change; /ledger capture (ONE request) reads the chat, earlier
  -- sessions, the code, docs and notebooks and fills methods.md (data,
  -- loading, preprocessing, training, evaluation, visualization, conventions),
  -- decisions and findings. After each finished task, imported result or
  -- background experiment, ONE small request appends to subtasks.md /
  -- decisions.md / findings.md, updates methods.md and rewrites status.md
  -- (sections you edited are never overwritten: /ledger review shows the
  -- diff; /ledger undo restores the snapshot taken before each write). Local
  -- tasks get a compact digest (goals, status, methods, recent decisions and
  -- findings) appended to their first message, once per change.
  -- The ledger is context data: it cannot change permissions, modes or models.
  ledger = {
    enabled = true,
    dir = nil, -- nil = stdpath('state')/coagent/ledger (one folder per project)
    -- e.g. '.coagent/ledger': keep it in the repository instead (add
    -- `.coagent/` to .gitignore, or commit it to share the ledger)
    dir_in_repo = nil,
    auto_update = true, -- false: no automatic request; /ledger note, /ledger decision, /ledger update
    -- start the ledger by itself after the first task in a git repository
    -- (templates only, no request; /ledger init adds the code overview)
    auto_create = true,
    -- every N finished tasks of a session, and at /compact summary, ONE
    -- background request reads the conversation since the previous pass and
    -- keeps what was decided, learned and is still open (status.md "Open
    -- issues" / "Next steps", decisions, findings). 0 or false = off
    auto_capture = 4,
    auto_capture_bytes = 40 * 1024, -- conversation sent per pass (longer: the middle is cut)
    auto_capture_min_bytes = 1500, -- less new conversation than this: no pass
    auto_capture_model = nil, -- nil = ledger.update_model, else the selected model
    inject = true, -- digest in local agent tasks
    model = nil, -- init / refresh model (nil = the selected model)
    update_model = nil, -- model of the small update request (nil = the selected model)
    recent = 10, -- entries of decisions / findings / subtasks shown in full in views and bundles
    digest_decisions = 5, -- recent decisions in the digest (one line each)
    digest_findings = 8, -- recent findings in the digest (one line each)
    digest_method_bytes = 1000, -- per methods.md section in the digest (the agent reads the rest with the ledger tool)
    digest_max_bytes = 10000,
    update_methods_bytes = 8000, -- methods.md text sent with the update after a task
    -- /ledger capture (ONE request): what to keep, read from the chat, the
    -- code and the docs (quality first: the budgets are generous)
    capture_model = nil, -- nil = ledger.model, else roles.strong_model, else the selected model
    capture_chat_bytes = 60 * 1024, -- this session's conversation
    capture_sessions = 5, -- earlier saved sessions of the project read by `capture sessions` (newest first)
    capture_sessions_bytes = 40 * 1024,
    capture_max_bytes = 120 * 1024, -- code, docs and notebooks
    history_max = 20, -- snapshots kept for /ledger undo
    init_max_bytes = 160 * 1024, -- core file text sent by /ledger init (quality first)
    max_file_bytes = 24 * 1024, -- per file
    tree_max_entries = 300, -- lines of the directory tree
    -- Extra directory names, relative paths, or globs to exclude from ledger
    -- scans (/ledger init, refresh, capture, audit, check), e.g.
    -- { 'third_party', 'archive', 'src/legacy', 'old_*' }.
    -- Per-project exclusions can also be managed with `/ledger exclude`.
    exclude_dirs = {},
    -- Repository Intelligence: read-only /ledger audit, capabilities.md catalog,
    -- /ledger search, /ledger consolidate (plan-first), and local /ledger check.
    repo_intelligence = {
      enabled = true,
      digest_capabilities = 10, -- max capability entries in the task digest
      digest_capability_bytes = 2000, -- byte cap for capabilities in the digest
      audit_max_bytes = 180 * 1024, -- source bytes sent by /ledger audit (1 request)
      analysis_max_files = 1000, -- max code files scanned locally by static analyzer
      analysis_max_bytes = 36 * 1024, -- max bytes for <static_analysis> block in /ledger audit
      similarity_threshold = 0.45, -- normalized shingle Jaccard threshold for similar-script clusters
    },
  },

  -- The agent's step list (todo tool, like Claude Code's todo list): for a
  -- multi-step request the agent writes the steps first and works through
  -- them; the panel and the winbar show the progress. When it ends its turn
  -- with items still pending, coagent sends it back to them (a progress
  -- report is not the end of the task). Items that need you are marked
  -- blocked with the reason, and then the task ends.
  todo = {
    enabled = true,
    max_nudges = 2, -- per prompt: times the agent is sent back to its open items (0 = never)
  },

  -- /loop [interval] [xN] <prompt or /command>: run it again and again in the
  -- session (like Claude Code's /loop). With an interval, the next iteration
  -- starts that long after the previous one ended; without one the agent
  -- schedules each next run itself (loop_control tool) or the loop ends.
  -- Iterations start only when the agent is idle and are normal tasks (the
  -- token budgets apply). Not saved with the session.
  loop = {
    max_iterations = 20, -- per loop (/loop 30m x50 ... overrides)
    min_interval = 60, -- seconds; shortest interval / self-paced delay
    max_interval = 86400, -- longest self-paced delay
    default_delay = 600, -- self-paced delay when the agent gives none with "continue"
    idle_retry = 30, -- seconds between checks while the agent is busy or paused
  },

  -- External subtasks: hand heavy work (result analysis and planning, larger
  -- implementations, hard fixes, reviews) to ANOTHER chat that you operate by
  -- hand (any web chat). coagent never contacts or automates it: /delegate
  -- <kind> [instruction] (or the agent's `delegate` tool, always with your
  -- approval) writes a self-contained bundle folder - 00_prompt.md (copied to
  -- the + register), 01_ledger.md (the project ledger), 02_sources.md (FULL
  -- source files), 03_context.md (environment, git, command outputs,
  -- experiments), bundle.md (01-03 in one file), attachments,
  -- manifest_expected.json - and /receive [id]
  -- imports the reply: pasted text and/or downloaded files, every change
  -- through the normal review (diff, hunks, approval, checks, /rewind).
  -- Follow your organization's rules for what may be pasted into external tools.
  delegate = {
    enabled = true,
    -- Where bundles go (easy to reach from the browser's file picker):
    --   'repo'  <root>/.coagent/delegate/<id>/ - .coagent/ is added to
    --           .git/info/exclude (local, never committed; .gitignore is not
    --           touched) unless git ignores it already; coagent never lists,
    --           searches or sends it, and the agent cannot write it
    --   'home'  <home_dir>/<project>/<id>/ (outside the repository)
    --   'state' stdpath('state')/coagent/delegate/<project>-<hash>/<id>/
    -- Every location keeps `latest` -> the newest bundle. Bundles in the other
    -- locations stay listed, openable and importable.
    location = 'repo',
    home_dir = '~/coagent',
    dir = nil, -- explicit folder (overrides location): <dir>/<project>-<hash>/<id>/
    -- where the browser saves downloads; nil = $XDG_DOWNLOAD_DIR,
    -- `xdg-user-dir DOWNLOAD`, then ~/Downloads
    download_dir = nil,
    language = 'en', -- 'en' | 'ja': 00_prompt.md, output contracts, reply language
    combined = true, -- also write bundle.md (01 + 02 + 03 in one file to attach)
    clipboard = true, -- copy 00_prompt.md to the + register
    offer = true, -- dialog after writing: y copy the folder path, o open it, p copy the prompt
    open_folder = false, -- open the bundle folder right away (vim.ui.open)
    review_imports = true, -- imported files always ask for approval, even in auto mode
    -- After a successful /receive: false = offer the local follow-ups in a
    -- selection (default); 'verify' = run the verification commands,
    -- 'experiments' = run the experiment commands (then 'verify'), 'first' =
    -- the first follow-up offered; started automatically (when there is one),
    -- with the approvals of the current mode.
    auto_followup = false,
    -- Kinds: built-ins analyze | implement | fix | review. Add your own or
    -- override parts of one; name = false removes a kind:
    --   kinds = { profile = { output = 'text', description = 'find the bottleneck',
    --             contract = { en = '...', ja = '...' }, default_instruction = '...' } }
    -- output = 'text' (a Markdown report) | 'files' (changed files in full).
    kinds = {},
    -- which source files 02_sources.md contains besides the files you name
    -- (@file, the tool's `files`) - always in full; `all` sends every file
    sources = { changed = true, core = true },
    max_source_bytes = 2 * 1024 * 1024, -- files beyond it are left out WHOLE and listed (never cut)
    max_diff_bytes = 512 * 1024, -- git diff HEAD in 03_context.md (above it: --stat only, with a warning)
    recent_commands = 3, -- last command outputs in 03_context.md (full)
    experiments = 20, -- rows of the experiment table in 03_context.md
    ledger_full = false, -- true: every decision / subtask entry instead of the recent ones
    max_result_bytes = 64 * 1024, -- reply text handed back to a waiting task
    -- environment lines of 03_context.md ({python} = the project's python:
    -- .venv / venv, python, python3); missing programs are skipped
    env_commands = {
      { label = 'Python', cmd = { '{python}', '--version' } },
      {
        label = 'PyTorch / CUDA',
        cmd = { '{python}', '-c', 'import torch; print("torch", torch.__version__, "| cuda", torch.version.cuda, "| cudnn", torch.backends.cudnn.version(), "| gpu available", torch.cuda.is_available())' },
      },
      { label = 'nvidia-smi', cmd = { 'nvidia-smi', '--query-gpu=name,driver_version,memory.total,memory.used,utilization.gpu', '--format=csv' } },
    },
  },

  -- Inline edit (:'<,'>CoagentInline [instruction]): one request with the
  -- builder model/effort, no tools; the reply is previewed in the buffer.
  inline = {
    context_lines = 40, -- lines of context sent before and after the selection
    keymaps = { -- buffer-local while a preview is open; false disables one
      accept = 'ga',
      reject = 'gr',
      retry = 'gi', -- follow-up instruction (empty = plain retry)
      diff = 'gd', -- side-by-side diff of the whole file
    },
  },

  session = {
    persist = true,
    dir = nil, -- nil = stdpath('state')/coagent/sessions
    save_tool_output = true, -- tool outputs are stored truncated and redacted
    max_saved_sessions = 50, -- per project
    -- after a task, when the conversation is this many input tokens or more:
    -- a one-line hint that a separate next task is cheaper with `/new <task>`
    -- (once, again at 1.5x; local, no request). 0 = never
    suggest_new_tokens = 100000,
  },

  ui = {
    layout = 'vertical', -- 'vertical' | 'float'
    width = 0.42, -- initial width: fraction of columns (vertical) or absolute when > 1
    min_width = 36,
    max_width = nil, -- nil = no cap (columns, or a fraction when <= 1)
    min_editor_width = 30, -- columns always left for the editor
    -- Remember the panel width / input height you set by hand (mouse, <C-w><,
    -- :vertical resize, :CoagentWidth, < / > in the panel) across reopen,
    -- terminal resizes and restarts (saved in stdpath('state')/coagent/ui_size.json).
    remember_size = true,
    input_height = 5,
    float = { width = 0.8, height = 0.85, border = 'rounded' },
    icons = 'unicode', -- 'unicode' | 'ascii' | 'nerd'
    auto_scroll = true, -- follow output only while the cursor is at the end
    render_throttle_ms = 40,
    output_height = 12, -- bottom command output panel
    collapse_tool_details = true,
    show_reasoning = false,
    -- Legacy premium-request multiplier (x0/x1/x10) in the model picker. Copilot
    -- now bills tokens per model price, so it is hidden by default; only useful
    -- on plans still on request-based billing.
    show_multiplier = false,
    show_context = true, -- context usage ("ctx 12k/128k") in the status bar
    slash_complete = true, -- pop up /command completion while typing "/" in the input
    mention_complete = true, -- pop up workspace files while typing "@" in the input
    markdown = 'auto', -- 'auto' | 'rich' (inline tables/headings/code frames) | 'treesitter' | 'syntax' | 'off'
    table_row_separator = false, -- false | true | 'auto' (thin ├─┼─┤ between table rows in rich markdown)
  },

  -- Execution Runtimes (two-layer orchestration: outer coagent loop + pluggable inner runtime).
  -- 'native' preserves the existing coagent harness + GitHub Copilot backend unchanged.
  -- External runtimes use ONLY official CLI/protocol surfaces and official auth/sandboxes.
  runtime = {
    default = 'native', -- 'native' | 'codex' | 'antigravity'
    allowed_runtimes = nil, -- optional global allowlist of permitted external runtime IDs (nil = all enabled non-held)
    -- Per-project runtime policies keyed by workspace root prefix (longest match wins).
    -- Example: { ['/path/to/company/repo'] = { allowed_runtimes = { 'native' } } }
    project_policies = {},
    use_for_orchestration = true, -- when an external runtime is active, route Director/Graph/Supervisor/Critic LLM calls through it (0 Copilot calls)
    strict_readonly_orchestration = false, -- when true, refuse orchestration judgment calls on runtimes without OS/sandbox readonly_enforcement (instead of best-effort isolated cwd)
    share_ledger = true, -- send bounded redacted Research/Project Ledger digest to external runtimes
    share_experiments = true, -- include concise recent experiment index in external context packet
    max_context_bytes = 12000, -- strict cap on context packet sent to an external runtime
    confirm_external_context = false, -- when true, ask before sending workspace/ledger context to external runtime
    approval_timeout_ms = 120000, -- auto-decline external runtime approval requests safely after this timeout (2 min)
    default_timeout_ms = 900000, -- 15 min hard timeout per external runtime turn (never extended by progress)
    idle_timeout_ms = 300000, -- 5 min idle timeout without valid progress (0 = disable idle timeout only)
    tool_idle_timeout_ms = 0, -- 0 = pause idle timeout while runtime reports active tool execution (hard timeout still enforced); >0 = extended idle cap during tools
    aux_timeout_ms = 300000, -- 5 min hard timeout for auxiliary headless commands (/review, /learn, /ledger, /research init, /skills extract, /update-config)
    routing_policy = 'manual', -- 'manual' | 'fixed_graph' | 'node_specified' | 'capability_based' | 'empirical_assisted' | 'independent_verification'
    codex = {
      enabled = true,
      cmd = 'codex',
      args = { 'app-server' },
      sandbox = 'workspace-write', -- 'read-only' | 'workspace-write'
      approval_policy = 'on-request', -- NEVER auto-approve by default
      model = nil,
      timeout_ms = nil, -- nil = inherit runtime.default_timeout_ms (900000 ms / 15 min)
      idle_timeout_ms = nil, -- nil = inherit runtime.idle_timeout_ms (300000 ms / 5 min; 0 = disable)
      tool_idle_timeout_ms = nil, -- nil = inherit runtime.tool_idle_timeout_ms
    },
    antigravity = {
      enabled = true,
      cmd = 'agy',
      transport = 'auto', -- 'auto' (ACP if supported, else stream-json CLI) | 'acp' | 'stream_json'
      sandbox = true, -- official --sandbox flag
      model = nil,
      effort = nil,
      timeout_ms = nil, -- nil = inherit runtime.default_timeout_ms (900000 ms / 15 min)
      idle_timeout_ms = nil, -- nil = inherit runtime.idle_timeout_ms (300000 ms / 5 min; 0 = disable)
      tool_idle_timeout_ms = nil, -- nil = inherit runtime.tool_idle_timeout_ms
    },
    claude_code = {
      enabled = false, -- held pending Anthropic OSS integration terms verification
    },
  },

  -- Keymaps. Set any to false to disable. Panel keys are buffer-local.
  keymaps = {
    global = {
      toggle = false, -- e.g. '<leader>aa'
      inline = false, -- visual/normal mode :CoagentInline, e.g. '<leader>ai'
    },
    panel = {
      close = 'q',
      focus_input = 'i',
      stop = '<C-c>',
      toggle_details = { '<Tab>', 'za' },
      open_details = '<CR>',
      approve = 'a',
      approve_always = 'A',
      deny = 'd',
      deny_stop = 'D',
      review = 'r',
      diff = 'gd',
      jump = 'gf',
      changes = 'gc',
      pause = 'p',
      resume = 'R',
      sessions = 'gs',
      new_session = 'gn',
      mode = 'gm',
      preview = 'gv', -- toggle rich inline Markdown preview in the panel
      usage = 'gu',
      processes = 'gp', -- watch a background process's output (one running / picker / latest)
      -- plan waiting for approval: approve / deny (above) approve or discard it
      plan_revise = 'gi', -- revise the plan with feedback
      next_item = ']]',
      prev_item = '[[',
      help = 'g?',
      widen = '>', -- panel 5 columns wider (count: 3> = 15)
      narrow = '<',
    },
    input = {
      submit = { n = '<CR>', i = '<C-s>' },
      stop = '<C-c>',
      focus_panel = '<C-k>',
      close = false,
      history_prev = '<C-p>',
      history_next = '<C-n>',
      -- the image in the clipboard: saved now, "#image:clip:<id>" inserted (Normal and Insert)
      paste_image = '<M-v>',
      -- Normal-mode keys in the input. Single-letter panel keys (a, d, i, r, q...)
      -- stay normal editing keys here, so approvals use g-prefixed keys.
      approve = 'ga',
      approve_always = 'gA',
      deny = 'gx',
      deny_stop = 'gX',
      review = 'gr',
      diff = 'gd',
      changes = 'gc',
      usage = 'gu',
      processes = 'gp',
      sessions = 'gs',
      new_session = 'gn',
      mode = 'gm',
      help = 'g?',
    },
  },
}

local M = {}

---@type table
M.options = vim.deepcopy(defaults)

local function build_base_options(opts, silent, strict_l2, explicit_overrides)
  opts = opts or {}
  local built = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts)
  -- Lists must replace, not merge, so users can shrink them.
  if opts.auto and opts.auto.allowed_commands then
    built.auto.allowed_commands = opts.auto.allowed_commands
  end
  if opts.notify and opts.notify.on then
    built.notify.on = opts.notify.on
  end
  if opts.skills and opts.skills.paths then
    built.skills.paths = opts.skills.paths
  end
  if opts.commands and opts.commands.allow_prefixes then
    built.commands.allow_prefixes = opts.commands.allow_prefixes
  end
  if opts.commands and opts.commands.rule_env then
    built.commands.rule_env = opts.commands.rule_env
  end
  if opts.judge and opts.judge.allowed_paths then
    built.judge.allowed_paths = opts.judge.allowed_paths
  end
  if opts.judge and opts.judge.instructions then
    built.judge.instructions = opts.judge.instructions
  end
  if opts.roles and opts.roles.advisor and opts.roles.advisor.critical_globs then
    built.roles.advisor.critical_globs = opts.roles.advisor.critical_globs
  end
  if not silent then
    local sup = (built.roles or {}).supervision
    if sup ~= nil and not require('coagent.agent.roles').valid_supervision(sup) then
      vim.notify(string.format("[coagent] roles.supervision = %q is not 'light' | 'standard' | 'strict'; 'standard' is used", tostring(sup)), vim.log.levels.WARN)
    end
    local fc = (built.roles or {}).final_check
    if not require('coagent.agent.roles').valid_final_check(fc) then
      vim.notify(string.format("[coagent] roles.final_check = %q is not 'off' | 'gate' | 'critic' | 'critic_loop'; 'off' is used", tostring(fc)), vim.log.levels.WARN)
    end
    local rgm = ((built.roles or {}).review_gate or {}).mode
    if not require('coagent.agent.review_gate').valid_mode(rgm) then
      vim.notify(string.format("[coagent] roles.review_gate.mode = %q is not 'auto' | 'edits_only' | 'always'; 'auto' is used", tostring(rgm)), vim.log.levels.WARN)
    end
    local pd = (built.roles or {}).prompt_director
    if type(pd) == 'table' then
      local PD = require('coagent.agent.prompt_director')
      if pd.mode ~= nil and not PD.valid_mode(pd.mode) then
        vim.notify(string.format("[coagent] roles.prompt_director.mode = %q is not 'auto' | 'review'; 'auto' is used", tostring(pd.mode)), vim.log.levels.WARN)
      end
      if pd.on_error ~= nil and not PD.valid_on_error(pd.on_error) then
        vim.notify(string.format("[coagent] roles.prompt_director.on_error = %q is not 'passthrough' | 'stop'; 'passthrough' is used", tostring(pd.on_error)), vim.log.levels.WARN)
      end
    end
    local res_cfg = built.research
    if type(res_cfg) == 'table' and res_cfg.granularity ~= nil then
      local Research = require('coagent.agent.research')
      if not Research.valid_granularity(res_cfg.granularity) then
        vim.notify(string.format("[coagent] research.granularity = %q is not 'advisory' | 'planning' | 'execution' | 'iterative'; 'advisory' is used", tostring(res_cfg.granularity)), vim.log.levels.WARN)
      end
    end
    local rt_cfg = built.routing
    if type(rt_cfg) == 'table' and rt_cfg.mode ~= nil then
      local ModelRouter = require('coagent.agent.model_router')
      if not ModelRouter.valid_mode(rt_cfg.mode) then
        vim.notify(string.format("[coagent] routing.mode = %q is not 'disabled' | 'observe' | 'recommend' | 'evaluate' | 'adaptive'; 'disabled' is used", tostring(rt_cfg.mode)), vim.log.levels.WARN)
      end
    end
  end
  if opts.routing and opts.routing.candidates then
    built.routing.candidates = opts.routing.candidates
  end
  if opts.routing and opts.routing.allowed_models then
    built.routing.allowed_models = opts.routing.allowed_models
  end
  if opts.runtime and opts.runtime.allowed_runtimes then
    built.runtime.allowed_runtimes = opts.runtime.allowed_runtimes
  end
  if opts.runtime and opts.runtime.codex and opts.runtime.codex.args then
    built.runtime.codex.args = opts.runtime.codex.args
  end
  if opts.auto and opts.auto.protected_globs then
    built.auto.protected_globs = opts.auto.protected_globs
  end
  if opts.auto and opts.auto.deletable_globs then
    built.auto.deletable_globs = opts.auto.deletable_globs
  end
  if opts.delegate and opts.delegate.env_commands then
    built.delegate.env_commands = opts.delegate.env_commands
  end
  if opts.terminal and opts.terminal.local_commands then
    built.terminal.local_commands = opts.terminal.local_commands
  end
  if opts.ledger and opts.ledger.exclude_dirs then
    built.ledger.exclude_dirs = opts.ledger.exclude_dirs
  end
  local target = (built.commands or {}).target
  if target ~= nil and target ~= 'terminal' and target ~= 'local' then
    if not silent then
      vim.notify(string.format("[coagent] commands.target = %q is not 'terminal' | 'local'; 'terminal' is used", tostring(target)), vim.log.levels.WARN)
    end
    built.commands.target = 'terminal'
  end
  for _, k in ipairs({ 'commands', 'exclude', 'metrics', 'metric_prefixes', 'patterns', 'log_files', 'lower_is_better', 'neutral', 'columns' }) do
    if opts.experiments and opts.experiments[k] then
      built.experiments[k] = opts.experiments[k]
    end
  end
  if not silent then
    local Roles = require('coagent.agent.roles')
    local function check(path, v)
      if not Roles.valid_effort(v) then
        vim.notify(
          string.format("[coagent] %s = %q is not a reasoning effort (%s | 'off'); it is ignored", path, tostring(v), table.concat(Roles.EFFORTS, ' | ')),
          vim.log.levels.WARN
        )
      end
    end
    local loc = (built.delegate or {}).location
    if loc ~= nil and loc ~= 'repo' and loc ~= 'home' and loc ~= 'state' then
      vim.notify(string.format("[coagent] delegate.location = %q is not 'repo' | 'home' | 'state'; 'repo' is used", tostring(loc)), vim.log.levels.WARN)
    end
    check('reasoning_effort', built.reasoning_effort)
    for _, role in ipairs(Roles.ROLES) do
      check('roles.' .. role .. '_effort', (built.roles or {})[role .. '_effort'])
    end
    local pd = (built.roles or {}).prompt_director
    if type(pd) == 'table' and pd.effort ~= nil then
      check('roles.prompt_director.effort', pd.effort)
    end
  end
  -- L2: saved persistent settings on top of L0 + L1
  local Settings = require('coagent.agent.settings')
  local overrides, rerr
  if explicit_overrides ~= nil then
    overrides = vim.deepcopy(explicit_overrides)
  elseif strict_l2 then
    overrides, rerr = Settings.read_strict(built)
    if not overrides then
      return nil, nil, rerr
    end
  else
    overrides = Settings.read(built)
  end
  Settings.apply(built, overrides)
  return built, overrides, nil
end

--- Pre-validate derived component invariants (Workspace globs, Permission mode)
--- on a candidate config before committing to disk or memory.
---@param candidate table
---@return boolean ok, string? err
local function validate_derived_config(candidate)
  local Workspace = require('coagent.tools.workspace')
  local auto_cfg = type(candidate.auto) == 'table' and candidate.auto or {}
  local ok_p, perr = Workspace.compile_globs(auto_cfg.protected_globs, 'auto.protected_globs')
  if not ok_p then
    return false, perr
  end
  local ok_w, werr = Workspace.compile_globs(auto_cfg.writable_globs, 'auto.writable_globs')
  if not ok_w then
    return false, werr
  end
  if candidate.mode ~= nil then
    local Permissions = require('coagent.agent.permissions')
    local m = candidate.mode == 'read-only' and 'readonly' or candidate.mode
    if not vim.tbl_contains(Permissions.MODES, m) then
      return false, 'unknown permission mode: ' .. tostring(candidate.mode)
    end
  end
  return true, nil
end

--- Prepare a validated candidate options table from explicit L2 `overrides`
--- (without reading or writing disk), checking Busy Guard, Workspace glob
--- compilation, and Permission mode invariants.
--- Used by `Settings.commit()` to guarantee pre-write validation & atomic commit.
---@param overrides table
---@param opts {ctrl:Coagent.Controller?, force:boolean?}?
---@return table? prepared, string? err
function M.prepare_overrides(overrides, opts)
  opts = opts or {}
  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  local ctrl = opts.ctrl
  if not ctrl then
    local app = package.loaded['coagent']
    if app and type(app.active_controller) == 'function' then
      ctrl = app.active_controller()
    end
  end
  if not opts.force and ok_ov and Overlay.check_idle and ctrl then
    local ok_idle, ierr = Overlay.check_idle(ctrl)
    if not ok_idle then
      return nil, ierr
    end
  end
  local base, ov_copy, rerr = build_base_options(M.user_opts or {}, false, true, overrides)
  if not base then
    return nil, rerr
  end
  local ok_der, derr = validate_derived_config(base)
  if not ok_der then
    return nil, derr
  end
  return {
    candidate = base,
    overrides = ov_copy,
    ctrl = ctrl,
  }, nil
end

--- Commit a pre-validated candidate from `M.prepare_overrides()` atomically in
--- place (preserving `M.options` table identity) and re-sync Controller state.
---@param prepared {candidate:table, overrides:table, ctrl:Coagent.Controller?}
---@return table options
function M.commit_prepared(prepared)
  local live = M.options
  M.overrides = prepared.overrides
  if live and live ~= prepared.candidate then
    require('coagent.agent.settings').sync(live, prepared.candidate)
    M.options = live
  else
    M.options = prepared.candidate
  end
  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  if ok_ov and Overlay.sync_controller and prepared.ctrl then
    Overlay.sync_controller(prepared.ctrl)
  end
  return M.options
end

--- Build a fresh copy of L0 (defaults) + L1 (setup opts) + L2 (settings_file)
--- without mutating `M.options` or applying any L3 Project Configuration Overlay.
--- Fails cleanly (returns `nil, nil, err`) if `settings_file` exists but is
--- unreadable/corrupted OR if derived invariants (Workspace globs, Permission
--- mode) are invalid, so L2 restrictions are never silently dropped.
---@param opts table?
---@return table? base_options, table? overrides, string? err
function M.build_base(opts)
  local base, overrides, rerr = build_base_options(opts or M.user_opts or {}, true, true)
  if not base then
    return nil, nil, rerr
  end
  local ok_der, derr = validate_derived_config(base)
  if not ok_der then
    return nil, nil, derr
  end
  return base, overrides, nil
end

---@param opts table?
function M.setup(opts)
  M.user_opts = opts or {}
  -- Fresh setup() clears any prior in-process L3 Project Configuration Overlay.
  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  if ok_ov and Overlay.reset then
    Overlay.reset()
  end
  M.options, M.overrides = build_base_options(M.user_opts, false, false)
  return M.options
end

--- Rebuild the options from setup() opts + the settings file (+ re-validated
--- active L3 Project Configuration Overlay when present), keeping the exact
--- same table references (modules hold references to `config.options`).
--- Unified lifecycle:
---   1. Busy guard (refuses mid-flight mutation while task/graph/loop/approval active)
---   2. Strict L2 build + L3 overlay validation (keeps previous live config on failure)
---   3. Atomic in-place sync (`Settings.sync`)
---   4. Re-sync derived Controller components (`Overlay.sync_controller`)
---@param opts {ctrl:Coagent.Controller?, force:boolean?}?
---@return table options, string? err
function M.reload(opts)
  opts = opts or {}
  local live = M.options
  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  local ctrl = opts.ctrl
  if not ctrl then
    local app = package.loaded['coagent']
    if app and type(app.active_controller) == 'function' then
      ctrl = app.active_controller()
    end
  end
  if not opts.force and ok_ov and Overlay.check_idle and ctrl then
    local ok_idle, ierr = Overlay.check_idle(ctrl)
    if not ok_idle then
      vim.notify(
        string.format('[coagent] Could not reload settings while busy (%s); keeping previous configuration.', tostring(ierr)),
        vim.log.levels.WARN
      )
      return live, ierr
    end
  end
  local base, overrides, rerr = build_base_options(M.user_opts or {}, false, true)
  if not base then
    vim.notify(
      string.format('[coagent] Could not reload settings (%s); keeping previous configuration.', tostring(rerr)),
      vim.log.levels.ERROR
    )
    return live, rerr
  end
  local ok_der, derr = validate_derived_config(base)
  if not ok_der then
    vim.notify(
      string.format('[coagent] Could not reload settings (%s); keeping previous configuration.', tostring(derr)),
      vim.log.levels.ERROR
    )
    return live, derr
  end
  local candidate = base
  local unloaded_ov, unload_err = nil, nil
  local keep_ov_meta = false
  if ok_ov and Overlay.is_active and Overlay.is_active() then
    local ov = Overlay.get()
    local ok_val, verr = Overlay.validate(ov.data, base, {
      workspace_root = ov.workspace_root,
      readonly = (ctrl and ctrl.effective_readonly and ctrl:effective_readonly()) or (base.mode == 'readonly'),
    })
    if ok_val then
      candidate = vim.deepcopy(base)
      Overlay.apply(candidate, ov.data)
      keep_ov_meta = true
    else
      unloaded_ov, unload_err = ov, verr
    end
  end
  M.overrides = overrides
  if unloaded_ov then
    Overlay.reset()
    vim.notify(
      string.format('[coagent] Configuration overlay (%s) unloaded after reload: %s', tostring(unloaded_ov.display_path), tostring(unload_err)),
      vim.log.levels.WARN
    )
  elseif keep_ov_meta and Overlay.update_base_runtime_meta then
    Overlay.update_base_runtime_meta(base)
  end
  if live and live ~= candidate then
    require('coagent.agent.settings').sync(live, candidate)
    M.options = live
  else
    M.options = candidate
  end
  if ok_ov and Overlay.sync_controller and ctrl then
    Overlay.sync_controller(ctrl)
  end
  return M.options, nil
end

function M.defaults()
  return vim.deepcopy(defaults)
end

return setmetatable(M, {
  __index = function(_, k)
    return M.options[k]
  end,
})
