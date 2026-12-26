--- Local, zero-LLM static code analyzer for Repository Intelligence.
---
--- Uses Neovim's built-in Tree-sitter (`vim.treesitter.get_string_parser`) when
--- a grammar is installed for the file's language, and falls back cleanly to a
--- lightweight comment/string-aware Lua scanner otherwise.
---
--- Produces:
---   - Per-file structural cards (symbols, imports, leading summary/docstring,
---     CLI flags, entrypoint marker, line/byte counts)
---   - Local dependency graph (import edges, shared hubs, standalone/isolated scripts)
---   - Near-duplicate / similar-script clusters via normalized code k-shingles +
---     MinHash pre-filtering + exact Jaccard similarity
---   - Representative file selection so LLM audits inspect hubs, cluster
---     representatives, and unique scripts instead of burning budget on clones
local util = require('coagent.core.util')

local M = {}

M.CODE_EXT = {
  py = 'python',
  lua = 'lua',
  js = 'javascript',
  mjs = 'javascript',
  cjs = 'javascript',
  jsx = 'javascript',
  ts = 'typescript',
  tsx = 'tsx',
  go = 'go',
  rs = 'rust',
  c = 'c',
  h = 'c',
  cpp = 'cpp',
  cc = 'cpp',
  cxx = 'cpp',
  hpp = 'cpp',
  sh = 'bash',
  bash = 'bash',
  rb = 'ruby',
  java = 'java',
}

local IGNORE_SYMBOLS = {
  init = true,
  __init__ = true,
  main = true,
  new = true,
  setup = true,
  run = true,
  get = true,
  set = true,
}

local ts_lang_cache = {}

local function has_treesitter(lang)
  if not lang or not vim.treesitter or not vim.treesitter.get_string_parser then
    return false
  end
  if ts_lang_cache[lang] ~= nil then
    return ts_lang_cache[lang]
  end
  local ok = pcall(vim.treesitter.language.add, lang)
  if ok then
    -- Verify get_string_parser actually succeeds on a trivial string
    ok = pcall(vim.treesitter.get_string_parser, '', lang)
  end
  ts_lang_cache[lang] = ok == true
  return ts_lang_cache[lang]
end

---@param p string
---@return string? lang
function M.lang_for_path(p)
  local ext = (vim.fs.basename(tostring(p or '')):lower():match('%.([%w]+)$') or '')
  return M.CODE_EXT[ext]
end

---@param p string
---@return boolean
function M.is_test_path(p)
  local base = vim.fs.basename(tostring(p or '')):lower()
  return p:match('^tests?/') ~= nil
    or p:match('/tests?/') ~= nil
    or base:match('^test_') ~= nil
    or base:match('_test%.') ~= nil
    or base:match('_spec%.') ~= nil
    or base:match('%.test%.') ~= nil
    or base:match('%.spec%.') ~= nil
end

local function clean_summary(text)
  local s = tostring(text or '')
  s = s:gsub('^%s*["\']+', ''):gsub('["\']+%s*$', '')
  s = s:gsub('^%s*[#%-%/%*]+%s*', '')
  s = s:gsub('%s+', ' ')
  s = vim.trim(s)
  if #s > 120 then
    s = util.ellipsize(s, 120)
  end
  return s ~= '' and s or nil
end

local function push_unique(list, seen, val, limit)
  if not val or val == '' or seen[val] then
    return
  end
  if limit and #list >= limit then
    return
  end
  seen[val] = true
  table.insert(list, val)
end

------------------------------------------------------------------------------
-- Language-specific comment/docstring & CLI helpers
------------------------------------------------------------------------------

local function extract_leading_summary(content, lang)
  local lines = vim.split(content or '', '\n', { plain = true })
  local i = 1
  -- Skip shebang, blank lines, encoding cookies
  while i <= #lines and i <= 15 do
    local l = lines[i]
    if l:match('^%s*$') or l:match('^#!') or l:match('coding[:=]') then
      i = i + 1
    else
      break
    end
  end
  if i > #lines then
    return nil
  end
  local line = lines[i]
  -- Python module docstring ("""...""" or '''...''')
  if lang == 'python' then
    local q = line:match('^%s*(""")') or line:match("^%s*(''')")
    if q then
      local after = line:gsub('^%s*' .. q, '', 1)
      local inline = after:match('^(.-)' .. q)
      if inline and vim.trim(inline) ~= '' then
        return clean_summary(inline)
      end
      if vim.trim(after) ~= '' then
        return clean_summary(after)
      end
      for j = i + 1, math.min(#lines, i + 6) do
        local body = lines[j]:gsub(q .. '.*$', '')
        if vim.trim(body) ~= '' then
          return clean_summary(body)
        end
      end
    end
  end
  -- Block comment /* ... */
  if line:match('^%s*/%*') then
    local after = line:gsub('^%s*/%*+%s*', ''):gsub('%*/.*$', '')
    if vim.trim(after) ~= '' then
      return clean_summary(after)
    end
    for j = i + 1, math.min(#lines, i + 6) do
      local body = lines[j]:gsub('^%s*%*+%s*', ''):gsub('%*/.*$', '')
      if vim.trim(body) ~= '' then
        return clean_summary(body)
      end
    end
  end
  -- Line comments (#, --, //)
  local comment_pat = (lang == 'lua') and '^%s*%-%-+%s*(.+)$'
    or (lang == 'python' or lang == 'bash' or lang == 'ruby') and '^%s*#+%s*(.+)$'
    or '^%s*//+%s*(.+)$'
  local first = line:match(comment_pat)
  if first and not first:match('^type:%s') and not first:match('^eslint') and not first:match('^@') and not first:match('^%-%-%-') then
    return clean_summary(first)
  end
  -- Lua `---` doc comment
  if lang == 'lua' then
    local doc = line:match('^%s*%-%-%-+%s*(.+)$')
    if doc and not doc:match('^@') then
      return clean_summary(doc)
    end
  end
  return nil
end

local function extract_cli_flags(content, lang)
  local flags, seen = {}, {}
  if lang == 'python' then
    for flag in (content or ''):gmatch('add_argument%s*%([^%)\n]-["\'](%-%-[%w][%w_%-]*)["\']') do
      push_unique(flags, seen, flag, 12)
    end
    for flag in (content or ''):gmatch('click%.option%s*%([^%)\n]-["\'](%-%-[%w][%w_%-]*)["\']') do
      push_unique(flags, seen, flag, 12)
    end
  elseif lang == 'javascript' or lang == 'typescript' or lang == 'tsx' then
    for flag in (content or ''):gmatch('%.option%s*%([^%)\n]-["\'](%-%-[%w][%w_%-]*)') do
      push_unique(flags, seen, flag, 12)
    end
  elseif lang == 'go' then
    for flag in (content or ''):gmatch('flag%.%w+%s*%(%s*"([%w][%w_%-]*)"') do
      push_unique(flags, seen, '--' .. flag, 12)
    end
  elseif lang == 'bash' then
    for flag in (content or ''):gmatch('(%-%-[%w][%w_%-]*)%s*%)') do
      push_unique(flags, seen, flag, 12)
    end
  end
  return flags
end

local function detect_entrypoint(content, lang)
  if not content or content == '' then
    return false
  end
  if content:match('^#!') then
    return true
  end
  if lang == 'python' then
    return content:find("__name__%s*==%s*['\"]__main__['\"]") ~= nil
      or content:find('ArgumentParser%s*%(') ~= nil
      or content:find('@click%.command') ~= nil
      or content:find('typer%.run%s*%(') ~= nil
  elseif lang == 'go' then
    return content:match('^%s*package%s+main%f[%W]') ~= nil and content:find('func%s+main%s*%(') ~= nil
  elseif lang == 'rust' or lang == 'c' or lang == 'cpp' then
    return content:find('%f[%w]main%s*%(') ~= nil
  elseif lang == 'bash' then
    return true
  end
  return false
end

------------------------------------------------------------------------------
-- Normalized token stream & k-shingle MinHash for clone / similarity detection
------------------------------------------------------------------------------

local KEYWORDS = {
  -- Python / Lua / JS / TS / Go / Rust / C / Bash common structural keywords
  ['def'] = true, ['class'] = true, ['return'] = true, ['if'] = true, ['elif'] = true,
  ['else'] = true, ['for'] = true, ['while'] = true, ['with'] = true, ['as'] = true,
  ['try'] = true, ['except'] = true, ['finally'] = true, ['raise'] = true, ['yield'] = true,
  ['import'] = true, ['from'] = true, ['async'] = true, ['await'] = true, ['lambda'] = true,
  ['in'] = true, ['not'] = true, ['and'] = true, ['or'] = true, ['is'] = true,
  ['local'] = true, ['function'] = true, ['then'] = true, ['end'] = true, ['do'] = true,
  ['elseif'] = true, ['repeat'] = true, ['until'] = true, ['const'] = true, ['let'] = true,
  ['var'] = true, ['export'] = true, ['switch'] = true, ['case'] = true, ['break'] = true,
  ['continue'] = true, ['func'] = true, ['struct'] = true, ['interface'] = true, ['type'] = true,
  ['fn'] = true, ['pub'] = true, ['match'] = true, ['impl'] = true, ['use'] = true,
  ['true'] = true, ['false'] = true, ['True'] = true, ['False'] = true, ['None'] = true,
  ['nil'] = true, ['null'] = true,
}

--- Strip comments and replace string/number literals with placeholders so
--- copied scripts with renamed literals or comments still match structurally.
local function strip_for_tokens(content, lang)
  local s = tostring(content or '')
  if lang == 'python' then
    -- Strip triple-quoted strings (often docstrings)
    s = s:gsub('""".-"""', ' <STR> ')
    s = s:gsub("'''.-'''", ' <STR> ')
    -- Strip # comments line-by-line (preserving strings roughly)
    local out = {}
    for _, line in ipairs(vim.split(s, '\n', { plain = true })) do
      line = line:gsub('"(.-)"', ' <STR> ')
      line = line:gsub("'(.-)'", ' <STR> ')
      line = line:gsub('#.*$', '')
      table.insert(out, line)
    end
    s = table.concat(out, '\n')
  elseif lang == 'lua' then
    s = s:gsub('%-%-%[%[.-%]%]', ' ')
    local out = {}
    for _, line in ipairs(vim.split(s, '\n', { plain = true })) do
      line = line:gsub('"(.-)"', ' <STR> ')
      line = line:gsub("'(.-)'", ' <STR> ')
      line = line:gsub('%-%-.*$', '')
      table.insert(out, line)
    end
    s = table.concat(out, '\n')
  elseif lang == 'bash' or lang == 'ruby' then
    local out = {}
    for _, line in ipairs(vim.split(s, '\n', { plain = true })) do
      line = line:gsub('"(.-)"', ' <STR> ')
      line = line:gsub("'(.-)'", ' <STR> ')
      line = line:gsub('#.*$', '')
      table.insert(out, line)
    end
    s = table.concat(out, '\n')
  else
    -- C-like (JS/TS/Go/Rust/C/C++/Java)
    s = s:gsub('/%*.-%*/', ' ')
    local out = {}
    for _, line in ipairs(vim.split(s, '\n', { plain = true })) do
      line = line:gsub('"(.-)"', ' <STR> ')
      line = line:gsub("'(.-)'", ' <STR> ')
      line = line:gsub('`(.-)`', ' <STR> ')
      line = line:gsub('//.*$', '')
      table.insert(out, line)
    end
    s = table.concat(out, '\n')
  end
  -- Normalize hex / float / integer literals
  s = s:gsub('%f[%w]0[xX][%da-fA-F]+%f[%W]', ' <NUM> ')
  s = s:gsub('%f[%d]%d+%.?%d*[eE]?[%+%-]?%d*%f[%W]', ' <NUM> ')
  return s
end

--- Fast 31-bit FNV-1a-like hash in pure Lua (exact in IEEE-754 double).
local function hash31(str)
  local h = 2166136261 % 2147483647
  for i = 1, #str do
    h = ((h * 16777619) + str:byte(i)) % 2147483647
  end
  return h
end

local NUM_MINHASH = 32
local MINHASH_P = 2147483647
local MINHASH_A = {}
local MINHASH_B = {}
do
  -- Deterministic LCG coefficients (small enough that a * x + b stays < 2^52)
  local seed = 1337
  for i = 1, NUM_MINHASH do
    seed = (seed * 48271) % 2147483647
    MINHASH_A[i] = (seed % 65521) + 1
    seed = (seed * 48271) % 2147483647
    MINHASH_B[i] = seed % 2147483647
  end
end

--- Build a set of hashed 4-token shingles and its MinHash signature.
--- Keeps API/attribute names and keywords while collapsing pure literal noise,
--- so copied scripts with different constants or comments match cleanly while
--- genuinely different algorithms stay separate.
---@param tokens string[]
---@return table<integer,boolean> shingles, integer shingle_count, integer[] sig
local function build_shingles(tokens)
  local shingles, count = {}, 0
  local n = #tokens
  local k = 4
  if n < k then
    return shingles, 0, {}
  end
  for i = 1, n - k + 1 do
    local gram = tokens[i] .. '\1' .. tokens[i + 1] .. '\1' .. tokens[i + 2] .. '\1' .. tokens[i + 3]
    local h = hash31(gram)
    if not shingles[h] then
      shingles[h] = true
      count = count + 1
    end
  end
  local sig = {}
  for m = 1, NUM_MINHASH do
    local a, b = MINHASH_A[m], MINHASH_B[m]
    local best = MINHASH_P
    for h in pairs(shingles) do
      local v = (a * h + b) % MINHASH_P
      if v < best then
        best = v
      end
    end
    sig[m] = best
  end
  return shingles, count, sig
end

local function tokenize_fallback(content, lang)
  local stripped = strip_for_tokens(content, lang)
  local tokens = {}
  local i, len = 1, #stripped
  while i <= len and #tokens < 3000 do
    local ws_e = stripped:match('^%s+()', i)
    if ws_e then
      i = ws_e
    else
      local head5 = stripped:sub(i, i + 4)
      if head5 == '<STR>' or head5 == '<NUM>' then
        table.insert(tokens, head5)
        i = i + 5
      else
        local id, id_e = stripped:match('^([%a_][%w_]*)()', i)
        if id then
          table.insert(tokens, id)
          i = id_e
        else
          local op, op_e = stripped:match('^([%(%)%[%]%{%}%,%:%;%.%=%+%-%*/<>!|&]+)()', i)
          if op then
            table.insert(tokens, #op <= 2 and op or op:sub(1, 2))
            i = op_e
          else
            i = i + 1
          end
        end
      end
    end
  end
  return tokens
end

------------------------------------------------------------------------------
-- Tree-sitter extractor (multi-language AST)
------------------------------------------------------------------------------

local TS_COMMENT_TYPES = {
  comment = true,
  line_comment = true,
  block_comment = true,
}

local TS_STRING_TYPES = {
  string = true,
  string_content = true,
  string_literal = true,
  interpreted_string_literal = true,
  raw_string_literal = true,
  template_string = true,
}

local TS_NUMBER_TYPES = {
  integer = true,
  float = true,
  number = true,
  int_literal = true,
  float_literal = true,
  integer_literal = true,
  number_literal = true,
}

local function ts_text(node, src)
  local ok, txt = pcall(vim.treesitter.get_node_text, node, src)
  return ok and txt or ''
end

local function ts_child_by_field(node, field)
  local ok, res = pcall(function()
    local list = node:field(field)
    return list and list[1] or nil
  end)
  return ok and res or nil
end

local function extract_treesitter(content, lang)
  local ok_p, parser = pcall(vim.treesitter.get_string_parser, content, lang)
  if not ok_p or not parser then
    return nil
  end
  local ok_t, trees = pcall(parser.parse, parser)
  if not ok_t or not trees or not trees[1] then
    return nil
  end
  local root = trees[1]:root()
  if not root then
    return nil
  end

  local symbols, sym_seen = {}, {}
  local imports, imp_seen = {}, {}
  local tokens = {}
  local max_nodes = 12000
  local visited = 0

  local function add_sym(name)
    name = vim.trim(tostring(name or ''))
    -- Take rightmost identifier if qualified (e.g. M.foo -> foo)
    name = name:match('([%a_][%w_]*)$') or ''
    if #name >= 3 and not IGNORE_SYMBOLS[name] then
      push_unique(symbols, sym_seen, name, 40)
    end
  end

  local function add_imp(mod)
    mod = vim.trim(tostring(mod or '')):gsub('^["\']', ''):gsub('["\']$', '')
    if mod ~= '' then
      push_unique(imports, imp_seen, mod, 50)
    end
  end

  local function walk(node, depth)
    visited = visited + 1
    if visited > max_nodes or depth > 60 then
      return
    end
    local ntype = node:type()
    if TS_COMMENT_TYPES[ntype] then
      return
    end

    -- Collect structural tokens from AST leaves/literals
    if #tokens < 3000 then
      if TS_STRING_TYPES[ntype] then
        table.insert(tokens, '<STR>')
      elseif TS_NUMBER_TYPES[ntype] then
        table.insert(tokens, '<NUM>')
      elseif node:child_count() == 0 then
        local txt = ts_text(node, content)
        if txt ~= '' and not txt:match('^%s+$') then
          table.insert(tokens, txt)
        end
      end
    end

    -- Language-aware symbol & import extraction
    if lang == 'python' then
      if ntype == 'function_definition' or ntype == 'class_definition' then
        if depth <= 4 then
          local name_node = ts_child_by_field(node, 'name')
          if name_node then
            add_sym(ts_text(name_node, content))
          end
        end
      elseif ntype == 'import_statement' then
        for child in node:iter_children() do
          local ct = child:type()
          if ct == 'dotted_name' then
            add_imp(ts_text(child, content))
          elseif ct == 'aliased_import' then
            local nm = ts_child_by_field(child, 'name')
            if nm then
              add_imp(ts_text(nm, content))
            end
          end
        end
      elseif ntype == 'import_from_statement' then
        local mod = ts_child_by_field(node, 'module_name')
        local mod_txt = mod and vim.trim(ts_text(mod, content)) or ''
        if mod_txt:match('^%.+$') then
          -- e.g. `from . import metrics, utils`
          for child in node:iter_children() do
            local ct = child:type()
            if ct == 'dotted_name' then
              add_imp(mod_txt .. vim.trim(ts_text(child, content)))
            elseif ct == 'aliased_import' then
              local nm = ts_child_by_field(child, 'name')
              if nm then
                add_imp(mod_txt .. vim.trim(ts_text(nm, content)))
              end
            end
          end
        elseif mod_txt ~= '' then
          add_imp(mod_txt)
        end
      end
    elseif lang == 'lua' then
      if ntype == 'function_declaration' then
        local name_node = ts_child_by_field(node, 'name')
        if name_node then
          add_sym(ts_text(name_node, content))
        end
      elseif ntype == 'assignment_statement' then
        local txt = ts_text(node, content)
        local fn_name = txt:match('^%s*[%w_%.]+%.([%a_][%w_]*)%s*=%s*function%s*%(')
          or txt:match('^%s*local%s+([%a_][%w_]*)%s*=%s*function%s*%(')
        if fn_name then
          add_sym(fn_name)
        end
      elseif ntype == 'function_call' then
        local fn = ts_child_by_field(node, 'name')
        if fn and ts_text(fn, content) == 'require' then
          local txt = ts_text(node, content)
          local req = txt:match('require%s*%(?%s*["\']([^"\']+)["\']')
          if req then
            add_imp(req)
          end
        end
      end
    elseif lang == 'javascript' or lang == 'typescript' or lang == 'tsx' then
      if ntype == 'function_declaration' or ntype == 'class_declaration' then
        local nm = ts_child_by_field(node, 'name')
        if nm then
          add_sym(ts_text(nm, content))
        end
      elseif ntype == 'variable_declarator' and depth <= 4 then
        local val = ts_child_by_field(node, 'value')
        if val and (val:type() == 'arrow_function' or val:type() == 'function_expression' or val:type() == 'function') then
          local nm = ts_child_by_field(node, 'name')
          if nm then
            add_sym(ts_text(nm, content))
          end
        end
      elseif ntype == 'import_statement' then
        local src_node = ts_child_by_field(node, 'source')
        if src_node then
          add_imp(ts_text(src_node, content))
        end
      elseif ntype == 'call_expression' then
        local fn = ts_child_by_field(node, 'function')
        if fn and ts_text(fn, content) == 'require' then
          local txt = ts_text(node, content)
          local req = txt:match('require%s*%(%s*["\']([^"\']+)["\']')
          if req then
            add_imp(req)
          end
        end
      end
    elseif lang == 'go' then
      if ntype == 'function_declaration' or ntype == 'method_declaration' then
        local nm = ts_child_by_field(node, 'name')
        if nm then
          add_sym(ts_text(nm, content))
        end
      elseif ntype == 'type_spec' then
        local nm = ts_child_by_field(node, 'name')
        if nm then
          add_sym(ts_text(nm, content))
        end
      elseif ntype == 'import_spec' then
        local p = ts_child_by_field(node, 'path')
        if p then
          add_imp(ts_text(p, content))
        end
      end
    elseif lang == 'rust' then
      if ntype == 'function_item' or ntype == 'struct_item' or ntype == 'enum_item' or ntype == 'trait_item' then
        local nm = ts_child_by_field(node, 'name')
        if nm then
          add_sym(ts_text(nm, content))
        end
      elseif ntype == 'use_declaration' then
        local txt = ts_text(node, content):gsub('^use%s+', ''):gsub(';%s*$', '')
        add_imp(txt)
      end
    elseif lang == 'c' or lang == 'cpp' then
      if ntype == 'function_definition' then
        local decl = ts_child_by_field(node, 'declarator')
        if decl then
          local nm = ts_text(decl, content):match('([%a_][%w_]*)%s*%(')
          if nm then
            add_sym(nm)
          end
        end
      elseif ntype == 'preproc_include' then
        local p = ts_child_by_field(node, 'path')
        if p then
          local inc = ts_text(p, content):gsub('^[<"]', ''):gsub('[>"]$', '')
          add_imp(inc)
        end
      end
    elseif lang == 'bash' then
      if ntype == 'function_definition' then
        local nm = ts_child_by_field(node, 'name')
        if nm then
          add_sym(ts_text(nm, content))
        end
      elseif ntype == 'command' then
        local txt = ts_text(node, content)
        local src = txt:match('^%s*source%s+["\']?([^%s"\';]+)["\']?') or txt:match('^%s*%.%s+["\']?([^%s"\';]+)["\']?')
        if src then
          add_imp(src)
        end
      end
    end

    -- Don't descend inside string literals for token noise
    if TS_STRING_TYPES[ntype] or TS_NUMBER_TYPES[ntype] then
      return
    end
    for child in node:iter_children() do
      walk(child, depth + 1)
    end
  end

  walk(root, 0)
  return {
    symbols = symbols,
    imports = imports,
    tokens = tokens,
  }
end

------------------------------------------------------------------------------
-- Fallback pattern extractor (zero external dependencies)
------------------------------------------------------------------------------

local function extract_fallback(content, lang)
  local symbols, sym_seen = {}, {}
  local imports, imp_seen = {}, {}

  local function add_sym(name)
    if name and #name >= 3 and not IGNORE_SYMBOLS[name] then
      push_unique(symbols, sym_seen, name, 40)
    end
  end

  local function add_imp(mod)
    mod = vim.trim(tostring(mod or '')):gsub('^["\']', ''):gsub('["\']$', '')
    if mod ~= '' then
      push_unique(imports, imp_seen, mod, 50)
    end
  end

  local in_block = false
  for _, raw_line in ipairs(vim.split(content or '', '\n', { plain = true })) do
    local line = raw_line
    -- Skip Python triple-quote blocks / C block comments roughly
    if lang == 'python' then
      local _, q3 = line:gsub('"""', '')
      local _, s3 = line:gsub("'''", '')
      if (q3 + s3) % 2 == 1 then
        in_block = not in_block
      end
    elseif lang ~= 'lua' and lang ~= 'bash' and lang ~= 'ruby' then
      if in_block then
        if line:find('%*/') then
          in_block = false
          line = line:gsub('^.-%*/', '')
        else
          line = ''
        end
      elseif line:find('/%*') and not line:find('%*/') then
        in_block = true
        line = line:gsub('/%*.*$', '')
      end
    end

    if not in_block and line ~= '' then
      -- Strip trailing line comments outside strings
      local code = line
      if lang == 'python' or lang == 'bash' or lang == 'ruby' then
        if code:match('^%s*#') then
          code = ''
        end
      elseif lang == 'lua' then
        if code:match('^%s*%-%-') then
          code = ''
        end
      else
        if code:match('^%s*//') then
          code = ''
        end
      end

      if code ~= '' then
        if lang == 'python' then
          add_sym(code:match('^%s*async%s+def%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*def%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*class%s+([%a_][%w_]*)'))
          local from_mod, from_names = code:match('^%s*from%s+([%.%w_]+)%s+import%s+(.+)$')
          if from_mod then
            if from_mod:match('^%.+$') then
              from_names = from_names:gsub('#.*$', ''):gsub('[%(%)]', '')
              for part in from_names:gmatch('[^,]+') do
                local nm = vim.trim(part):match('^([%w_]+)')
                if nm then
                  add_imp(from_mod .. nm)
                end
              end
            else
              add_imp(from_mod)
            end
          else
            local imp_list = code:match('^%s*import%s+(.+)$')
            if imp_list then
              imp_list = imp_list:gsub('#.*$', '')
              for part in imp_list:gmatch('[^,]+') do
                local mod = vim.trim(part):match('^([%w_%.]+)')
                if mod then
                  add_imp(mod)
                end
              end
            end
          end
        elseif lang == 'lua' then
          add_sym(code:match('^%s*function%s+[%w_%.%:]*[%.%:]([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*local%s+function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*[%w_%.]+%.([%a_][%w_]*)%s*=%s*function%s*%('))
          add_sym(code:match('^%s*local%s+([%a_][%w_]*)%s*=%s*function%s*%('))
          for req in code:gmatch('require%s*%(?%s*["\']([^"\']+)["\']') do
            add_imp(req)
          end
        elseif lang == 'javascript' or lang == 'typescript' or lang == 'tsx' then
          add_sym(code:match('^%s*export%s+default%s+function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*export%s+async%s+function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*export%s+function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*async%s+function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*function%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*export%s+class%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*class%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*export%s+const%s+([%a_][%w_]*)%s*=%s*async%s*%('))
          add_sym(code:match('^%s*export%s+const%s+([%a_][%w_]*)%s*=%s*function%s*%('))
          add_sym(code:match('^%s*export%s+const%s+([%a_][%w_]*)%s*=.-=>'))
          local imp_from = code:match('from%s+["\']([^"\']+)["\']') or code:match('^%s*import%s+["\']([^"\']+)["\']')
          if imp_from then
            add_imp(imp_from)
          end
          for req in code:gmatch('require%s*%(%s*["\']([^"\']+)["\']') do
            add_imp(req)
          end
        elseif lang == 'go' then
          add_sym(code:match('^%s*func%s+%([^%)]+%)%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*func%s+([%a_][%w_]*)%s*%('))
          add_sym(code:match('^%s*type%s+([%a_][%w_]*)%s+struct'))
          local imp = code:match('^%s*import%s+"([^"]+)"') or code:match('^%s*"([^"]+)"%s*$')
          if imp then
            add_imp(imp)
          end
        elseif lang == 'rust' then
          add_sym(code:match('^%s*pub%s+async%s+fn%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*pub%s+fn%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*fn%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*pub%s+struct%s+([%a_][%w_]*)'))
          local u = code:match('^%s*use%s+([^;]+);')
          if u then
            add_imp(u)
          end
        elseif lang == 'c' or lang == 'cpp' then
          local inc = code:match('^%s*#%s*include%s+"([^"]+)"')
          if inc then
            add_imp(inc)
          end
        elseif lang == 'bash' then
          add_sym(code:match('^%s*function%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*([%a_][%w_]*)%s*%(%)%s*{'))
          local src = code:match('^%s*source%s+["\']?([^%s"\';]+)["\']?') or code:match('^%s*%.%s+["\']?([^%s"\';]+)["\']?')
          if src then
            add_imp(src)
          end
        else
          add_sym(code:match('^%s*def%s+([%a_][%w_]*)'))
          add_sym(code:match('^%s*class%s+([%a_][%w_]*)'))
        end
      end
    end
  end

  return {
    symbols = symbols,
    imports = imports,
    tokens = tokenize_fallback(content, lang),
  }
end

------------------------------------------------------------------------------
-- Single-file analysis
------------------------------------------------------------------------------

------------------------------------------------------------------------------
-- Batch Python stdlib AST + tokenize extractor (zero external dependencies)
------------------------------------------------------------------------------

local PY_AST_SCRIPT = [=[
import ast, io, json, re, sys, tokenize

IGNORE_SYMS = {"init", "__init__", "main", "new", "setup", "run", "get", "set"}
FLAG_RE = re.compile(r"^--[A-Za-z0-9][A-Za-z0-9_-]*$")

def clean_summary(s):
    if not s:
        return None
    for line in s.splitlines():
        line = line.strip()
        if line:
            line = re.sub(r"\s+", " ", line)
            return line[:120]
    return None

def leading_comment(src):
    for line in src.splitlines()[:15]:
        st = line.strip()
        if not st or st.startswith("#!") or "coding" in st[:30]:
            continue
        if st.startswith("#"):
            txt = st.lstrip("#").strip()
            if txt and not txt.startswith(("type:", "@")):
                return txt[:120]
        break
    return None

def is_main_guard(node):
    if not isinstance(node, ast.If):
        return False
    test = node.test
    if isinstance(test, ast.Compare) and len(test.ops) == 1 and isinstance(test.ops[0], ast.Eq) and len(test.comparators) == 1:
        left, right = test.left, test.comparators[0]
        def is_name_dunder(n):
            return isinstance(n, ast.Name) and n.id == "__name__"
        def is_main_str(n):
            return isinstance(n, ast.Constant) and n.value == "__main__"
        return (is_name_dunder(left) and is_main_str(right)) or (is_main_str(left) and is_name_dunder(right))
    return False

def analyze_one(real_path):
    try:
        with open(real_path, "r", encoding="utf-8", errors="replace") as fh:
            src = fh.read()
    except Exception:
        return {"ok": False}
    if "\x00" in src:
        return {"ok": False}
    try:
        tree = ast.parse(src, filename=real_path)
    except SyntaxError:
        return {"ok": False}

    symbols, sym_seen = [], set()
    imports, imp_seen = [], set()
    cli_flags, flag_seen = [], set()
    is_entry = src.startswith("#!")

    def add_sym(nm):
        if nm and len(nm) >= 3 and nm not in IGNORE_SYMS and nm not in sym_seen and len(symbols) < 40:
            sym_seen.add(nm)
            symbols.append(nm)

    def add_imp(mod):
        if mod and mod not in imp_seen and len(imports) < 50:
            imp_seen.add(mod)
            imports.append(mod)

    def add_flag(fl):
        if fl and FLAG_RE.match(fl) and fl not in flag_seen and len(cli_flags) < 12:
            flag_seen.add(fl)
            cli_flags.append(fl)

    for stmt in tree.body:
        if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef)):
            add_sym(stmt.name)
        elif isinstance(stmt, ast.ClassDef):
            add_sym(stmt.name)
            for item in stmt.body:
                if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)) and not item.name.startswith("_"):
                    add_sym(item.name)
        elif is_main_guard(stmt):
            is_entry = True

    doc_spans = set()
    def mark_doc(node):
        body = getattr(node, "body", None)
        if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant) and isinstance(body[0].value.value, str):
            doc_spans.add((body[0].lineno, body[0].col_offset))

    mark_doc(tree)
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            mark_doc(node)
        elif isinstance(node, ast.Import):
            for alias in node.names:
                add_imp(alias.name)
        elif isinstance(node, ast.ImportFrom):
            dots = "." * (node.level or 0)
            if node.module:
                add_imp(dots + node.module)
            elif dots:
                for alias in node.names:
                    if alias.name != "*":
                        add_imp(dots + alias.name)
        elif isinstance(node, ast.Call):
            fn = node.func
            fn_name = fn.attr if isinstance(fn, ast.Attribute) else (fn.id if isinstance(fn, ast.Name) else "")
            if fn_name == "ArgumentParser":
                is_entry = True
            elif fn_name == "run" and isinstance(fn, ast.Attribute) and isinstance(fn.value, ast.Name) and fn.value.id == "typer":
                is_entry = True
            elif fn_name == "command" and isinstance(fn, ast.Attribute) and isinstance(fn.value, ast.Name) and fn.value.id == "click":
                is_entry = True
            elif fn_name in ("add_argument", "option"):
                for arg in node.args[:3]:
                    if isinstance(arg, ast.Constant) and isinstance(arg.value, str):
                        add_flag(arg.value)

    summary = clean_summary(ast.get_docstring(tree)) or leading_comment(src)

    tokens = []
    skip_types = {
        tokenize.ENCODING, tokenize.NL, tokenize.NEWLINE, tokenize.INDENT,
        tokenize.DEDENT, tokenize.COMMENT, tokenize.ENDMARKER,
    }
    fstring_mid = getattr(tokenize, "FSTRING_MIDDLE", None)
    try:
        for tok in tokenize.generate_tokens(io.StringIO(src).readline):
            if len(tokens) >= 1500:
                break
            tt = tok.type
            if tt in skip_types:
                continue
            if tt == tokenize.STRING or (fstring_mid is not None and tt == fstring_mid):
                if tt == tokenize.STRING and tok.start in doc_spans:
                    continue
                tokens.append("<STR>")
            elif tt == tokenize.NUMBER:
                tokens.append("<NUM>")
            else:
                s = tok.string.strip()
                if s:
                    tokens.append(s)
    except (tokenize.TokenError, IndentationError):
        pass

    return {
        "ok": True,
        "symbols": symbols,
        "imports": imports,
        "summary": summary,
        "cli_flags": cli_flags,
        "is_entrypoint": is_entry,
        "tokens": tokens,
        "lines": src.count("\n") + (1 if src else 0),
        "bytes": len(src.encode("utf-8")),
    }

items = json.loads(sys.stdin.read() or "[]")
out = {}
for it in items:
    out[it["path"]] = analyze_one(it["real"])
sys.stdout.write(json.dumps(out))
]=]

local function find_python()
  if vim.fn.executable('python3') == 1 then
    return 'python3'
  end
  if vim.fn.executable('python') == 1 then
    return 'python'
  end
  return nil
end

--- Parse a batch of Python files in ONE python3 stdlib `ast` + `tokenize` call.
---@param items {path:string, real:string}[]
---@return table<string,table>
function M.analyze_python_batch(items)
  if not items or #items == 0 then
    return {}
  end
  local py = find_python()
  if not py then
    return {}
  end
  local ok_enc, payload = pcall(vim.json.encode, items)
  if not ok_enc or not payload then
    return {}
  end
  local ok_run, res = pcall(function()
    return vim.system({ py, '-c', PY_AST_SCRIPT }, { stdin = payload, text = true }):wait(15000)
  end)
  if not ok_run or not res or res.code ~= 0 or not res.stdout or res.stdout == '' then
    return {}
  end
  local ok_dec, decoded = pcall(vim.json.decode, res.stdout)
  if not ok_dec or type(decoded) ~= 'table' then
    return {}
  end
  return decoded
end

------------------------------------------------------------------------------
-- Single-file analysis
------------------------------------------------------------------------------

--- Analyze one source file statically (preparsed Python AST, Tree-sitter, or fallback).
---@param path string workspace-relative path
---@param content string?
---@param opts {mtime:integer?, force_fallback:boolean?, preparsed:table?}?
---@return table card
function M.analyze_file(path, content, opts)
  opts = opts or {}
  local lang = M.lang_for_path(path)
  local pre = opts.preparsed
  if pre and pre.ok == true then
    local shingles, shingle_count, sig = build_shingles(pre.tokens or {})
    return {
      path = path,
      lang = lang or 'python',
      parser = 'python_ast',
      lines = tonumber(pre.lines) or 0,
      bytes = tonumber(pre.bytes) or 0,
      mtime = opts.mtime or 0,
      summary = type(pre.summary) == 'string' and pre.summary or nil,
      symbols = type(pre.symbols) == 'table' and pre.symbols or {},
      imports = type(pre.imports) == 'table' and pre.imports or {},
      cli_flags = type(pre.cli_flags) == 'table' and pre.cli_flags or {},
      is_entrypoint = pre.is_entrypoint == true,
      is_test = M.is_test_path(path),
      token_count = type(pre.tokens) == 'table' and #pre.tokens or 0,
      shingles = shingles,
      shingle_count = shingle_count,
      minhash = sig,
      deps = {},
      dependents = {},
      in_degree = 0,
    }
  end

  local text = tostring(content or '')
  local line_count = select(2, text:gsub('\n', '\n')) + (text ~= '' and 1 or 0)

  local parsed, parser_used
  if not opts.force_fallback and lang and has_treesitter(lang) then
    parsed = extract_treesitter(text, lang)
    if parsed then
      parser_used = 'treesitter'
    end
  end
  if not parsed then
    parsed = extract_fallback(text, lang or '')
    parser_used = 'fallback'
  end

  local shingles, shingle_count, sig = build_shingles(parsed.tokens or {})
  return {
    path = path,
    lang = lang or 'unknown',
    parser = parser_used,
    lines = line_count,
    bytes = #text,
    mtime = opts.mtime or 0,
    summary = extract_leading_summary(text, lang),
    symbols = parsed.symbols or {},
    imports = parsed.imports or {},
    cli_flags = extract_cli_flags(text, lang),
    is_entrypoint = detect_entrypoint(text, lang),
    is_test = M.is_test_path(path),
    token_count = #(parsed.tokens or {}),
    shingles = shingles,
    shingle_count = shingle_count,
    minhash = sig,
    deps = {},
    dependents = {},
    in_degree = 0,
  }
end

------------------------------------------------------------------------------
-- Local dependency resolution (cross-file graph)
------------------------------------------------------------------------------

local function dirname(p)
  local d = p:match('^(.+)/[^/]+$')
  return d or ''
end

local function norm_path(p)
  local parts = {}
  for seg in tostring(p or ''):gmatch('[^/]+') do
    if seg == '..' then
      if #parts > 0 then
        table.remove(parts)
      end
    elseif seg ~= '.' and seg ~= '' then
      table.insert(parts, seg)
    end
  end
  return table.concat(parts, '/')
end

--- Build a lookup table mapping module specifiers to repo-relative file paths.
local function build_module_index(paths)
  local by_exact = {}
  local by_stem = {} -- e.g. 'src/analysis/metrics' -> 'src/analysis/metrics.py'
  local by_dotted = {} -- e.g. 'src.analysis.metrics' or 'analysis.metrics' or 'metrics' -> { paths }
  local by_basename = {}

  local function add_map(tbl, key, p)
    if not key or key == '' then
      return
    end
    tbl[key] = tbl[key] or {}
    if not vim.tbl_contains(tbl[key], p) then
      table.insert(tbl[key], p)
    end
  end

  for _, p in ipairs(paths) do
    by_exact[p] = p
    local stem = p:gsub('%.[^/%.]+$', '')
    if not by_stem[stem] then
      by_stem[stem] = p
    end
    local base = vim.fs.basename(p)
    add_map(by_basename, base, p)
    add_map(by_basename, base:gsub('%.[^%.]+$', ''), p)

    -- Package init files (`foo/__init__.py`, `foo/init.lua`, `foo/index.ts`)
    local pkg = p:match('^(.+)/__init__%.py$')
      or p:match('^(.+)/init%.lua$')
      or p:match('^(.+)/index%.[jt]sx?$')
      or p:match('^(.+)/mod%.rs$')
    if pkg then
      if not by_stem[pkg] then
        by_stem[pkg] = p
      end
      add_map(by_dotted, pkg:gsub('/', '.'), p)
    end

    -- Dotted module suffixes (handles `src/...`, `lua/...`, `lib/...`, flat scripts)
    local dotted = stem:gsub('/', '.')
    add_map(by_dotted, dotted, p)
    local trimmed = stem:gsub('^src/', ''):gsub('^lua/', ''):gsub('^lib/', ''):gsub('^app/', ''):gsub('^pkg/', '')
    if trimmed ~= stem then
      add_map(by_dotted, trimmed:gsub('/', '.'), p)
    end
    -- Also index package init under stripped root
    if pkg then
      local tpkg = pkg:gsub('^src/', ''):gsub('^lua/', ''):gsub('^lib/', ''):gsub('^app/', '')
      if tpkg ~= pkg then
        add_map(by_dotted, tpkg:gsub('/', '.'), p)
      end
    end
  end

  return {
    exact = by_exact,
    stem = by_stem,
    dotted = by_dotted,
    basename = by_basename,
  }
end

local function pick_best_candidate(cands, importer_path)
  if not cands or #cands == 0 then
    return nil
  end
  if #cands == 1 then
    return cands[1] ~= importer_path and cands[1] or nil
  end
  local imp_dir = dirname(importer_path)
  -- Prefer a candidate sharing the same directory or longest prefix
  local best, best_score = nil, -1
  for _, c in ipairs(cands) do
    if c ~= importer_path then
      local score = 0
      if dirname(c) == imp_dir then
        score = 100
      else
        local i = 1
        while i <= #c and i <= #importer_path and c:sub(i, i) == importer_path:sub(i, i) do
          i = i + 1
        end
        score = i
      end
      if score > best_score then
        best, best_score = c, score
      end
    end
  end
  return best
end

local function resolve_import(card, imp, idx)
  local lang = card.lang
  local dir = dirname(card.path)

  -- Python relative import (`from .metrics import ...`, `from ..utils import ...`)
  if lang == 'python' and imp:sub(1, 1) == '.' then
    local dots, rest = imp:match('^(%.+)(.*)$')
    local base_dir = dir
    for _ = 2, #(dots or '.') do
      base_dir = dirname(base_dir)
    end
    local target = rest ~= '' and norm_path((base_dir ~= '' and (base_dir .. '/') or '') .. rest:gsub('%.', '/')) or base_dir
    if idx.stem[target] and idx.stem[target] ~= card.path then
      return idx.stem[target]
    end
    return nil
  end

  -- JS/TS/Bash/C relative path (`./foo`, `../bar`)
  if imp:sub(1, 2) == './' or imp:sub(1, 3) == '../' then
    local rel = norm_path((dir ~= '' and (dir .. '/') or '') .. imp)
    if idx.exact[rel] and idx.exact[rel] ~= card.path then
      return idx.exact[rel]
    end
    if idx.stem[rel] and idx.stem[rel] ~= card.path then
      return idx.stem[rel]
    end
    return nil
  end

  -- Exact path or header include (`foo/bar.h`, `scripts/helper.sh`)
  if idx.exact[imp] and idx.exact[imp] ~= card.path then
    return idx.exact[imp]
  end
  if idx.stem[imp] and idx.stem[imp] ~= card.path then
    return idx.stem[imp]
  end

  -- Dotted module lookup (Python `foo.bar`, Lua `coagent.core.util`, Rust `crate::foo::bar`)
  local dotted = imp:gsub('^crate::', ''):gsub('^self::', ''):gsub('^super::', ''):gsub('::', '.'):gsub('/', '.')
  -- Python puts the script's own directory on sys.path[0], so sibling imports resolve locally
  if lang == 'python' and dir ~= '' then
    local sib = norm_path(dir .. '/' .. dotted:gsub('%.', '/'))
    if idx.stem[sib] and idx.stem[sib] ~= card.path then
      return idx.stem[sib]
    end
  end
  local hit = pick_best_candidate(idx.dotted[dotted], card.path)
  if hit then
    return hit
  end
  -- Strip trailing symbol name when `from pkg.mod import fn` or `use crate::mod::Item`
  local parent = dotted:match('^(.+)%.[^%.]+$')
  if parent then
    hit = pick_best_candidate(idx.dotted[parent], card.path)
    if hit then
      return hit
    end
  end

  -- C/C++ local header by basename if unambiguous
  if (lang == 'c' or lang == 'cpp') and not imp:find('/', 1, true) then
    return pick_best_candidate(idx.basename[imp], card.path)
  end

  return nil
end

------------------------------------------------------------------------------
-- Similarity / near-duplicate clustering
------------------------------------------------------------------------------

local function minhash_est(sig_a, sig_b)
  local n = math.min(#sig_a, #sig_b)
  if n == 0 then
    return 0
  end
  local same = 0
  for i = 1, n do
    if sig_a[i] == sig_b[i] then
      same = same + 1
    end
  end
  return same / n
end

local function exact_jaccard(a, b)
  if a.shingle_count == 0 or b.shingle_count == 0 then
    return 0
  end
  local small, big = a.shingles, b.shingles
  if a.shingle_count > b.shingle_count then
    small, big = b.shingles, a.shingles
  end
  local inter = 0
  for h in pairs(small) do
    if big[h] then
      inter = inter + 1
    end
  end
  local union = a.shingle_count + b.shingle_count - inter
  return union > 0 and (inter / union) or 0
end

local function intersect_lists(lists)
  if #lists == 0 then
    return {}
  end
  local counts = {}
  for _, list in ipairs(lists) do
    local seen = {}
    for _, v in ipairs(list) do
      if not seen[v] then
        seen[v] = true
        counts[v] = (counts[v] or 0) + 1
      end
    end
  end
  local out = {}
  local min_need = math.max(2, math.ceil(#lists * 0.5))
  for v, c in pairs(counts) do
    if c >= min_need then
      table.insert(out, v)
    end
  end
  table.sort(out)
  return out
end

--- Cluster non-test code files that share high structural similarity.
local function cluster_similar(cards, threshold)
  threshold = threshold or 0.45
  local eligible = {}
  for _, c in ipairs(cards) do
    -- Skip tiny stubs and test files so clusters reflect real script/module duplication
    if not c.is_test and c.shingle_count >= 12 and c.lines >= 6 then
      table.insert(eligible, c)
    end
  end
  local n = #eligible
  if n < 2 then
    return {}
  end

  -- Union-Find for connected components of similar files
  local parent = {}
  for i = 1, n do
    parent[i] = i
  end
  local function find(x)
    while parent[x] ~= x do
      parent[x] = parent[parent[x]]
      x = parent[x]
    end
    return x
  end
  local function unite(a, b)
    local ra, rb = find(a), find(b)
    if ra ~= rb then
      parent[rb] = ra
    end
  end

  local pair_sims = {} -- [root_key] -> { sims }
  local edges = {}
  local use_minhash_prefilter = n > 60
  local prefilter_floor = math.max(0.15, threshold - 0.25)

  for i = 1, n - 1 do
    local a = eligible[i]
    for j = i + 1, n do
      local b = eligible[j]
      if a.lang == b.lang then
        -- Length ratio pre-check: Jaccard <= min(|A|,|B|)/max(|A|,|B|)
        local min_s = math.min(a.shingle_count, b.shingle_count)
        local max_s = math.max(a.shingle_count, b.shingle_count)
        if min_s / max_s >= threshold then
          local pass = true
          if use_minhash_prefilter then
            pass = minhash_est(a.minhash, b.minhash) >= prefilter_floor
          end
          if pass then
            local sim = exact_jaccard(a, b)
            if sim >= threshold then
              unite(i, j)
              table.insert(edges, { i = i, j = j, sim = sim })
            end
          end
        end
      end
    end
  end

  local groups = {}
  for i = 1, n do
    local r = find(i)
    groups[r] = groups[r] or {}
    table.insert(groups[r], eligible[i])
  end
  for _, e in ipairs(edges) do
    local r = find(e.i)
    pair_sims[r] = pair_sims[r] or {}
    table.insert(pair_sims[r], e.sim)
  end

  local clusters = {}
  for r, members in pairs(groups) do
    if #members >= 2 then
      table.sort(members, function(a, b)
        return a.path < b.path
      end)
      -- Pick representative: highest in_degree, then newest mtime, then largest lines, then path
      local rep = members[1]
      for k = 2, #members do
        local m = members[k]
        if m.in_degree ~= rep.in_degree then
          if m.in_degree > rep.in_degree then
            rep = m
          end
        elseif m.mtime ~= rep.mtime then
          if m.mtime > rep.mtime then
            rep = m
          end
        elseif m.lines ~= rep.lines then
          if m.lines > rep.lines then
            rep = m
          end
        end
      end
      local sims = pair_sims[r] or {}
      local sum = 0
      for _, s in ipairs(sims) do
        sum = sum + s
      end
      local avg = #sims > 0 and (sum / #sims) or threshold

      local sym_lists, dep_lists, file_paths = {}, {}, {}
      for _, m in ipairs(members) do
        table.insert(file_paths, m.path)
        table.insert(sym_lists, m.symbols)
        table.insert(dep_lists, m.deps)
      end

      table.insert(clusters, {
        files = file_paths,
        representative = rep.path,
        avg_similarity = math.floor(avg * 100 + 0.5) / 100,
        lang = members[1].lang,
        shared_symbols = vim.list_slice(intersect_lists(sym_lists), 1, 8),
        shared_deps = vim.list_slice(intersect_lists(dep_lists), 1, 6),
      })
    end
  end

  table.sort(clusters, function(a, b)
    if #a.files ~= #b.files then
      return #a.files > #b.files
    end
    if a.avg_similarity ~= b.avg_similarity then
      return a.avg_similarity > b.avg_similarity
    end
    return a.files[1] < b.files[1]
  end)
  for idx, cl in ipairs(clusters) do
    cl.id = idx
  end
  return clusters
end

------------------------------------------------------------------------------
-- Repository-wide static analysis
------------------------------------------------------------------------------

local VENV_PATH_SEGMENTS = {
  ['.venv'] = true,
  ['venv'] = true,
  ['.conda'] = true,
  ['virtualenv'] = true,
  ['site-packages'] = true,
  ['dist-packages'] = true,
  ['conda-meta'] = true,
  ['__pypackages__'] = true,
  ['node_modules'] = true,
  ['__pycache__'] = true,
}

local function is_ignored_env_path(p, venv_prefixes)
  for _, vdir in ipairs(venv_prefixes or {}) do
    if p == vdir or vim.startswith(p, vdir .. '/') then
      return true
    end
  end
  for part in tostring(p or ''):gmatch('[^/]+') do
    if VENV_PATH_SEGMENTS[part] or part:match('%.egg%-info$') then
      return true
    end
  end
  return false
end

--- Analyze all code files in `paths` locally with 0 LLM requests.
---@param ws Coagent.Workspace
---@param paths string[] workspace-relative file paths
---@param opts {max_files:integer?, max_file_read_bytes:integer?, similarity_threshold:number?, force_fallback:boolean?, no_python_ast:boolean?}?
---@return table analysis
function M.analyze_repo(ws, paths, opts)
  opts = opts or {}
  local max_files = opts.max_files or 1000
  local max_read = opts.max_file_read_bytes or 256 * 1024
  local sim_threshold = opts.similarity_threshold or 0.45

  -- Defensively skip any workspace-local virtualenv or site-packages paths
  -- even when callers pass raw path lists directly to analyze_repo().
  local Ledger = require('coagent.agent.ledger')
  local venv_prefixes = ws and ws.root and Ledger.detect_venv_dirs(ws.root) or {}

  local code_paths = {}
  for _, p in ipairs(paths or {}) do
    if M.lang_for_path(p) and not is_ignored_env_path(p, venv_prefixes) then
      table.insert(code_paths, p)
      if #code_paths >= max_files then
        break
      end
    end
  end

  -- Optional incremental per-file cache keyed by (path, size, mtime, ctime, mode)
  local CACHE_VERSION = 2
  local cache_path = type(opts.cache_path) == 'string' and opts.cache_path ~= '' and opts.cache_path or nil
  local cache_in = {}
  if cache_path then
    local raw_cache = util.read_file(cache_path)
    local dec = raw_cache and util.json_decode(raw_cache) or nil
    if type(dec) == 'table' and dec.version == CACHE_VERSION and type(dec.files) == 'table' then
      cache_in = dec.files
    end
  end
  local cache_out = {}
  local cache_hits, cache_misses = 0, 0
  local cache_dirty = false

  -- Collect stat info & batch-parse Python files in one python3 stdlib AST call
  local entries = {}
  local py_batch_items = {}
  local skipped = 0
  for _, p in ipairs(code_paths) do
    local info = ws:check(p)
    local st = info.inside and not info.protected and vim.uv.fs_stat(info.real)
    if st and st.type == 'file' and (st.size or 0) <= max_read then
      local mtime_sec = (st.mtime and st.mtime.sec) or 0
      local mtime_nsec = (st.mtime and st.mtime.nsec) or 0
      local ctime_sec = (st.ctime and st.ctime.sec) or 0
      local ctime_nsec = (st.ctime and st.ctime.nsec) or 0
      local sz = st.size or 0
      local fp = string.format('%d:%d.%d:%d.%d:%s', sz, mtime_sec, mtime_nsec, ctime_sec, ctime_nsec, opts.force_fallback and 'fb' or 'ast')
      local cached = cache_in[p]
      local entry = {
        path = p,
        real = info.real,
        lang = M.lang_for_path(p),
        mtime = mtime_sec,
        fp = fp,
        cached = (type(cached) == 'table' and cached.fp == fp and type(cached.card) == 'table') and cached.card or nil,
      }
      table.insert(entries, entry)
      if not entry.cached and entry.lang == 'python' and not opts.force_fallback and not opts.no_python_ast then
        table.insert(py_batch_items, { path = p, real = info.real })
      end
    else
      skipped = skipped + 1
    end
  end

  local py_parsed = #py_batch_items > 0 and M.analyze_python_batch(py_batch_items) or {}

  local cards = {}
  local by_path = {}
  local parser_counts = { python_ast = 0, treesitter = 0, fallback = 0 }

  local function serialize_card_for_cache(card)
    local skeys = {}
    for h in pairs(card.shingles or {}) do
      table.insert(skeys, h)
    end
    return {
      path = card.path,
      lang = card.lang,
      parser = card.parser,
      lines = card.lines,
      bytes = card.bytes,
      mtime = card.mtime,
      summary = card.summary,
      symbols = card.symbols,
      imports = card.imports,
      cli_flags = card.cli_flags,
      is_entrypoint = card.is_entrypoint,
      is_test = card.is_test,
      token_count = card.token_count,
      shingle_count = card.shingle_count,
      minhash = card.minhash,
      shingle_keys = skeys,
    }
  end

  local function hydrate_cached_card(c)
    local sh = {}
    for _, h in ipairs(c.shingle_keys or {}) do
      sh[h] = true
    end
    return {
      path = c.path,
      lang = c.lang,
      parser = c.parser or 'fallback',
      lines = tonumber(c.lines) or 0,
      bytes = tonumber(c.bytes) or 0,
      mtime = tonumber(c.mtime) or 0,
      summary = c.summary,
      symbols = type(c.symbols) == 'table' and vim.deepcopy(c.symbols) or {},
      imports = type(c.imports) == 'table' and vim.deepcopy(c.imports) or {},
      cli_flags = type(c.cli_flags) == 'table' and vim.deepcopy(c.cli_flags) or {},
      is_entrypoint = c.is_entrypoint == true,
      is_test = c.is_test == true,
      token_count = tonumber(c.token_count) or 0,
      shingles = sh,
      shingle_count = tonumber(c.shingle_count) or 0,
      minhash = type(c.minhash) == 'table' and vim.deepcopy(c.minhash) or {},
      deps = {},
      dependents = {},
      in_degree = 0,
    }
  end

  for _, entry in ipairs(entries) do
    local card
    if entry.cached then
      card = hydrate_cached_card(entry.cached)
      cache_hits = cache_hits + 1
      cache_out[entry.path] = cache_in[entry.path]
    else
      cache_misses = cache_misses + 1
      local pre = py_parsed[entry.path]
      if pre and pre.ok == true then
        card = M.analyze_file(entry.path, nil, {
          mtime = entry.mtime,
          preparsed = pre,
        })
      else
        local content = util.read_file(entry.real)
        if content and not content:find('\0', 1, true) then
          card = M.analyze_file(entry.path, content, {
            mtime = entry.mtime,
            force_fallback = opts.force_fallback,
          })
        else
          skipped = skipped + 1
        end
      end
      if card and cache_path then
        cache_out[entry.path] = { fp = entry.fp, card = serialize_card_for_cache(card) }
        cache_dirty = true
      end
    end
    if card then
      table.insert(cards, card)
      by_path[entry.path] = card
      parser_counts[card.parser] = (parser_counts[card.parser] or 0) + 1
    end
  end

  if cache_path and cache_dirty then
    pcall(function()
      vim.fn.mkdir(vim.fs.dirname(cache_path), 'p')
      local tmp = cache_path .. '.tmp'
      util.write_file(tmp, vim.json.encode({ version = CACHE_VERSION, updated_at = os.time(), files = cache_out }))
      vim.uv.fs_rename(tmp, cache_path)
    end)
  end

  -- Build local dependency graph across all analyzed files
  local idx = build_module_index(code_paths)
  for _, card in ipairs(cards) do
    local dep_seen = {}
    for _, imp in ipairs(card.imports) do
      local target = resolve_import(card, imp, idx)
      if target and by_path[target] and not dep_seen[target] then
        dep_seen[target] = true
        table.insert(card.deps, target)
        table.insert(by_path[target].dependents, card.path)
      end
    end
    table.sort(card.deps)
  end
  for _, card in ipairs(cards) do
    table.sort(card.dependents)
    card.in_degree = #card.dependents
  end

  -- Classify hubs, standalone scripts, isolated scripts, and duplicate symbols
  local hubs, standalone, isolated = {}, {}, {}
  local sym_locations = {}
  local basename_locations = {}
  for _, card in ipairs(cards) do
    if not card.is_test then
      local base = vim.fs.basename(card.path)
      basename_locations[base] = basename_locations[base] or {}
      table.insert(basename_locations[base], card.path)

      for _, sym in ipairs(card.symbols) do
        sym_locations[sym] = sym_locations[sym] or {}
        table.insert(sym_locations[sym], card.path)
      end

      if card.in_degree > 0 then
        table.insert(hubs, card)
      else
        table.insert(standalone, card)
        if #card.deps == 0 then
          table.insert(isolated, card)
        end
      end
    end
  end

  table.sort(hubs, function(a, b)
    if a.in_degree ~= b.in_degree then
      return a.in_degree > b.in_degree
    end
    return a.path < b.path
  end)
  table.sort(standalone, function(a, b)
    if a.is_entrypoint ~= b.is_entrypoint then
      return a.is_entrypoint
    end
    if a.mtime ~= b.mtime then
      return a.mtime > b.mtime
    end
    return a.path < b.path
  end)
  table.sort(isolated, function(a, b)
    return a.path < b.path
  end)

  local clusters = cluster_similar(cards, sim_threshold)

  -- Map path -> cluster metadata
  local cluster_by_path = {}
  for _, cl in ipairs(clusters) do
    for _, p in ipairs(cl.files) do
      cluster_by_path[p] = {
        id = cl.id,
        size = #cl.files,
        is_representative = (p == cl.representative),
        representative = cl.representative,
        avg_similarity = cl.avg_similarity,
      }
    end
  end

  -- Duplicate symbol locations (non-test)
  local duplicate_symbols = {}
  for sym, locs in pairs(sym_locations) do
    if #locs >= 2 then
      table.sort(locs)
      table.insert(duplicate_symbols, { symbol = sym, files = locs })
    end
  end
  table.sort(duplicate_symbols, function(a, b)
    if #a.files ~= #b.files then
      return #a.files > #b.files
    end
    return a.symbol < b.symbol
  end)

  local shared_basenames = {}
  for base, locs in pairs(basename_locations) do
    if #locs >= 2 and base ~= '__init__.py' and base ~= 'init.lua' and base ~= 'index.js' and base ~= 'index.ts' and base ~= 'mod.rs' then
      table.sort(locs)
      table.insert(shared_basenames, { basename = base, files = locs })
    end
  end
  table.sort(shared_basenames, function(a, b)
    return a.basename < b.basename
  end)

  -- Compute quantitative codebase metrics (token count is deterministic byte/4 estimate)
  local total_lines, total_bytes, dep_edges = 0, 0, 0
  local thin_wrappers = {}
  for _, card in ipairs(cards) do
    total_lines = total_lines + (tonumber(card.lines) or 0)
    total_bytes = total_bytes + (tonumber(card.bytes) or 0)
    dep_edges = dep_edges + #(card.deps or {})
    -- Heuristic for thin pass-through wrapper modules: small non-test file with
    -- >=1 local dep and very low code-to-dep ratio (candidate only; verify callers!)
    if not card.is_test and (card.lines or 0) <= 35 and #(card.deps or {}) >= 1 and #(card.symbols or {}) <= 2 and card.in_degree <= 1 then
      table.insert(thin_wrappers, { path = card.path, lines = card.lines, deps = card.deps })
    end
  end
  table.sort(thin_wrappers, function(a, b)
    return a.path < b.path
  end)

  -- Detect config-splittable experiment script families (high-similarity clusters
  -- whose filenames look like versioned/phase experiment variants)
  local config_splittable = {}
  for _, cl in ipairs(clusters) do
    if (cl.avg_similarity or 0) >= 0.65 and #cl.files >= 2 then
      table.insert(config_splittable, {
        cluster_id = cl.id,
        files = cl.files,
        representative = cl.representative,
        avg_similarity = cl.avg_similarity,
        shared_symbols = cl.shared_symbols,
      })
    end
  end

  local metrics = {
    source_files = #cards,
    total_lines = total_lines,
    total_bytes = total_bytes,
    code_tokens_est = math.ceil(total_bytes / 4),
    exact_tokenizer = false,
    cluster_count = #clusters,
    duplicate_symbol_count = #duplicate_symbols,
    dependency_edges = dep_edges,
    isolated_count = #isolated,
    thin_wrapper_count = #thin_wrappers,
  }

  -- Free raw shingle tables after clustering to keep memory lean
  for _, card in ipairs(cards) do
    card.shingles = nil
    card.minhash = nil
  end

  return {
    total_paths = #(paths or {}),
    total_code_files = #code_paths,
    analyzed_files = #cards,
    skipped_files = skipped,
    cache_hits = cache_hits,
    cache_misses = cache_misses,
    parsers = parser_counts,
    files = cards,
    by_path = by_path,
    hubs = hubs,
    standalone = standalone,
    isolated = isolated,
    clusters = clusters,
    cluster_by_path = cluster_by_path,
    duplicate_symbols = duplicate_symbols,
    shared_basenames = shared_basenames,
    thin_wrappers = thin_wrappers,
    config_splittable = config_splittable,
    metrics = metrics,
  }
end

------------------------------------------------------------------------------
-- Smart file priority scorer for LLM audit budget
------------------------------------------------------------------------------

--- Build a scoring function for `Ledger:_read_files` that prioritizes:
---   1. Core project manifests/README
---   2. Shared dependency hubs (higher in_degree first)
---   3. Cluster representatives (1 rep per near-duplicate script cluster)
---   4. Unique standalone scripts / entrypoints
---   5. Non-representative cluster members & tests (demoted so clones don't
---      exhaust the byte budget; their metadata is already in `<static_analysis>`)
---@param analysis table
---@param base_score fun(p:string):integer
---@return fun(p:string):integer
function M.audit_file_scorer(analysis, base_score)
  return function(p)
    local base = base_score(p)
    if base <= 0 then
      return 0
    end
    local card = analysis and analysis.by_path and analysis.by_path[p]
    if not card then
      -- Non-code files (README, pyproject.toml, configs, etc.) keep base score
      return base
    end
    if card.is_test then
      return math.min(base, 15)
    end
    local cl = analysis.cluster_by_path[p]
    if cl and not cl.is_representative then
      -- Near-duplicate member: demote below unique scripts and cluster reps
      -- so we inspect unique logic first instead of reading 10 copies of the same script
      return 12
    end
    -- Shared dependency hubs get highest code priority
    if card.in_degree > 0 then
      return 140 + math.min(card.in_degree * 10, 60)
    end
    -- Cluster representative (covers a whole family of similar scripts in 1 read)
    if cl and cl.is_representative then
      return 125 + math.min(cl.size * 3, 25)
    end
    -- Unique standalone script / entrypoint
    if card.is_entrypoint then
      return math.max(base, 95)
    end
    return math.max(base, 70)
  end
end

------------------------------------------------------------------------------
-- Compact prompt formatting (<static_analysis>) & local audit report
------------------------------------------------------------------------------

local function format_card_line(card, cluster_info)
  local tags = {}
  table.insert(tags, string.format('%dL', card.lines))
  if card.is_entrypoint then
    table.insert(tags, 'entry')
  end
  if card.in_degree > 0 then
    table.insert(tags, 'in:' .. card.in_degree)
  end
  if #card.deps > 0 then
    local shown = vim.list_slice(card.deps, 1, 4)
    local extra = #card.deps > 4 and ('+' .. (#card.deps - 4)) or ''
    table.insert(tags, 'deps:' .. table.concat(shown, ',') .. extra)
  end
  if cluster_info then
    table.insert(tags, string.format('cluster#%d%s', cluster_info.id, cluster_info.is_representative and '*' or ''))
  end

  local parts = { string.format('- `%s` [%s]', card.path, table.concat(tags, ', ')) }
  if #card.symbols > 0 then
    local syms = vim.list_slice(card.symbols, 1, 6)
    local extra = #card.symbols > 6 and (' +' .. (#card.symbols - 6)) or ''
    table.insert(parts, 'defs: ' .. table.concat(syms, ', ') .. extra)
  end
  if #card.cli_flags > 0 then
    table.insert(parts, 'flags: ' .. table.concat(vim.list_slice(card.cli_flags, 1, 5), ' '))
  end
  if card.summary then
    table.insert(parts, '— ' .. card.summary)
  end
  return table.concat(parts, ' | ')
end

local function format_parsers(parsers)
  local parts = {}
  local py_n = parsers and parsers.python_ast or 0
  local ts_n = parsers and parsers.treesitter or 0
  local fb_n = parsers and parsers.fallback or 0
  if py_n > 0 then
    table.insert(parts, 'python_ast: ' .. py_n)
  end
  if ts_n > 0 or py_n == 0 then
    table.insert(parts, 'treesitter: ' .. ts_n)
  end
  table.insert(parts, 'fallback: ' .. fb_n)
  return table.concat(parts, ', ')
end

--- Render the static analysis into a compact, bounded block for LLM prompts.
---@param analysis table
---@param max_bytes integer?
---@return string
function M.format_for_prompt(analysis, max_bytes)
  max_bytes = max_bytes or 36 * 1024
  local lines = {}
  local bytes = 0
  local function emit(line)
    if bytes + #line + 1 > max_bytes then
      return false
    end
    table.insert(lines, line)
    bytes = bytes + #line + 1
    return true
  end

  emit(string.format(
    'Static code analysis summary: %d code file(s) analyzed (%s), %d shared hub(s), %d standalone script(s) (%d isolated), %d similar-script cluster(s), %d cross-file duplicate symbol(s).',
    analysis.analyzed_files,
    format_parsers(analysis.parsers),
    #analysis.hubs,
    #analysis.standalone,
    #analysis.isolated,
    #analysis.clusters,
    #analysis.duplicate_symbols
  ))

  if #analysis.hubs > 0 then
    emit('')
    emit('Dependency hubs (shared modules imported by other local files):')
    for i = 1, math.min(#analysis.hubs, 30) do
      local h = analysis.hubs[i]
      local who = vim.list_slice(h.dependents, 1, 6)
      local extra = #h.dependents > 6 and (' (+' .. (#h.dependents - 6) .. ' more)') or ''
      if not emit(string.format('- `%s` (imported by %d: %s%s)', h.path, h.in_degree, table.concat(who, ', '), extra)) then
        break
      end
    end
    if #analysis.hubs > 30 then
      emit(string.format('- ... (+%d more hubs)', #analysis.hubs - 30))
    end
  end

  if #analysis.clusters > 0 then
    emit('')
    emit('Similar-script clusters (detected statically via normalized code shingles; * = representative read in full):')
    for i = 1, math.min(#analysis.clusters, 25) do
      local cl = analysis.clusters[i]
      local shown = vim.list_slice(cl.files, 1, 10)
      local extra = #cl.files > 10 and (' (+' .. (#cl.files - 10) .. ' more)') or ''
      local detail = string.format(
        '- Cluster #%d (%d files, ~%d%% structural similarity, rep: `%s`): %s%s',
        cl.id,
        #cl.files,
        math.floor(cl.avg_similarity * 100 + 0.5),
        cl.representative,
        table.concat(shown, ', '),
        extra
      )
      if #cl.shared_symbols > 0 then
        detail = detail .. ' | shared defs: ' .. table.concat(cl.shared_symbols, ', ')
      end
      if #cl.shared_deps > 0 then
        detail = detail .. ' | shared deps: ' .. table.concat(cl.shared_deps, ', ')
      end
      if not emit(detail) then
        break
      end
    end
    if #analysis.clusters > 25 then
      emit(string.format('- ... (+%d more clusters)', #analysis.clusters - 25))
    end
  end

  if #analysis.duplicate_symbols > 0 then
    emit('')
    emit('Duplicate symbol definitions across files (sorted by occurrence count; verify semantics before consolidating):')
    for i = 1, math.min(#analysis.duplicate_symbols, 20) do
      local d = analysis.duplicate_symbols[i]
      local locs = vim.list_slice(d.files, 1, 6)
      local extra = #d.files > 6 and (' (+' .. (#d.files - 6) .. ' more)') or ''
      if not emit(string.format('- `%s` (%d files): %s%s', d.symbol, #d.files, table.concat(locs, ', '), extra)) then
        break
      end
    end
    if #analysis.duplicate_symbols > 20 then
      emit(string.format('- ... (+%d more duplicate symbols)', #analysis.duplicate_symbols - 20))
    end
  end

  -- Complete per-file structural index (non-test first, then tests)
  emit('')
  emit('All code files index (* = cluster representative):')
  local ordered = {}
  for _, c in ipairs(analysis.files) do
    if not c.is_test then
      table.insert(ordered, c)
    end
  end
  for _, c in ipairs(analysis.files) do
    if c.is_test then
      table.insert(ordered, c)
    end
  end
  local omitted = 0
  for idx, c in ipairs(ordered) do
    if not emit(format_card_line(c, analysis.cluster_by_path[c.path])) then
      omitted = #ordered - idx + 1
      break
    end
  end
  if omitted > 0 then
    table.insert(lines, string.format('... (%d more files omitted from static index due to byte cap)', omitted))
  end

  return table.concat(lines, '\n')
end

--- Build deterministic Markdown sections for `/ledger audit --local` (0 LLM requests).
---@param analysis table
---@param scope_label string
---@return table<string,string> sections
function M.format_local_audit_sections(analysis, scope_label)
  local existing = {}
  local m = analysis.metrics or {}
  table.insert(existing, string.format(
    '- Analyzed **%d** code file(s) statically (%s): **%d** lines, ~**%d** estimated code tokens (heuristic `bytes/4`, not an exact model tokenizer), **%d** shared hub(s), **%d** standalone script(s) (%d isolated), **%d** similar-script cluster(s), **%d** dependency edge(s).',
    analysis.analyzed_files,
    format_parsers(analysis.parsers),
    m.total_lines or 0,
    m.code_tokens_est or 0,
    #analysis.hubs,
    #analysis.standalone,
    #analysis.isolated,
    #analysis.clusters,
    m.dependency_edges or 0
  ))
  if #analysis.hubs > 0 then
    table.insert(existing, string.format('- **Shared modules / dependency hubs** (%d, sorted by dependent count):', #analysis.hubs))
    for _, h in ipairs(analysis.hubs) do
      local syms = #h.symbols > 0 and (' (`' .. table.concat(h.symbols, '`, `') .. '`)') or ''
      local sum = h.summary and (' — ' .. h.summary) or ''
      table.insert(existing, string.format('  * `%s` (imported by %d)%s%s', h.path, h.in_degree, syms, sum))
    end
  end
  if #analysis.standalone > 0 then
    table.insert(existing, string.format('- **Standalone / runnable scripts** (%d, entrypoints & newest first):', #analysis.standalone))
    for _, s in ipairs(analysis.standalone) do
      local cl = analysis.cluster_by_path[s.path]
      local cl_tag = cl and string.format(' [cluster #%d%s]', cl.id, cl.is_representative and ', rep' or '') or ''
      local deps = #s.deps > 0 and (' -> uses ' .. table.concat(s.deps, ', ')) or ' (isolated)'
      local flags = #s.cli_flags > 0 and (' | flags: `' .. table.concat(s.cli_flags, ' ') .. '`') or ''
      local sum = s.summary and (' — ' .. s.summary) or ''
      table.insert(existing, string.format('  * `%s` (%dL%s)%s%s%s', s.path, s.lines, cl_tag, deps, flags, sum))
    end
  end

  local duplication = {}
  if #analysis.clusters > 0 then
    table.insert(duplication, string.format('- **Similar-script clusters** (%d, sorted by cluster size & similarity):', #analysis.clusters))
    for _, cl in ipairs(analysis.clusters) do
      local line = string.format(
        '  * **Cluster #%d** (%d files, ~%d%% similar, representative: `%s`): `%s`',
        cl.id,
        #cl.files,
        math.floor(cl.avg_similarity * 100 + 0.5),
        cl.representative,
        table.concat(cl.files, '`, `')
      )
      if #cl.shared_symbols > 0 then
        line = line .. ' — shared defs: `' .. table.concat(cl.shared_symbols, '`, `') .. '`'
      end
      table.insert(duplication, line)
    end
  end
  if #analysis.duplicate_symbols > 0 then
    table.insert(duplication, string.format('- **Same symbol defined in multiple files** (%d, sorted by occurrence count; verify semantics before consolidating):', #analysis.duplicate_symbols))
    for _, d in ipairs(analysis.duplicate_symbols) do
      table.insert(duplication, string.format('  * `%s` (%d files): `%s`', d.symbol, #d.files, table.concat(d.files, '`, `')))
    end
  end
  if #duplication == 0 then
    table.insert(duplication, '- No high-similarity script clusters or duplicate symbol definitions detected statically.')
  end

  local consistency = {}
  if #(analysis.thin_wrappers or {}) > 0 then
    table.insert(consistency, string.format(
      '- **%d thin wrapper candidate(s)** (`candidate_only` — static analysis cannot prove unused/dead status when dynamic callers or historical experiments exist):',
      #analysis.thin_wrappers
    ))
    for _, tw in ipairs(analysis.thin_wrappers) do
      table.insert(consistency, string.format('  * `%s` (%dL -> %s)', tw.path, tw.lines or 0, table.concat(tw.deps or {}, ', ')))
    end
  end
  if #analysis.isolated > 0 then
    table.insert(consistency, string.format(
      '- **%d isolated script(s)** (`candidate_only` — neither import nor are imported statically; verify dynamic/CLI/experiment callers before treating as unused):',
      #analysis.isolated
    ))
    for _, iso in ipairs(analysis.isolated) do
      table.insert(consistency, string.format('  * `%s` (%dL)', iso.path, iso.lines))
    end
  elseif #consistency == 0 then
    table.insert(consistency, '- All non-test modules participate in the local dependency graph.')
  end

  local recs = {}
  if #analysis.clusters > 0 then
    table.insert(recs, string.format('- Inspect the %d similar-script cluster(s) above and consider consolidating near-duplicates behind CLI flags or shared helpers.', #analysis.clusters))
  end
  table.insert(recs, '- Run `/ledger audit` (1 LLM request) when you want semantic descriptions and `capabilities.md` entries built on top of this static analysis.')
  table.insert(recs, '- Run `/ledger consolidate` to draft a read-only refactoring plan before editing any code.')

  return {
    ['Scope'] = string.format(
      'Local static audit of `%s` on %s (%d code files analyzed of %d total; 0 LLM requests; %s). Read-only: no source files were modified.',
      scope_label,
      os.date('%Y-%m-%d %H:%M'),
      analysis.analyzed_files,
      analysis.total_paths,
      format_parsers(analysis.parsers)
    ),
    ['Existing functionality'] = table.concat(existing, '\n'),
    ['Duplication and reusability'] = table.concat(duplication, '\n'),
    ['Consistency'] = table.concat(consistency, '\n'),
    ['Recommendations'] = table.concat(recs, '\n'),
  }
end

--- Build structured consolidation candidates (`CON-NNN`) from deterministic
--- static analysis, optional Capability Catalog, and optional Experiment Log.
--- Strictly tags every candidate with `provenance = 'static_analysis'` (never
--- confusing static hints with verified execution facts).
---@param analysis table
---@param opts {capabilities:table[]?, experiments:table?}?
---@return table[] candidates
function M.build_candidates(analysis, opts)
  opts = opts or {}
  local out = {}
  local next_n = 0
  local function next_id()
    next_n = next_n + 1
    return string.format('CON-%03d', next_n)
  end

  -- Map file paths referenced in experiments (to flag affected experiments!)
  local file_to_exps = {}
  if opts.experiments and opts.experiments.list then
    for _, e in ipairs(opts.experiments:list({ include_archived = true })) do
      local cmd = tostring(e.command or '')
      for _, f in ipairs(analysis.files or {}) do
        local base = vim.fs.basename(f.path)
        if cmd:find(f.path, 1, true) or (base and #base >= 6 and cmd:find(base, 1, true)) then
          file_to_exps[f.path] = file_to_exps[f.path] or {}
          table.insert(file_to_exps[f.path], 'EXP-#' .. tostring(e.id))
        end
      end
    end
  end

  local function affected_for(targets)
    local res, seen = {}, {}
    for _, t in ipairs(targets) do
      for _, eid in ipairs(file_to_exps[t] or {}) do
        if not seen[eid] then
          seen[eid] = true
          table.insert(res, eid)
        end
      end
    end
    return res
  end

  local function target_fp_for(targets)
    local sorted = vim.deepcopy(targets or {})
    table.sort(sorted)
    local parts = {}
    for _, p in ipairs(sorted) do
      local card = analysis.by_path and analysis.by_path[p]
      if card then
        table.insert(parts, string.format('%s:%d:%d:%d:%s', p, card.lines or 0, card.bytes or 0, card.mtime or 0, table.concat(card.symbols or {}, ',')))
      else
        table.insert(parts, p .. ':MISSING')
      end
    end
    return vim.fn.sha256(table.concat(parts, '\n'))
  end

  -- 1. Similar-script / duplicated pipeline clusters
  for _, cl in ipairs(analysis.clusters or {}) do
    local total_lines, rep_lines, total_bytes, rep_bytes = 0, 0, 0, 0
    for _, p in ipairs(cl.files) do
      local card = analysis.by_path and analysis.by_path[p]
      if card then
        total_lines = total_lines + (card.lines or 0)
        total_bytes = total_bytes + (card.bytes or 0)
        if p == cl.representative then
          rep_lines = card.lines or 0
          rep_bytes = card.bytes or 0
        end
      end
    end
    local est_saved_lines = math.max(0, math.floor((total_lines - rep_lines) * (cl.avg_similarity or 0.5)))
    local est_saved_tokens = math.max(0, math.floor(((total_bytes - rep_bytes) * (cl.avg_similarity or 0.5)) / 4))
    local aff = affected_for(cl.files)
    table.insert(out, {
      id = next_id(),
      kind = 'code_consolidation',
      targets = vim.deepcopy(cl.files),
      representative = cl.representative,
      reason = string.format(
        'Duplicated logic across %d files (~%d%% Jaccard similarity%s)',
        #cl.files,
        math.floor((cl.avg_similarity or 0) * 100 + 0.5),
        #(cl.shared_symbols or {}) > 0 and ('; shared defs: ' .. table.concat(cl.shared_symbols, ', ')) or ''
      ),
      preserve = {
        'Existing CLI flags and entrypoints',
        'Public function signatures and return formats',
        'Numerical outputs, metrics, and experiment reproducibility',
      },
      risk = #aff > 0 and 'high' or ((cl.avg_similarity or 0) >= 0.75 and 'low' or 'medium'),
      strategy = 'refactor',
      provenance = 'static_analysis',
      evidence = {
        string.format('static cluster #%d: avg_similarity=%.2f, files=%d', cl.id, cl.avg_similarity or 0, #cl.files),
      },
      affected_experiments = aff,
      verification_requirements = {
        'Freeze baseline tests/outputs before refactoring',
        'Verify identical behavior across all merged targets',
      },
      estimated_reduction = {
        files = math.max(0, #cl.files - 1),
        lines = est_saved_lines,
        code_tokens_est = est_saved_tokens,
        exact_tokenizer = false,
      },
      target_fingerprint = target_fp_for(cl.files),
      status = 'proposed',
    })
  end

  -- 2. Capability Catalog potential reimplementations
  if type(opts.capabilities) == 'table' and #opts.capabilities > 0 then
    local cap_files = {}
    local cap_by_sym = {}
    for _, cap in ipairs(opts.capabilities) do
      local cap_label = cap.id or cap.name or cap.title or 'capability'
      for _, f in ipairs(cap.files or {}) do
        cap_files[f] = cap_label
      end
      if type(cap.implementation) == 'string' then
        for ticked in cap.implementation:gmatch('`([^`]+)`') do
          local p = vim.trim(ticked):gsub('^%./', ''):gsub(':%d+.*$', '')
          if p ~= '' then cap_files[p] = cap_label end
        end
      end
      for _, s in ipairs(cap.symbols or {}) do
        if type(s) == 'string' and #s >= 5 then
          cap_by_sym[s] = cap
        end
      end
      if type(cap.entry_point) == 'string' then
        local cleaned = cap.entry_point:gsub('`', '')
        for sym in cleaned:gmatch('([%a_][%w_]*)%s*%(') do
          if #sym >= 5 then cap_by_sym[sym] = cap end
        end
      end
    end
    for _, d in ipairs(analysis.duplicate_symbols or {}) do
      local cap = cap_by_sym[d.symbol]
      if cap then
        local extras = {}
        for _, f in ipairs(d.files) do
          if not cap_files[f] then
            table.insert(extras, f)
          end
        end
        if #extras > 0 then
          table.insert(out, {
            id = next_id(),
            kind = 'code_consolidation',
            targets = extras,
            reason = string.format('Potential reimplementation of cataloged capability `%s` (symbol `%s` also defined outside catalog files)', tostring(cap.id or cap.name), d.symbol),
            preserve = { 'Behavior of cataloged capability `' .. tostring(cap.id or cap.name) .. '`' },
            risk = 'medium',
            strategy = 'refactor',
            provenance = 'static_analysis',
            evidence = { string.format('symbol `%s` found in %d files', d.symbol, #d.files) },
            affected_experiments = affected_for(extras),
            verification_requirements = { 'Confirm semantic equivalence before delegating to cataloged capability' },
            estimated_reduction = nil,
            target_fingerprint = target_fp_for(extras),
            status = 'proposed',
          })
        end
      end
    end
  end

  -- 3. Thin pass-through wrappers (candidate only)
  for _, tw in ipairs(analysis.thin_wrappers or {}) do
    table.insert(out, {
      id = next_id(),
      kind = 'code_consolidation',
      targets = { tw.path },
      reason = string.format('Thin wrapper candidate (%d lines, delegates to %s)', tw.lines or 0, table.concat(tw.deps or {}, ', ')),
      preserve = { 'External callers / dynamic imports (verify before removing)' },
      risk = 'medium',
      strategy = 'refactor',
      provenance = 'static_analysis',
      evidence = { string.format('static check: %d lines, in_degree<=1', tw.lines or 0) },
      affected_experiments = affected_for({ tw.path }),
      verification_requirements = { 'Search dynamic references & historical experiment commands before removing' },
      estimated_reduction = { files = 1, lines = tw.lines or 0, code_tokens_est = nil, exact_tokenizer = false },
      target_fingerprint = target_fp_for({ tw.path }),
      status = 'proposed',
    })
  end

  -- 4. High-recurrence non-generic duplicate symbol helpers (requires semantic review)
  local GENERIC_METHOD_NAMES = {
    add = true, get = true, set = true, open = true, close = true, list = true,
    new = true, init = true, parse = true, cfg = true, path = true, enabled = true,
    finish = true, status = true, reset = true, read = true, write = true, save = true,
    load = true, run = true, start = true, stop = true, clear = true, update = true,
    format = true, render = true, build = true, check = true, setup = true, apply = true,
    count = true, merge = true, split = true, clean = true, match = true, find = true,
    filter = true, score = true, search = true, select = true, validate = true,
    record = true, log = true, emit = true, ['on'] = true, ['off'] = true,
    info = true, text = true, lines = true, items = true, summary = true,
    state = true, refresh = true, resolve = true, normalize = true, remove = true,
    delete = true, create = true, destroy = true, handle = true, execute = true,
    describe = true, show = true, hide = true, toggle = true, copy = true,
  }
  local dup_sym_added = 0
  for _, d in ipairs(analysis.duplicate_symbols or {}) do
    if dup_sym_added >= 12 then break end
    local sym_low = tostring(d.symbol or ''):lower()
    if #sym_low >= 5 and not GENERIC_METHOD_NAMES[sym_low] and #(d.files or {}) >= 3 then
      dup_sym_added = dup_sym_added + 1
      local aff = affected_for(d.files)
      -- Conservative heuristic: ~15 lines / ~120 tokens per duplicated helper copy beyond 1 shared implementation
      local copies = #d.files - 1
      table.insert(out, {
        id = next_id(),
        kind = 'duplicate_symbol_candidate',
        symbol = d.symbol,
        targets = vim.deepcopy(d.files),
        reason = string.format(
          'Helper symbol `%s` defined in %d files (requires semantic verification via `/ledger audit --deep` to confirm equivalence before extracting)',
          d.symbol,
          #d.files
        ),
        preserve = {
          'Caller-specific edge cases and error handling for `' .. d.symbol .. '`',
          'Existing module public interfaces',
        },
        risk = #aff > 0 and 'high' or 'low',
        strategy = 'refactor',
        provenance = 'static_analysis',
        needs_semantic_review = true,
        evidence = {
          string.format('static symbol scan: `%s` appears in %d non-test files', d.symbol, #d.files),
        },
        affected_experiments = aff,
        verification_requirements = {
          'Inspect all definitions semantically to verify identical contract',
          'Run frozen unit/regression tests covering all callers',
        },
        estimated_reduction = {
          files = 0,
          lines = copies * 12,
          code_tokens_est = copies * 100,
          exact_tokenizer = false,
          note = 'rough_static_estimate_pending_semantic_review',
        },
        target_fingerprint = target_fp_for(d.files),
        status = 'proposed',
      })
    end
  end

  return out
end

--- Extract function definitions (name, start_line, end_line, normalized tokens)
--- for function-level structural similarity comparison across files — capable of
--- finding equivalent logic even when function names or variable names differ.
---@param path string
---@param content string
---@param lang string
---@return table[] funcs
local function extract_functions_for_similarity(path, content, lang)
  local funcs = {}
  local lines = vim.split(tostring(content or ''), '\n', { plain = true })
  if lang == 'lua' then
    local i = 1
    while i <= #lines do
      local line = lines[i]
      local name = line:match('^local%s+function%s+([%a_][%w_]*)%s*%(')
        or line:match('^function%s+([%a_][%w_%.%:]+)%s*%(')
      if name then
        local start_l = i
        local end_l = i
        -- Top-level function ends at column-0 `end`
        if not line:match('%f[%a]end%f[%A]%s*$') then
          for j = i + 1, math.min(#lines, i + 120) do
            if lines[j]:match('^end%f[%A]') then
              end_l = j
              break
            end
          end
        end
        if end_l > start_l and (end_l - start_l + 1) >= 4 then
          local body_lines = {}
          for k = start_l + 1, end_l - 1 do
            table.insert(body_lines, lines[k])
          end
          local body = table.concat(body_lines, '\n')
          local toks = tokenize_fallback(body, 'lua')
          -- Normalize local identifiers to <ID> (keep keywords & punctuation/operators)
          local LUA_KW = {
            ['and'] = true, ['break'] = true, ['do'] = true, ['else'] = true, ['elseif'] = true,
            ['end'] = true, ['false'] = true, ['for'] = true, ['function'] = true, ['if'] = true,
            ['in'] = true, ['local'] = true, ['nil'] = true, ['not'] = true, ['or'] = true,
            ['repeat'] = true, ['return'] = true, ['then'] = true, ['true'] = true, ['until'] = true,
            ['while'] = true, pairs = true, ipairs = true, pcall = true, type = true, tostring = true,
            tonumber = true, table = true, string = true, math = true, vim = true, uv = true, fn = true,
          }
          local norm = {}
          for _, tk in ipairs(toks) do
            if tk:match('^[%a_][%w_]*$') and not LUA_KW[tk] then
              table.insert(norm, '<ID>')
            else
              table.insert(norm, tk)
            end
          end
          if #norm >= 12 then
            local sh, sh_n = build_shingles(norm)
            table.insert(funcs, {
              path = path,
              name = name,
              lang = 'lua',
              start_line = start_l,
              end_line = end_l,
              lines = end_l - start_l + 1,
              bytes = #body,
              norm_hash = vim.fn.sha256(table.concat(norm, ' ')),
              shingles = sh,
              shingle_count = sh_n,
              raw_tokens = toks,
            })
          end
          i = end_l + 1
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    end
  elseif lang == 'python' then
    local i = 1
    while i <= #lines do
      local indent, name = lines[i]:match('^(%s*)def%s+([%a_][%w_]*)%s*%(')
      if name then
        local base_ind = #indent
        local start_l, end_l = i, i
        for j = i + 1, math.min(#lines, i + 120) do
          local l = lines[j]
          if vim.trim(l) ~= '' then
            local ind = #(l:match('^(%s*)') or '')
            if ind <= base_ind then
              break
            end
            end_l = j
          end
        end
        if end_l > start_l and (end_l - start_l + 1) >= 4 then
          local body_lines = {}
          for k = start_l + 1, end_l do
            table.insert(body_lines, lines[k])
          end
          local body = table.concat(body_lines, '\n')
          local toks = tokenize_fallback(body, 'python')
          local PY_KW = {
            ['and'] = true, ['as'] = true, ['assert'] = true, ['break'] = true, ['class'] = true,
            ['continue'] = true, ['def'] = true, ['elif'] = true, ['else'] = true, ['except'] = true,
            ['False'] = true, ['finally'] = true, ['for'] = true, ['from'] = true, ['if'] = true,
            ['import'] = true, ['in'] = true, ['is'] = true, ['lambda'] = true, ['None'] = true,
            ['not'] = true, ['or'] = true, ['pass'] = true, ['raise'] = true, ['return'] = true,
            ['True'] = true, ['try'] = true, ['while'] = true, ['with'] = true, ['yield'] = true,
          }
          local norm = {}
          for _, tk in ipairs(toks) do
            if tk:match('^[%a_][%w_]*$') and not PY_KW[tk] then
              table.insert(norm, '<ID>')
            else
              table.insert(norm, tk)
            end
          end
          if #norm >= 12 then
            local sh, sh_n = build_shingles(norm)
            table.insert(funcs, {
              path = path,
              name = name,
              lang = 'python',
              start_line = start_l,
              end_line = end_l,
              lines = end_l - start_l + 1,
              bytes = #body,
              norm_hash = vim.fn.sha256(table.concat(norm, ' ')),
              shingles = sh,
              shingle_count = sh_n,
              raw_tokens = toks,
            })
          end
          i = end_l + 1
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    end
  end
  return funcs
end

--- Discover function-level duplicates & structurally similar functions across
--- files (including DIFFERENTLY NAMED functions with equivalent normalized AST/token
--- structure). Strictly read-only, 0 LLM requests.
---@param ws Coagent.Workspace
---@param paths string[]
---@param opts {threshold:number?, min_lines:integer?, limit:integer?}?
---@return table[] groups
function M.find_similar_functions(ws, paths, opts)
  opts = opts or {}
  local threshold = tonumber(opts.threshold) or 0.72
  local min_lines = tonumber(opts.min_lines) or 5
  local limit = tonumber(opts.limit) or 30
  local all_funcs = {}

  for _, p in ipairs(paths or {}) do
    local lang = M.lang_for_path(p)
    if (lang == 'lua' or lang == 'python') and not M.is_test_path(p) then
      local info = ws:check(p)
      if info and info.inside and not info.protected and info.exists and not info.is_dir then
        local body = util.read_file(info.real or info.abs)
        if body and #body <= 256 * 1024 then
          for _, fn in ipairs(extract_functions_for_similarity(p, body, lang)) do
            if fn.lines >= min_lines then
              table.insert(all_funcs, fn)
            end
          end
        end
      end
    end
  end

  local n = #all_funcs
  if n < 2 then
    return {}
  end

  local parent = {}
  for i = 1, n do parent[i] = i end
  local function find(x)
    while parent[x] ~= x do parent[x] = parent[parent[x]]; x = parent[x] end
    return x
  end
  local function unite(a, b)
    local ra, rb = find(a), find(b)
    if ra ~= rb then parent[rb] = ra end
  end

  local edge_sims = {}
  for i = 1, n - 1 do
    local a = all_funcs[i]
    for j = i + 1, n do
      local b = all_funcs[j]
      if a.lang == b.lang and a.path ~= b.path then
        local sim = nil
        if a.norm_hash == b.norm_hash then
          sim = 1.0
        else
          local min_s = math.min(a.shingle_count, b.shingle_count)
          local max_s = math.max(a.shingle_count, b.shingle_count)
          if max_s > 0 and (min_s / max_s) >= threshold then
            local j_sim = exact_jaccard(a, b)
            if j_sim >= threshold then
              sim = j_sim
            end
          end
        end
        if sim then
          unite(i, j)
          table.insert(edge_sims, { i = i, j = j, sim = sim })
        end
      end
    end
  end

  local groups_map = {}
  local sims_map = {}
  for i = 1, n do
    local r = find(i)
    groups_map[r] = groups_map[r] or {}
    table.insert(groups_map[r], all_funcs[i])
  end
  for _, e in ipairs(edge_sims) do
    local r = find(e.i)
    sims_map[r] = sims_map[r] or {}
    table.insert(sims_map[r], e.sim)
  end

  local groups = {}
  for r, members in pairs(groups_map) do
    if #members >= 2 then
      local files_seen, names_seen = {}, {}
      local total_lines, total_bytes, rep_lines, rep_bytes = 0, 0, members[1].lines, members[1].bytes
      for _, m in ipairs(members) do
        files_seen[m.path] = true
        names_seen[m.name] = true
        total_lines = total_lines + m.lines
        total_bytes = total_bytes + m.bytes
      end
      local file_count = #vim.tbl_keys(files_seen)
      if file_count >= 2 then
        local sims = sims_map[r] or { 1.0 }
        local ssum = 0
        for _, v in ipairs(sims) do ssum = ssum + v end
        local avg_sim = math.floor((ssum / #sims) * 100 + 0.5) / 100
        table.sort(members, function(x, y)
          if x.path ~= y.path then return x.path < y.path end
          return x.start_line < y.start_line
        end)
        local clean_members = {}
        for _, m in ipairs(members) do
          table.insert(clean_members, {
            path = m.path,
            name = m.name,
            start_line = m.start_line,
            end_line = m.end_line,
            lines = m.lines,
            bytes = m.bytes,
          })
        end
        table.insert(groups, {
          members = clean_members,
          file_count = file_count,
          different_names = #vim.tbl_keys(names_seen) > 1,
          names = vim.tbl_keys(names_seen),
          avg_similarity = avg_sim,
          est_saved_lines = math.max(0, total_lines - rep_lines),
          est_saved_tokens = math.max(0, math.floor((total_bytes - rep_bytes) / 4)),
        })
      end
    end
  end

  table.sort(groups, function(a, b)
    if a.est_saved_lines ~= b.est_saved_lines then
      return a.est_saved_lines > b.est_saved_lines
    end
    return a.avg_similarity > b.avg_similarity
  end)
  if #groups > limit then
    groups = vim.list_slice(groups, 1, limit)
  end
  return groups
end

--- Compute deterministic quantitative metrics snapshot for a workspace/scope.
---@param ws Coagent.Workspace
---@param paths string[]
---@param opts table?
---@return table metrics, table analysis
function M.measure_workspace(ws, paths, opts)
  local analysis = M.analyze_repo(ws, paths, opts)
  return analysis.metrics, analysis
end

return M
