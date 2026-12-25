local M = {}

--- documents.*: Python, MarkItDown and (for .doc) LibreOffice. Runs the
--- bundled helper's `probe` (a local Python start; nothing is installed).
function M.check_documents(h)
  local Documents = require('coagent.agent.documents')
  local o = Documents.options()
  if not o.enabled then
    h.info('documents.enabled = false: PDF / Office documents are not converted (optional; :help coagent-documents)')
    return
  end
  local python = vim.fs.normalize(o.python or 'python3')
  if vim.fn.executable(python) == 0 then
    h.error(string.format('documents.python = %q not found', python), { Documents.install_hint(python) })
    return
  end
  local res = vim.system({ python, Documents.helper(), 'probe' }, { text = true, env = { PYTHONDONTWRITEBYTECODE = '1' }, cwd = vim.fn.stdpath('state') }):wait(30000)
  local ok, info = pcall(vim.json.decode, vim.trim(res.stdout or ''))
  if res.code ~= 0 or not ok or type(info) ~= 'table' then
    h.error('the document helper failed with ' .. python .. ': ' .. vim.trim((res.stderr or '') .. (res.stdout or '')))
  elseif type(info.markitdown) ~= 'string' then
    h.error('MarkItDown is not installed for ' .. python, { Documents.install_hint(python) })
  else
    h.ok(string.format('MarkItDown %s (Python %s at %s)', info.markitdown, tostring(info.python), python))
    local function optional(key, what, pkg)
      if type(info[key]) == 'string' then
        h.ok(string.format('%s %s: %s', pkg, info[key], what))
      else
        h.warn(string.format('%s not installed: %s unavailable (%s -m pip install %s)', pkg, what, python, pkg))
      end
    end
    optional('pdfminer', 'PDF images', 'pdfminer.six')
    optional('pillow', 'EMF / TIFF / ... images as PNG, page pictures', 'pillow')
    optional('pypdfium2', 'pages / slides as pictures (read_images with a document)', 'pypdfium2')
  end
  local lo = o.legacy_doc or {}
  if lo.enabled == false then
    h.info('.doc files: off (documents.legacy_doc.enabled = false)')
  elseif Documents.find_soffice(lo.converter) then
    h.ok('LibreOffice for .doc files: ' .. Documents.find_soffice(lo.converter))
  else
    h.warn('LibreOffice (soffice) not found: .doc files cannot be read (other formats work)', { Documents.soffice_hint(lo.converter or 'soffice') })
  end
end

--- plotscope.*: optional local interactive visualization server integration.
function M.check_plotscope(h)
  local PlotScope = require('coagent.agent.plotscope')
  local o = PlotScope.options()
  local root = vim.fn.getcwd()
  local on = PlotScope.enabled(o, nil, root)
  local disc = PlotScope.discover(o, root)
  if o.enabled == false then
    h.info('plotscope.enabled = false: PlotScope tools are off (/viz on enables per session)')
    return
  end
  if not on then
    h.info("plotscope.enabled = 'auto': inactive (install nyatsui/plotscope or start a PlotScope server to activate automatically)")
    return
  end
  local plug = PlotScope.plugin()
  local cli = PlotScope.resolve_cli(o)
  if plug then
    h.ok('plotscope.nvim plugin found; server URL: ' .. disc.url)
  elseif cli then
    h.ok('plotscope CLI found (' .. cli .. '); server URL: ' .. disc.url)
  else
    h.warn('plotscope is enabled but neither plotscope.nvim nor the plotscope CLI was found on PATH; server URL: ' .. disc.url)
  end
end

function M.check()
  local h = vim.health
  h.start('coagent.nvim')

  if vim.fn.has('nvim-0.11') == 1 then
    h.ok('Neovim ' .. tostring(vim.version()))
  else
    h.error('Neovim 0.11+ is required')
  end

  if pcall(require, 'plenary.async') then
    h.ok('plenary.nvim found')
  else
    h.error('plenary.nvim not found (CopilotChat.nvim dependency)')
  end

  local Backend = require('coagent.backend.copilotchat')
  local ok, err = Backend.available()
  if ok then
    local v = '?'
    local path = vim.api.nvim_get_runtime_file('version.txt', true)
    for _, p in ipairs(path) do
      if p:find('CopilotChat', 1, true) then
        local f = io.open(p)
        if f then
          v = vim.trim(f:read('*a'))
          f:close()
        end
      end
    end
    h.ok('CopilotChat.nvim found (version ' .. v .. '); authentication and API access are delegated to it')
  else
    h.error(err)
  end

  for _, exe in ipairs({ 'git', 'rg' }) do
    if vim.fn.executable(exe) == 1 then
      h.ok(exe .. ' found')
    elseif exe == 'rg' then
      h.warn('ripgrep (rg) not found: search falls back to grep, glob to a slower directory scan')
    else
      h.warn(exe .. ' not found')
    end
  end

  local sb_mod = require('coagent.tools.sandbox')
  local sb = sb_mod.backend()
  if sb then
    h.ok('command sandbox available: ' .. sb)
  else
    h.warn('no command sandbox: ' .. sb_mod.unavailable_reason() .. '. Auto mode then runs allowlisted commands unconfined (supervised mode is unaffected).')
  end
  h.info('judge mode never uses the command sandbox (GPUs work): hard rules, then a judge model decide (:help coagent-judge)')

  if pcall(vim.treesitter.language.add, 'markdown') then
    h.ok('treesitter markdown parser available')
  else
    h.info('treesitter markdown parser missing; using legacy markdown syntax')
  end
  if pcall(require, 'render-markdown') then
    h.info("render-markdown.nvim found: add 'coagent' to its file_types to render the panel")
  end

  M.check_documents(h)
  M.check_plotscope(h)

  local cfg = require('coagent.config').options
  local templates, warnings = require('coagent.agent.templates').all(cfg.prompts)
  for _, w in ipairs(warnings) do
    h.warn(w)
  end
  local slash = require('coagent.ui.slash')
  for key, t in pairs(templates) do
    if slash.get(key) and not slash.get(key).template then
      h.warn('prompts.' .. t.name .. ': /' .. key .. ' is a built-in command; use :CoagentPrompt ' .. key)
    end
  end
  local n = cfg.notify or {}
  h.info('notify on: ' .. table.concat(n.on or {}, ', ') .. '; bell: ' .. tostring(n.bell ~= false) .. '; desktop: ' .. tostring(n.desktop == true))
  if n.desktop then
    local cmd = require('coagent.ui.notify').sys.desktop_cmd()
    if cmd then
      h.ok('desktop notifications via ' .. cmd[1])
    else
      h.warn('notify.desktop is on but neither notify-send (Linux) nor osascript (macOS) was found')
    end
  end
  if n.only_when_unfocused ~= false and vim.env.TMUX then
    h.info("inside tmux: notifications need focus events (`set -g focus-events on` in tmux.conf)")
  end
  h.info('#url references: ' .. (cfg.references.url == false and 'disabled' or 'enabled'))
  do
    local r = cfg.roles or {}
    local Roles = require('coagent.agent.roles')
    if Roles.PRESETS[r.preset or 'single'] and Roles.PRESETS[r.preset or 'single'].advisor then
      h.info(string.format('roles: %s; supervision: %s (advisor %s)', r.preset, r.supervision or 'standard', r.advisor_model or 'the selected model'))
      if (cfg.model or '') == 'auto' then
        h.warn("the builder model is 'auto' while the advisor supervises: pin a model (accuracy, prompt caching)")
      end
    end
  end
  h.info('mode: ' .. cfg.mode .. '; sessions: ' .. (cfg.session.persist and (cfg.session.dir or (vim.fn.stdpath('state') .. '/coagent/sessions')) or 'not persisted'))
end

return M
