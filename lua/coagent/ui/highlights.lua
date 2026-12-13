--- Highlight groups. All link to standard groups (default = true) so they
--- follow the colorscheme and work in 256-color and true-color terminals.
local M = {}

M.groups = {
  CoagentUser = { link = 'Title' },
  CoagentAssistant = { link = 'Function' },
  CoagentOk = { link = 'DiagnosticOk' },
  CoagentError = { link = 'DiagnosticError' },
  CoagentWarn = { link = 'DiagnosticWarn' },
  CoagentInfo = { link = 'DiagnosticInfo' },
  CoagentRunning = { link = 'DiagnosticInfo' },
  CoagentApproval = { link = 'WarningMsg' },
  CoagentDim = { link = 'Comment' },
  CoagentTool = { link = 'Normal' },
  CoagentKey = { link = 'Special' },
  CoagentSummary = { link = 'Special' },
  CoagentDiffAdd = { link = 'Added' },
  CoagentDiffDelete = { link = 'Removed' },
  CoagentDiffHunk = { link = 'Changed' },
  CoagentBar = { link = 'StatusLine' },
  CoagentBarState = { link = 'StatusLine' },
  CoagentBarBusy = { link = 'DiagnosticInfo' },
  CoagentBarAlert = { link = 'WarningMsg' },
  CoagentPlaceholder = { link = 'Comment' },
  CoagentAccepted = { link = 'DiagnosticOk' },
  CoagentRejected = { link = 'DiagnosticError' },
  -- inline edit preview (whole-line backgrounds)
  CoagentInlineAdd = { link = 'DiffAdd' },
  CoagentInlineDelete = { link = 'DiffDelete' },
  CoagentInlinePending = { link = 'Visual' },
  -- token / context breakdown visualizer (:CoagentContext / /context)
  CoagentTokUser = { link = 'DiagnosticInfo' },
  CoagentTokAssistant = { link = 'DiagnosticOk' },
  CoagentTokTool = { link = 'Special' },
  CoagentTokSummary = { link = 'Type' },
  CoagentTokHarness = { link = 'DiagnosticWarn' },
  CoagentTokToolsSchema = { link = 'String' },
  CoagentTokMcp = { link = 'DiagnosticError' },
  CoagentTokMemory = { link = 'Title' },
  CoagentTokCache = { link = 'Added' },
  CoagentTokCacheWrite = { link = 'Changed' },
  CoagentTokUncached = { link = 'DiagnosticInfo' },
  CoagentTokBuffer = { link = 'Comment' },
  CoagentTokFree = { link = 'NonText' },
  -- rich terminal Markdown rendering (coagent.ui.markdown)
  CoagentMdH1 = { link = 'Title' },
  CoagentMdH2 = { link = 'Function' },
  CoagentMdH3 = { link = 'Statement' },
  CoagentMdH4 = { link = 'Type' },
  CoagentMdRule = { link = 'NonText' },
  CoagentMdBold = { bold = true },
  CoagentMdItalic = { italic = true },
  CoagentMdStrike = { strikethrough = true, link = 'Comment' },
  CoagentMdCode = { link = 'String' },
  CoagentMdCodeBlock = { link = 'Normal' },
  CoagentMdCodeBorder = { link = 'Comment' },
  CoagentMdCodeLang = { link = 'Type' },
  CoagentMdLink = { underline = true, link = 'Identifier' },
  CoagentMdLinkUrl = { link = 'Comment' },
  CoagentMdQuote = { link = 'Comment' },
  CoagentMdQuoteBar = { link = 'Special' },
  CoagentMdBullet = { link = 'Special' },
  CoagentMdCheckDone = { link = 'DiagnosticOk' },
  CoagentMdCheckTodo = { link = 'DiagnosticWarn' },
  CoagentMdTableBorder = { link = 'Comment' },
  CoagentMdTableHead = { bold = true, link = 'Title' },
  CoagentMdAlertNote = { link = 'DiagnosticInfo' },
  CoagentMdAlertTip = { link = 'DiagnosticOk' },
  CoagentMdAlertImportant = { link = 'Special' },
  CoagentMdAlertWarn = { link = 'DiagnosticWarn' },
  CoagentMdAlertCaution = { link = 'DiagnosticError' },
}

function M.setup()
  for name, def in pairs(M.groups) do
    local spec = { default = true }
    if def.link then
      local target = def.link
      -- 'Added'/'Removed'/'Changed' exist since Neovim 0.10; fall back for older colorschemes.
      if vim.fn.hlexists(target) == 0 then
        target = ({ Added = 'DiffAdd', Removed = 'DiffDelete', Changed = 'DiffChange' })[target] or 'Normal'
      end
      if def.bold or def.italic or def.underline or def.strikethrough then
        -- Copy foreground/background from target so style flags (bold/underline/etc.) apply
        local ok, base = pcall(vim.api.nvim_get_hl, 0, { name = target, link = false })
        if ok and type(base) == 'table' then
          spec.fg = base.fg
          spec.ctermfg = base.ctermfg
        end
        spec.bold = def.bold
        spec.italic = def.italic
        spec.underline = def.underline
        spec.strikethrough = def.strikethrough
      else
        spec.link = target
      end
    else
      spec.bold = def.bold
      spec.italic = def.italic
      spec.underline = def.underline
      spec.strikethrough = def.strikethrough
    end
    vim.api.nvim_set_hl(0, name, spec)
  end
end

return M
