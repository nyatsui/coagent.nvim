# coagent.nvim

[![test](https://github.com/nyatsui/coagent.nvim/actions/workflows/test.yml/badge.svg)](https://github.com/nyatsui/coagent.nvim/actions/workflows/test.yml)

[English](README.md) | 日本語

**Co**pilot + **agent**: ターミナル Neovim で動く **自律コーディング＆研究開発オーケストレーションエージェント**。**GitHub Copilot**（CopilotChat.nvim 経由）をベースに、公式の **Codex** / **Antigravity** 実行 Runtime も差し替え可能に統合しています。
タスクを渡すと、コードを調査し、編集し、テスト/ビルド/Lint を実行し、失敗を解析して再修正し、
決定論的な検証結果まで報告します。VS Code の Copilot Chat Agent モードや Claude Code に近い体験に加え、
長期研究台帳・独立反復レビュー・Task Graph を Neovim 内で実現します。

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

## 全体構成（ひと目でわかる coagent）

`coagent.nvim` は **2 層アーキテクチャ** を採用しています。計画・検証・独立レビュー・台帳・実験管理・安全制御を担う **外側オーケストレーション層** と、実際のコード編集・推論を担う **内側 Execution Runtime** を分離しているため、**GitHub Copilot 単体**でもそのまま動き、必要に応じて **Copilot / Codex / Antigravity** を役割ごとに使い分けられます（`:CoagentModel`）。

```mermaid
flowchart TB
    subgraph UI["Neovim ターミナル UI"]
        Panel["パネル & タイムライン (:Coagent)"]
        Settings["一画面設定トグル (:CoagentSettings / /settings)"]
        Picker["統合モデル選択 (:CoagentModel / /model)"]
        ReviewUI["Diff / Hunk レビュー & 変更一覧 (gd / r / gc)"]
    end

    subgraph Outer["外側オーケストレーション層 (coagent.nvim — Runtime 非依存)"]
        direction LR
        Pre["実行前計画<br/>Prompt Director · Task Director<br/>Task Graph + Git Worktree 並列"]
        Verify["検証 & レビュー<br/>Evidence Loop<br/>Final Check (Gate / Critic / Critic Loop)<br/>Supervisor"]
        Memory["知識 & 実験管理<br/>Project / Research Ledger (/ledger)<br/>実験ログ (/exp)<br/>Agent Skills · 継続的整理"]
        Safety["安全 & ガバナンス<br/>承認モード & OS サンドボックス<br/>予算管理 · プロジェクトポリシー<br/>L3 一時 Overlay (/config load)"]
    end

    subgraph Inner["内側 Execution 層 (公式 Runtime 差し替え可能)"]
        direction LR
        Native["Native Runtime (GitHub Copilot)<br/>独自ハーネス全体:<br/>Lead/Worker · Advisor · Explorers<br/>Model Routing · Harness Profile"]
        Codex["Codex Runtime<br/>公式 codex app-server<br/>(JSON-RPC 2.0)"]
        Agy["Antigravity Runtime<br/>公式 agy acp / stream-json<br/>(--sandbox)"]
    end

    UI --> Pre
    Pre --> Inner
    Inner --> Verify
    Pre <--> Memory
    Verify <--> Memory
    Safety -. "制約を適用" .-> Pre
    Safety -. "制約を適用" .-> Inner
    Safety -. "制約を適用" .-> Verify
```

### やりたいこと別クイックガイド

| やりたいこと | 最初に使うコマンド | 概要 |
|---|---|---|
| まずタスクを依頼する | `:Coagent` / `<leader>aa` | パネルを開き `@file`・`#selection`・`#gitdiff` 付きで依頼 |
| 各機能の ON/OFF を一画面で確認・切替 | `:CoagentSettings` / `/settings` | Prompt Director・Final Check・Supervisor・Research・Task Graph・Evidence Loop 等を一括トグル |
| 役割ごとに Runtime とモデルを選ぶ | `:CoagentModel [role]` / `/model` | Copilot / Codex / Antigravity をまたいで `(runtime, model)` を選択 |
| 編集前に計画だけ確認する | `/plan <タスク>` | 読み取り専用で調査し、計画を承認してから実行 |
| 独立レビュー＆修正を自動で回す | `/finalcheck critic_loop` | Review Ledger と隔離検証で承認されるまで反復修正 |
| 実験条件をプロジェクト JSON で切替 | `/config load <path.json>` | `settings_file` を汚さずに一時設定 Overlay（L3）を適用 |
| 機械学習・研究を長期管理する | `/research init`, `/research on`, `/exp` | 研究台帳（Evidence Ledger）・実験ログ・学習見守り・反復ループ |
| 複雑な作業を依存関係・並列で進める | `/graph on`, `:CoagentGraph` | Task Director による DAG 分解＋Git worktree 並列実行 |
| コードベースの知識・重複を整理する | `/ledger init`, `/ledger audit` | セッション横断の台帳・機能カタログ・検証付きリファクタリング |

## 特長

- **認証・通信は CopilotChat.nvim をそのまま利用** — Copilot CLI / ACP / 別途の API キー / 独自 OAuth は一切不要
- **複数ステップの自律ループ** — 調査 → 編集 → 検証 → 再修正を、完了・上限・停止まで繰り返す
  （既存 CopilotChat の自動継続は 1 回のみ。`tests/upstream/existing_loop_spec.lua` で確認済み）
- **明示的な状態機械** — `IDLE / THINKING / STREAMING / EXECUTING_TOOL / WAITING_APPROVAL / WAITING_EXTERNAL / PAUSED / COMPLETED / FAILED / CANCELLED`
- **「モデルが完了と言った」と「検証で成功した」を区別** — 最後の編集以降に成功したチェックがあるかで `Verified / Not verified / Last check failed` を表示
- **安全な実行** — 承認モード、ワークスペース外・シンボリックリンク脱出・`.git`・保護ファイルの防御、危険コマンド検出、OS サンドボックス（macOS `sandbox-exec` / Linux `bwrap`）。
  オプトインの **judge モード**では、別のモデルがコマンドを確認なしで実行してよいか判定します（固定ルールが先。サンドボックスなしなので GPU ジョブも動く）
- **ユーザーの変更を壊さない** — 未保存バッファとの競合検出、承認待ち中のディスク変更検出、作業開始前の状態を基準にしたロールバック
- **リッチな TUI** — タイムライン、折りたたみ、ストリーミング描画（ちらつき防止の差分更新）、hunk 単位レビュー、side-by-side diff、コマンド出力パネル、変更一覧
- **ターミナル適応** — 80×24 で動作、tmux、256 色/true color、Unicode/ASCII/Nerd Font アイコン、split/float 切替、リサイズ追従
- **計画を先に確認** — `/plan タスク` で読み取り専用の調査だけを行い、計画（手順・変更するファイル・検証方法・リスク）を
  提示。承認・修正・破棄を選ぶまで何も変更しない。承認すると同じ会話のまま実行（キャッシュに優しい）。
  `plan.default = true` ですべてのタスクを計画から始める
- **プロンプトテンプレート** — `/explain` `/codereview` `/fix` `/tests` `/commit` など（CopilotChat の定型プロンプト相当）と設定での独自定義。説明・レビューはそのタスクだけ読み取り専用
- **Agent Skills** — コミュニティの `SKILL.md` スキル（Claude Code / VS Code Copilot と同じ形式）を自分のフォルダと
  リポジトリの `.github/skills/`・`.claude/skills/`・`.agents/skills/` から読み込む。常に送るのは名前と説明だけで、
  本文は必要になったときにモデルが読み込む（キャッシュに優しい）。リポジトリのスキルは `AGENTS.md` と同じく信頼しない
- **実験ログ（ML 向け）** — 学習・評価の実行を、入口のファイル名に関係なく（エージェントが `experiment = true` を付ける。
  台帳の「How to run」のコマンドや `torchrun`・`accelerate launch`・`python -m pkg.train` などのランチャーも認識）、
  コマンド・git HEAD と差分のハッシュ・実行時間・終了コード・出力から読み取ったメトリクス（`val_acc=0.91`、JSON 行、
  メトリクスの CSV/JSON ファイル）と一緒にローカルへ記録。長い実行は放っておけて、モデルが見守ります: エージェントが
  バックグラウンドで起動し、`wait_process` はモデルへのリクエストなしで待って、チェックポイント（新しいメトリクスが
  出ていれば 20 分ごと。NaN・発散・OOM・traceback・出力の停滞はすぐ）でだけ、メトリクスの推移と同じエポックでの
  過去のベストとの比較を返します。続けるか止めるかはエージェントが判断（固定の時間制限なし）。`/exp` で前回・ベストとの差分つきの表、
  `/exp compare` で Web チャットに貼る Markdown の比較をコピー。エージェントは `experiments` ツールで読める。
  リクエストは使わない
- **プロジェクト台帳 & Repository Intelligence（`/ledger`）** — プロジェクトごとの Markdown 記録（`overview`, `goals`, `status`, `methods`, `capabilities`, `audit`, `decisions`, `findings`, `subtasks`）をセッション横断で保持します。`/ledger init [--audit]` に加え、ソースコードを変更しない読み取り専用の `/ledger audit [path]`（`audit.md` と目的検索できる機能カタログ `capabilities.md` を作成）、外部 Embedding 不要で日英の自然言語検索ができる `/ledger search <query>`、計画提示・承認ルール遵守の `/ledger consolidate [path]`、git / 非 git の両方で動くローカル整合性チェック `/ledger check [path]` を提供します。ユーザー編集箇所は差分確認（`/ledger review`）なしに上書きされず、`/ledger undo` で戻せます
- **カスタマイズ可能なハーネスプロファイル（`/harness`）** — `harness.profile = 'standard' | 'compact' | 'minimal'`（既定 `'standard'`）に加え、`harness.features` と `/harness +<feature> | -<feature>` で機能ブロック単位（`prompt_style`, `fs`, `lsp`, `background`, `experiments`, `todo`, `delegate`, `ledger`, `recall`, `skills`, `meter`）の ON/OFF が可能です。`compact` は diff / hunk レビュー付きのファイル編集（`fs`）・シェル・台帳を残しつつ LSP やバックグラウンド監視・`todo`・`delegate` を省いて毎リクエストのトークン消費を抑え、`minimal`（Microsoft FreeHand 着想）は約 160 語プロンプト＋シェル中心構成にします。`readonly` / `plan` モードでは `run_command` を一切露出せず安全な読み取り専用ツール集合へフォールバックします
- **コンテキスト自己管理（`context.management`）** — オプトインの `'agent'` / `'hybrid'` モード（既定 `'auto'`）で `context` ツール（`inspect` / `drop_outputs` / `replace` / `compact` / `restore`）を提供。不変のセッション履歴（`session.messages`）と送信対象（Active Context）を分離し、システムプロンプト・元のタスク指示・進行中ツール呼び出し群・ツールペア整合性・復元時予算を原子的に検証し、不正操作はロールバックします
- **繰り返し実行（`/loop`）** — プロンプトやスラッシュコマンドを繰り返し実行します。間隔を指定する（`/loop 30m 学習ログを
  確認して`）か、間隔なしでエージェントが次の実行時期を決めて（`loop_control`）目的を達するまで続けます。エージェントが
  空いているときだけ、最大 `loop.max_iterations` 回、トークン予算の範囲で動きます
- **Neovim の中から設定を変更（`/config`, `/update-config`）** — `/config set limits.max_task_tokens 300000`、または普通の
  言葉で `/update-config 1タスクのトークン上限を30万にして`。モデルが変更案を出し、変更前 → 変更後を見て適用か取り消しを
  選びます。`setup()` の設定の上に重ねる 1 つの JSON ファイルに保存し、すぐ反映します
- **サブタスクを別のチャットに任せる** — `/delegate analyze|implement|fix|review` が、手で操作する Web チャット向けの自己完結した
  バンドル（台帳、ソース全文、環境、git diff、コマンド出力の全文、添付、出力形式。`bundle.md` は添付用の 1 ファイル版）を git に無視される
  `.coagent/delegate/<id>/`（または `~/coagent/`）に書き出し、`/receive` がダウンロードしたファイルを
  対応付けて（改名・ベースのずれに対応）通常のレビューを通して適用します。エージェントも（必ず承認付きで）任せられ、`WAITING_EXTERNAL`
  で待ちます。coagent が別のチャットを自動操作することはありません
- **自分のターミナルで実行（`:CoagentTerminal attach`）** — 自分で用意した Neovim の `:terminal`（GPU サーバーへ ssh、conda / venv を有効化、
  このマシンと共有しているプロジェクトディレクトリへ cd 済み）でエージェントのコマンドを実行します。その環境そのままで動き、
  実行の様子をその場で見られます。長い実行は `.coagent/logs/` に書くバックグラウンドジョブになり、coagent が手元で読むので
  見守り・`/exp`・出力パネルもそのまま使えます。承認ルールは同じで、ホストやパスの設定は不要です
- **`#url` / `#clipboard`** — 入力した URL のページ本文やクリップボードを添付
- **画像** — `#image:shot.png`、`@shot.png`、`#image`（クリップボード）、入力欄の `<M-v>` でスクリーンショットや図を
  メッセージと一緒に送信（画像に対応したモデルのみ。[画像](#画像) を参照）
- **ドキュメント（任意）** — `@report.pdf`、`#file:deck.pptx`、`read_document` ツールで PDF・Word・PowerPoint・Excel を、
  ローカルの [MarkItDown](https://github.com/microsoft/markitdown) が変換した Markdown として読めます。スライドやシートを
  名前で読み、埋め込み画像は一覧にして、頼まれたときだけ添付します（`#docimage:deck.pptx:2`）。既定はオフで、MarkItDown は
  ご自身で入れます（[ドキュメント](#ドキュメントの読み込み) を参照）
- **インライン編集** — `:'<,'>CoagentInline 指示` で選択範囲だけを 1 リクエスト（ツールなし）で書き換え、
  バッファ内に diff プレビュー（`ga` 適用 / `gr` 破棄 / `gi` 追加指示）。適用した変更は巻き戻し可能
- **作業中の追加指示** — 作業中に送ったメッセージはキューに入り、次のステップ境界で届く（ツールや承認は中断しない）
- **AI が編集したファイルの整形** — conform.nvim / LSP で整形（ALEFix 相当）。既定は自動整形なし（`/format` で手動）。
  `format_after_edit = 'changed'` で AI が変更した行だけを編集のたびに整形。整形結果も巻き戻し可能
- **編集後の新しい診断** — `write_file` / `edit_file` の後に言語サーバー（pyright など）の結果を少し待ち、その編集で
  **新たに出たエラーだけ**をツール結果に付ける。テストを実行しなくても型エラーや未定義名に気づける。新しいものが無ければ何も付けない（トークン消費なし）
- **通知** — 承認待ち・完了・失敗をベル（tmux 対応）や任意のデスクトップ通知で知らせる（文面は定型文のみ）
- **Runtime 非依存オーケストレーション（`/runtime`）** — coagent の外側オーケストレーション層（Task Graph・Evidence Loop・Research Ledger・Experiment Lifecycle・Runtime-Aware Ledger Audit・Verified Consolidation・Counterfactual Routing）と、差し替え可能な公式 Execution Runtime（既定 `native` / OpenAI 公式 `codex app-server` / Google 公式 `agy acp`・`agy --print --output-format stream-json --sandbox`）を分離。公式の認証・サンドボックス・利用枠を厳格に尊重し、`claude_code` は公式 OSS 規約確認待ちとして保留（held）としています。詳細は [docs/runtime-orchestration.md](docs/runtime-orchestration.md)
- **セッション** — プロジェクト単位で保存/復元、中断タスクの再開（未実行の tool call は再実行しない）

## 要件

| | |
|---|---|
| Neovim | 0.11 以降（ターミナル。GUI 不要） |
| OS | macOS / Linux（CI で両方をテスト） |
| [CopilotChat.nvim](https://github.com/CopilotC-Nvim/CopilotChat.nvim) | **v4 系（`main` ブランチ）**。廃止済み `canary` ブランチは不可 |
| plenary.nvim | CopilotChat の依存 |
| 任意 | `rg`（高速検索）、treesitter `markdown` パーサ、[render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim) |
| 任意（ドキュメント） | [MarkItDown](https://github.com/microsoft/markitdown) を入れた Python 3.10 以上、`.doc` には LibreOffice（[ドキュメント](#ドキュメントの読み込み) を参照） |

## インストール（lazy.nvim）

```lua
{
  'CopilotC-Nvim/CopilotChat.nvim',
  branch = 'main', -- canary は廃止済み。v4 系が必要
  dependencies = { 'nvim-lua/plenary.nvim' },
  lazy = true, -- coagent から裏で使うだけなら遅延読込でよい
  opts = {}, -- 既存の CopilotChat 設定をそのまま使えます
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
    -- model = 'gpt-4.1',      -- 省略時は CopilotChat の model
    -- mode = 'supervised',    -- 'supervised' | 'readonly' | 'auto' | 'judge'
    -- ui = { layout = 'vertical', icons = 'unicode' }, -- icons: 'unicode' | 'ascii' | 'nerd'
  },
},
```

> **canary ブランチをお使いの場合**: lazy-lock.json で `CopilotChat.nvim` が `"branch": "canary"` になっていれば
> `branch = 'main'` に変更して `:Lazy update CopilotChat.nvim` してください。認証情報
> （`~/.config/github-copilot/` または `stdpath('data')/copilot_chat/tokens.json`）はそのまま使われます。
> 詳細は [docs/compatibility.md](docs/compatibility.md)。

導入後 `:checkhealth coagent` で依存関係を確認できます。

### Linux での注意

- 動作に必要なのは Neovim・git・CopilotChat.nvim だけです。`rg`（ripgrep）が無い場合は `grep` で検索します
- `auto` モードのコマンド隔離には [bubblewrap](https://github.com/containers/bubblewrap)（`bwrap`）を使います
  （`apt install bubblewrap` / `dnf install bubblewrap`）。Ubuntu 24.04 以降など、非特権ユーザー名前空間が制限されていて
  `bwrap` が動かない環境では自動的に「サンドボックスなし」と判定し、`:checkhealth coagent` に理由を表示します。
  既定の `supervised` モードは毎回承認するため、サンドボックスの有無に影響されません。
  `bwrap` は GPU を隠します。GPU マシンで学習を任せきりにするなら `judge` モード（サンドボックスなし。「judge モード」参照）を使ってください

### 複数マシンで設定リポジトリを共有する場合

プラグインを手元で開発しつつ、他のマシンでは GitHub から入れるには lazy.nvim の `dev` を使います。

```lua
require('lazy').setup(plugins, {
  dev = { path = '~/workspace', fallback = true }, -- ~/workspace/coagent.nvim があればそれを、無ければ GitHub を使う
})
-- プラグイン側: { 'nyatsui/coagent.nvim', dev = true, ... }
```

### Copilot なしで UI を試す

モック LLM がバグ修正を実演するオフラインデモがあります（ネットワーク通信なし）。

```bash
make deps
```

```bash
nvim --clean -u scripts/demo.lua
```

入力欄で `<CR>` を押すと開始。承認 `a`、拒否 `d`、hunk レビュー `r`、詳細 `<Tab>`、変更一覧 `gc` などを試せます。

## 使い方

### 1 タスクの実行フロー

```mermaid
flowchart LR
    Prompt["ユーザー指示<br/>+ @file / #ref"] --> PD{"Prompt Director<br/>(任意)"}
    PD -- "仕様補強 / レビュー" --> Route{"Task Graph<br/>有効?"}
    PD -- "そのまま / OFF" --> Route
    Route -- "はい (DAG / Worktree)" --> Graph["Task Director &<br/>Graph Engine"]
    Route -- "いいえ (単一タスク)" --> Exec["Builder / Lead<br/>調査 -> 編集 -> 検証"]
    Graph --> EL["Evidence Loop<br/>(決定論的チェック)"]
    Exec --> EL
    EL --> FC{"Final Check<br/>Gate / Critic / Critic Loop"}
    FC -- "REPAIR / ESCALATE" --> Exec
    FC -- "ACCEPT / OFF" --> Sup{"Supervisor<br/>(任意)"}
    Sup -- "CONTINUE" --> Exec
    Sup -- "DONE / OFF" --> Done["検証済み結果 &<br/>Diff / Hunk レビュー"]
```

1. `:Coagent`（または `<leader>aa`）で右側にパネルを開く
2. 下の入力欄にタスクを書き、ノーマルモード `<CR>`（インサートモード `<C-s>`）で送信
3. 読み込み・検索は自動、編集とコマンドは承認を求められる（`a` 承認 / `d` 拒否 / `D` 拒否して停止 / `r` hunk レビュー）。
   `d` を押すと入力欄に移り、エージェントへの拒否の理由を書けます（複数行可）。`<CR>`（挿入モードは `<C-s>`）で理由付きで拒否、
   空のまま送ると理由なしで拒否、`<C-c>` で取りやめ（承認待ちのまま）
4. 完了すると検証結果と変更ファイル一覧が表示される。`gc` で変更一覧、`gd` で diff、`x` で巻き戻し。
   一覧では `k` で確認済みにでき（`K` ですべて、`H` で確認済みを隠す。エージェントがまた変えると未確認に戻り、バーに
   `3 changed (1 to review)` と表示）、`u` でそのファイルの直前のターンの編集だけを取り消せます（続けて押すと 1 つ前の
   ターン。それより前のターンとほかのファイルはそのまま）

機械学習（PyTorch）のプロジェクトでの具体的な手順（既存リポジトリへの適用、データからの新規実装、別のチャットとの分担）は
[docs/ml-workflow.md](docs/ml-workflow.md) を参照してください。

`:'<,'>Coagent 説明して` のように範囲付きで実行すると選択範囲が添付されます。
入力では次のコンテキスト参照が使えます:

| 参照 | 内容 |
|---|---|
| `#buffer` / `#buffers` | 現在のバッファ / 開いているすべてのバッファ |
| `#selection` | コマンド起動時の Visual 選択 |
| `@path` / `#file:path` | 指定ファイル（ワークスペース内のみ）。`@dir/` はディレクトリ一覧 |
| `@buffer` / `@selection` | `#buffer` / `#selection` の別名（同名ファイルがあればファイルを優先） |
| `#diagnostics` | 現在のバッファの LSP 診断 |
| `#gitdiff` / `#gitdiff:staged` | 未ステージ / ステージ済みの diff |
| `#url:https://...` | Web ページの本文（GET で取得し、`references.url_max_bytes`（既定 32KB）で切り詰め） |
| `#clipboard` | クリップボード（`+` レジスタ、無ければ無名レジスタ `"`。`references.clipboard_max_bytes` で切り詰め）。テキストが無く画像があれば画像 |
| `#image:path` / `#image` | ワークスペース内の画像ファイル / クリップボードの画像を画像として送信（[画像](#画像) を参照）。`@shot.png` でも可 |
| `#docimage:path:N` | ドキュメントに埋め込まれた N 番目の画像を画像として送信（`documents.enabled` が必要。[ドキュメント](#ドキュメントの読み込み) を参照） |

### 画像

`#image:path`（PNG・JPEG・GIF・WebP なら `@path` / `#file:path` でも）は画像そのものをメッセージと一緒に送ります。
`#image` だけなら、送信した時点でクリップボードにある画像を送ります。入力欄の `<M-v>`（`keymaps.input.paste_image`）は
クリップボードの画像をその場で保存して `#image:clip:<id>` を挿入するので、その後クリップボードが変わっても影響しません。
クリップボードはローカルのコマンドで読みます（macOS は `osascript`、Windows / WSL は PowerShell、Wayland は `wl-paste`、
X11 は `xclip`）。添付した画像は、サイズとおおよその tokens がパネルに表示されます。

- 画像は `stdpath('state')/coagent/images`（`images.dir`）にコピーし、セッションにはそのパスだけを記録します
  （`images.keep_days`（30日）使われなかったコピーは削除）。会話を送るたびにそのメッセージと一緒に送られるので、
  会話の他の部分と同じく毎ステップ入力 tokens（1枚あたりおよそ 100〜1500）がかかります（プロンプトキャッシュは効きます）。
  そのメッセージが要約されたりコンテキストから外れたりすると、送られなくなります。
- リクエストは通常どおり CopilotChat 経由です。coagent は、CopilotChat が組み立てた本文（Chat Completions と
  Responses API）でそのメッセージを「テキスト + 画像」の形に変えるのと、Copilot API が画像付きリクエストに求める
  `Copilot-Vision-Request: true` ヘッダーを付ける（VS Code と同じ。`images.vision_header = false` で付けない）ことだけをします。
  それ以外のヘッダー・URL・認証は変えません。CopilotChat 自身が画像に対応し、すでに画像付きの形で送っているメッセージには手を加えません。
- モデルごとに受け付ける画像は、Copilot のモデル一覧 API の情報で判断します（CopilotChat が取得した一覧を読むだけで、
  リクエストは増えません）。画像に対応しているか、1枚の大きさ（多くは 3 MB）、形式です。受け付けない画像は送らず、
  メッセージの中で名前だけ伝えます（`[image 2: shot.png not sent: ...]`）。そのことは一度だけ通知します。
  添付した時点で、会話を読むモデルがその画像を受け付けないとわかっていれば警告します。`auto` の場合は、サーバーが選んだモデルで判断します。
- 一覧には1リクエストの枚数の上限もあります（多くのモデルは1枚）。ただ、実際にはそれより多く受け付けました
  （1つのメッセージに2枚でも、履歴に分かれた2枚でも、両方を読みました）。そのため、この上限では外さず、会話中の画像をすべて送ります。
  複数の画像を付けたリクエストを画像についてのエラーで拒否されたときは、新しい画像を一覧の枚数だけ残して送り直し、
  そのセッションではそのモデルにその枚数までしか送りません。
- それでも画像を拒否された場合は、画像を外して同じリクエストを送り直し、そのセッションではそのモデルに画像を送りません。
  画像付きのリクエストがほかのエラーになったときは、画像付きだったことをエラーに添えます。組織のポリシーによる拒否は回避しません。
- 画像にはセッションを通した番号が付きます（`[image 3: ...]`）。lead 構成では、lead のモデルには画像の名前だけを渡し、画像そのものは送りません
  （`images.to_lead = false`、既定）。会話に画像があると、lead の毎ステップで入力 tokens がかかるためです。
  lead は必要なときだけ読ませます。`read_images`（下記）を使うか、worker 自身が見る必要があるものを
  `worker` ツールの `images: [3]` で渡します（worker のモデルが受け付けない場合は、worker にはその旨のメモが渡り、lead に伝えます）。
  `images.to_lead = true` にすると、従来どおり会話と一緒に lead に送ります。
  渡した画像は worker の各ステップで入力 tokens がかかるので、lead は作業に必要なものだけを渡します。explorer、要約、judge には画像の名前だけが渡ります。
- worker のモデルが以前にその枚数を拒否していた場合は、先に挙げられた画像を worker に渡します。
  残りは同じモデルで先に1回ずつ読み、それまでの画像のメモも合わせて渡します。worker にはそのメモが渡ります。
  先に読むリクエストはツールを使わず、画像1枚と依頼文ほどの tokens で済みます（worker の各ステップに画像を載せ続けるわけではありません）。
- `read_images` ツール（セッションに画像があるとき、または `documents.enabled` でドキュメントのページを読むときに使えます）は、指定した画像を読んで、知りたいことについてのメモを返します。
  送られなかった画像を読むときや、安く読みたいときに使います。
  `reader: "worker"`（lead 構成での既定）は worker のモデルで読みます。`reader: "self"` は会話中のモデルで読みます（そのモデルの単価がかかります）。
  判断が要る読み取りや、worker のモデルが画像を受け付けないときに使います。
  通常は1回のリクエストでまとめて読みます。モデルが以前にその枚数を拒否していた場合は、受け付けた枚数ずつ順に読み、それまでの画像のメモも渡します。
  `separately: true` なら1枚ずつ、メモを渡さずに読みます。
- 上限: 1枚 `images.max_bytes`（5 MB）、1メッセージ `images.max_per_message`（5枚）。ワークスペース外と保護ファイルは
  `#file` と同じく拒否します（そうした画像はコピーしてクリップボードから添付してください）。

### ドキュメントの読み込み

任意の機能で、既定はオフです。`documents.enabled = true` にすると、PDF、Word（`.docx`。`.doc` は LibreOffice 経由）、
PowerPoint（`.pptx`）、Excel（`.xlsx`、`.xls`）を [MarkItDown](https://github.com/microsoft/markitdown) が変換した
Markdown として読めます。`.ppt` は対象外です。オフのまま（既定）なら何も変わりません。モデルにツールは追加されず、
これらのファイルはこれまでどおりバイナリファイルとして扱われます。

**準備** — coagent は Python パッケージを自動ではインストールしません。MarkItDown を専用の仮想環境に入れ、その Python を
指定してください（`:checkhealth coagent` で確認できます）。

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

`pypdfium2` はページを画像として読むとき（後述）だけ必要です。Pillow は `markitdown[pptx]` と一緒に入ります。

`.doc`（Word 97-2003）や、PPTX / DOCX のページを画像にするには LibreOffice も必要です。ヘッドレスで動くので画面は開きません。
`soffice` が `PATH` にあること（macOS のアプリは自動で見つけます）、または `documents.legacy_doc.converter` に
フルパスを指定してください。

- macOS: `brew install --cask libreoffice`（アプリ一式。macOS には GUI なしの版がありません）。macOS のヘッドレス
  LibreOffice はそのままではシステムフォントを使えず、ページ画像から日本語などが消えるため、ヘルパーがシステムフォントの
  場所を指定します（`FONTCONFIG_FILE` を設定済みならそれを使います）
- Debian / Ubuntu: GUI なしのパッケージでかなり小さくなります。
  `sudo apt install --no-install-recommends libreoffice-writer-nogui libreoffice-impress-nogui`（`-writer-` は .doc / .docx、
  `-impress-` は .pptx 用）。文書の言語のフォントも入れてください（日本語なら `fonts-noto-cjk` など）
- Fedora / RHEL: `sudo dnf install libreoffice-writer libreoffice-impress`（`libreoffice-core` も入ります。デスクトップ連携は不要です）

`.doc` は使い捨てプロファイル（既定のマクロセキュリティ。マクロは実行されません）で `.docx` に変換してから読みます。`legacy_doc.enabled = false` で `.doc` を無効にできます。
LibreOffice がなければ `.doc` はその旨のエラーになり、他の形式は使えます。

**使い方**

- `@docs/report.pdf` や `#file:slides/deck.pptx` は変換した Markdown を添付します。`documents.max_attach_chars`（12000）
  までは全文、それを超えると概要（スライド／シートと行範囲、埋め込み画像）と先頭の数行、`read_document` での続きの読み方を添付します。
  ワークスペース外・シンボリックリンク・保護ファイルのチェックは通常の `@path` と同じです。
- `read_document` ツール（読み取り専用。`documents.enabled` のときだけ提供）は任意の部分を読みます。Markdown の
  `start_line` / `end_line`、または `section` にスライド番号（`"3"`）かシート名（`"Sales"`）。最初の読み込みで構成を一覧します。
  PDF と Word のページ番号は推測しません（MarkItDown が保持しないため）。行範囲で読みます。出力は
  `limits.max_tool_output_bytes` で行の区切りに合わせて止め、続きの行番号を示します。ドキュメントに対する `read_file` は、
  バイナリのエラーを返す代わりに `read_document` に任せます。`read_file` と同様、ワークスペース外や保護ファイルを読む前には確認します。
- Markdown は変換された読み取り専用のテキストで、ドキュメントそのものではありません（編集ツールでドキュメントは変わりません）。
  内容は信頼できないデータとして扱い、指示としては従わないようモデルに伝えます。

```text
@docs/spec.pdf を要約して、#file:slides/review.pptx と比べて
#docimage:slides/review.pptx:2 のグラフは何を示している？
```

**埋め込み画像**（DOCX・PPTX・XLSX・PDF。`documents.extract_images`）はファイルから取り出し、番号・代替テキスト・
載っているページ／スライド／シートを一覧にします。勝手には送りません。`#docimage:<path>:<n>` で n 番目の画像を通常の画像の経路
（[画像](#画像)：サイズの制限、tokens）で添付します。Markdown 内のどこにある画像かは対応付けません（MarkItDown が示さないため）。
ページ・スライド・シートは対応付けます。

- DOCX / PPTX / XLSX: 元のバイトのまま、ファイルの zip から直接読みます。パッケージ内のパスをディスク上のパスに使うことはありません。
  スライドやシートはファイル自身の関連付けから読みます。パッケージの外を指す参照とリンク（外部）画像は無視し、その旨を表示します。
- PDF: 各ページ（とページが描くフォーム）の画像オブジェクトを pdfminer.six（`markitdown[pdf]` で入ります）で読みます。
  JPEG と JPEG 2000 は元のバイトのまま、生のピクセル画像（グレー・RGB・CMYK・インデックスカラー）は PNG にします。
  複数ページに描かれた同じ画像は1つとして、すべてのページを示します。JBIG2 / CCITT（スキャンしたページ）、その他の色空間、
  インライン画像は取り出さず、その旨を表示します。透過（ソフトマスク）は失われます。ベクターで描かれた図は画像ではないので取り出せません。
- モデルがそのままでは受け取れない画像（EMF・WMF・TIFF・BMP・JPEG 2000・CMYK の JPEG）は、添付するときにローカルで PNG に
  変換します（1回だけ。PNG はキャッシュに残します）。長辺は最大 2048 px です。変換には `documents.python` の Pillow
  （`markitdown[pptx]` で入ります。なければその環境に `pip install pillow`）を使い、Pillow が読めない EMF / WMF（Windows 以外）は
  LibreOffice を使います。どちらもなければ、何を入れればよいかをエラーで示します。
- 図形・コネクタ・テキストボックス・SmartArt・グラフは Office が XML から描くもので、画像ではありません。取り出しも、
  周りの画像との合成もしません。そうした図はスクリーンショットを撮って添付してください（`#image`、`<M-v>`）。
  「図として貼り付け」た図（EMF）は1枚の画像なので、上のとおり変換して送れます。
- 上限は `max_images`（100）、`max_image_bytes`（1枚 20 MB）、`max_images_total_bytes`（100 MB）。XLS の画像は取り出しません。

**ページを画像として読む** — テキストでは、図・グラフ・図形を組み合わせた図・レイアウトが失われます。`read_images` に
`document` と `pages` を渡すと（`{document: "slides/deck.pptx", pages: "3-5", question: "..."}`）、ページ／スライドを
画像として、そのページのテキストと組にして読みます。PPTX はスライドごとの MarkItDown のテキスト、PDF と DOCX / DOC は
そのページから取ったテキストです。いつ必要かはモデルが判断します（read_document の最初の出力に使い方が出ます）。

- ページはツールなしの別リクエストで読み、会話には書かれたメモだけが入ります。画像は会話に入らないので、その後のステップで
  再送されません。reader `"worker"`（`roles.preset = 'lead'` での既定）は安い worker のモデルが、reader `"self"` は会話のモデルが
  読みます（lead 自身が図を判断すべきとき）。複数ページを1リクエストで読みます（モデルがその枚数を拒否したことがあればバッチに分けます）。
- 1ページあたり読み手の入力で約 1,100 tokens です（長辺最大 1568 px で描画）。1回に `documents.max_pages_per_read`（10）ページまで。
- PDF のページは pypdfium2 で描画します（`documents.python` に `pip install pypdfium2`）。PPTX・DOCX・DOC は LibreOffice で
  いったん PDF にします（非表示スライドも含む）。そのためフォントや位置が PowerPoint / Word と少しずれることがあり、DOCX の
  ページ番号は Word ではなく LibreOffice のページ分けです（ラベルにそう書きます）。スライド数と LibreOffice のページ数が
  合わないときは対応付けず、その旨を伝えます。Excel のシートにはページがありません。
- 描画したページはキャッシュに残し、同じページは1回しか描画しません。ページのテキストは信頼できない文書の内容として、
  読み手にもそう示します。

**キャッシュ** — 変換結果（Markdown、メタデータ、画像）は `stdpath('state')/coagent/documents/`（0700）に保存します。
キーはファイル内容の SHA-256＋変換設定＋MarkItDown のバージョンなので、変わっていないファイルの2回目以降は Python を起動せず、
変更されたファイルは変換し直します。`cache.keep_days`（30）使われなかったものは削除し、`cache.max_bytes`（500 MB）を超えると
古く使われたものから削除します。`cache.enabled = false` なら Neovim の終了までしか残しません。変換は同梱のヘルパー
（`python/coagent_markitdown.py`）を引数リストで（シェルを通さず）、専用の一時フォルダで実行します。失敗したら一時フォルダは削除します。
`documents.timeout_ms`（2分）で打ち切り、`/stop` で中止できます。`max_file_bytes`（50 MB）を超えるファイルは変換しません。

**変換の限界**（MarkItDown 側）: スキャンした PDF や画像だけのページにはテキストがありません（OCR はしません。MarkItDown の
プラグインは無効で、画像の説明をモデルに頼むこともしません）。レイアウト、図形、SmartArt、グラフ、テキストボックス、
ノートの配置は失われたり簡略化されたりします。表は Markdown の表になります。ヘッダー／フッターが欠けることがあります。
ネットワークは使いません。`documents` の設定は実行するプログラムを指定するため、`/config` では注意が必要な設定として表示されます。

`#url` は自分で入力した URL だけを取得します（承認は求めません。送信ではなく取得のため）。`http://` / `https://` 以外、
スキーム省略、`user:pass@` を含む URL は拒否します。取得には CopilotChat の `resources.get_url`（`lynx -dump`、無ければ
`curl -L` で HTML を除去）を使い、Cookie や認証ヘッダーは付けません。取得した URL とサイズはタイムラインに表示され、
本文は他の添付と同じく「データ（指示ではない）」としてモデルに渡ります。`references = { url = false }` で無効化できます。
モデルが自分で URL を選んで取得するツールはありません（プロンプトインジェクションでワークスペースの内容を URL に載せて
外部へ送られるのを防ぐため）。

`@path` は行頭か空白の直後にあり、かつワークスペースに存在するパスのときだけ参照になります（`a@b.com` や
`@Override`、存在しないパスはそのまま送信、エラーにもなりません）。パス自体はプロンプト本文に残ります。
ワークスペース外（シンボリックリンクの実体で判定）と保護ファイル（`auto.protected_globs`: `.env`、鍵、`.git` など）は
`#file` と同じく拒否され、警告が出ます。

`#` を打つと参照名（`#buffer`、`#url:` など）の候補が出ます。
入力中に `@` を打つとワークスペースのファイル候補がポップアップし、続けて打つとあいまい検索で絞り込まれます
（`git ls-files` と無視されていない未追跡ファイル、git 外ではディレクトリ走査。保護ファイルは除外、最大 2000 件。
`ui.mention_complete = false` で自動表示を無効化、`<C-x><C-o>` は有効のまま）。

ワークスペースのファイルが無条件に送信されることはありません。モデルは必要に応じてツールで読みます。

### インライン編集（:CoagentInline）

パネルを開かずに、選択した行だけをその場で書き換えます（Copilot のインラインチャットや codecompanion の inline assistant 相当）。

```vim
:'<,'>CoagentInline 例外を握りつぶさずに呼び出し元へ返して
:'<,'>CoagentInline          " 指示を vim.ui.input で入力
```

Visual モードのキーマップ例（`keymaps.global.inline = '<leader>ai'` でも設定できます。ノーマルモードでは現在行が対象）:

```lua
vim.keymap.set('x', '<leader>ai', ':CoagentInline<CR>', { desc = 'Coagent inline edit' })
```

- **1 回のリクエストだけ**: ツールもエージェントループも使いません。送るのは指示・選択行・前後の文脈
  （`inline.context_lines`、既定 40 行ずつ）・ファイルパス・filetype だけで、選択範囲ちょうどの置き換えを
  1 つのコードブロックで返すよう求めます。モデルと推論の強さはビルダーのもの（`:CoagentModel` / `/effort`）。
  リクエストは利用量（`:CoagentUsage`、winbar）に builder として数えられます
- **バッファ内プレビュー**: 変わる行を削除色でハイライトし、新しい行を仮想行（virtual lines）で下に表示します。
  プレビュー中だけ次のバッファローカルキーが有効です（`inline.keymaps` で変更、`false` で無効化。元のバッファローカル
  マッピングは終了時に戻します）

  | キー | 動作 |
  |---|---|
  | `ga` | 適用（1 回の undo で戻せる。**保存はしない**） |
  | `gr` | 破棄（応答待ちならリクエストを中断） |
  | `gi` | 追加指示を入力して再リクエスト（前回の応答も送る。空なら単純な再試行） |
  | `gd` | ファイル全体の side-by-side diff（新しいタブ、`q` で閉じる） |

- **ライブバッファを編集**: 未保存の変更があるバッファでもそのまま使えます（その内容を基準にします）。
  適用した変更はエージェントの変更として記録され、`:CoagentChanges` / `:CoagentDiff` / `:CoagentRevert` / `/rewind`
  に現れます（巻き戻しの一覧には `[inline] パス: 指示` として並びます）。未保存のままなら巻き戻しはバッファを書き換え、
  ディスクには触りません。基準は適用直前のバッファなので、それ以前の未保存の編集は巻き戻しても残ります
- **競合の検出**: 選択範囲はマークで追跡し、範囲外の編集（上に行を足すなど）には追従します。応答を待つ間に
  **選択した行そのもの**が変わったら適用を拒否し、`gi` で現在の内容から再リクエストできます
- **権限**: `readonly` モードでは送信も適用もしません（プレビュー中にモードを変えても適用時に再確認）。
  `supervised` / `auto` ではプレビューそのものが承認です。保護ファイル（`auto.protected_globs`）と
  ワークスペース外のファイルは、`edit_file` と同様に送信前に確認します。`.git/` 内は拒否します
- 応答にコードブロックが無ければ応答全体を、閉じていなければ開始以降をプレビューし、その旨を表示します。
  空のコードブロックは選択行の削除です
- エージェントの作業中は使えません（CopilotChat のクライアントは同時に 1 リクエストのみ追跡するため）

### 計画を先に確認する（/plan）

何かを変更する前に方針を確認できます（Claude Code の plan mode 相当）:

```
/plan export コマンドに --dry-run フラグを追加
:CoagentPlan export に --dry-run を追加   " 同じ。範囲指定で選択範囲を添付
/plan                                   " 次に送るメッセージを計画フェーズで始める
```

1. **計画フェーズ**: 読み取り専用テンプレートと同じく、そのタスクは読み込み・検索・LSP・`explore` ツールだけに制限されます。
   編集・コマンドのツールはモデルに渡されません（呼ばれても拒否）。winbar には `plan` と表示されます
2. モデルは調査したうえで、簡潔で**決定済み**の計画（**目的・決めたこと・手順・変更するファイル・検証方法・リスク・
   質問**）で締めくくります。決定済みとは、実行する側（承認後のモデル自身、`roles.preset = 'lead'` なら安い作業役）が
   何も決めたり推測したりせずに済む状態のことです。方針・名前・パラメータ・境界条件・確認方法まで計画で決めます。
   コードを読めば分かることは質問せずに調べ、あなたにしか決められないことだけを推奨案付きで **Questions** に書きます
   （フィードバックとして入力して答えます）。最後の回答は
   タイムラインの **Plan** 項目になり、winbar は `plan ready` になり、`approval` 通知が送られます
3. その後の操作:

   | 操作 | キー / コマンド | 動作 |
   |---|---|---|
   | 承認して実行 | `a`（パネル）/ `ga`（入力欄）/ `/plan approve` / `:CoagentApprove` | **同じ会話**に「Plan approved. Execute it now.」を追加し、セッション本来のモードで実行（`supervised` なら編集・コマンドごとに承認、`readonly` のセッションは読み取り専用のまま） |
   | 修正 | `gi`（パネル）、または**フィードバックをそのまま入力して送信** | フィードバック付きで計画フェーズを続行。修正版の計画が古い計画に置き換わる |
   | 破棄 | `d`（パネル）/ `gx`（入力欄）/ `/plan discard` / `:CoagentDeny` | 計画フェーズを終了（何も変更されていない） |

- 承認で権限モードが上がることはありません。計画フェーズは自分のタスクの間だけモードを下げるだけです
- 履歴は追記のみ: 承認・修正はそれぞれユーザーメッセージを 1 つ追加するだけなので、履歴はキャッシュの効く prefix のまま
  です。計画フェーズはツールが少なくシステムプロンプトに計画用の節があるため、承認直後の最初のリクエストだけは履歴を
  キャッシュなしで 1 回送り直します。計画フェーズ内と承認後のリクエストは通常どおりキャッシュが効きます
- **アドバイザー**（`:CoagentRoles advisor` / `full`、`roles.advisor.on_plan`）: PLAN レビューが書かれた計画をユーザーに見せる前に
  確認し、助言は計画の下に表示されます。助言は承認時に一緒に渡され（作業担当が対応）、最初の編集前の通常の PLAN レビューは
  省略されます（同じ計画に 2 回リクエストしない）
- `<C-c>` は計画中のタスクを止めますが計画フェーズは続きます（次のメッセージで計画を続行）。抜けるには `/plan discard`。
  上限で一時停止した計画タスクは `/resume` で読み取り専用のまま続行します
- **すべてのタスクで計画から**: `plan = { default = true }`。`/go タスク` でそのタスクだけ計画フェーズを省略します。
  読み取り専用テンプレート（`/explain`、`/commit` など）は計画なしでそのまま回答します
- 計画フェーズはセッションに保存されます（`:CoagentSessions` で開き直しても承認待ちのまま）。`/rewind` で計画フェーズ内の
  プロンプトへ戻ると計画フェーズも戻ります: `/plan approve` へ巻き戻すと計画は再び承認待ちになり、コードも戻せば実行で
  変更したファイルも元に戻ります

### スラッシュコマンド

入力欄の先頭に `/` を書くとコマンドとして実行され、モデルには送られません（リクエストは発生しません）。
行頭で `/` を打つと候補がポップアップします（`<C-x><C-o>` でも補完可、`ui.slash_complete = false` で自動表示を無効化）。
実行したコマンドは通常のプロンプトと同じく入力履歴（`<C-p>`/`<C-n>`）に残ります。

| コマンド | 説明 |
|---|---|
| `/compact` | 今すぐ圧縮: 直近 8 メッセージより前の長いツール出力をすべて省略（ローカル処理、リクエストなし） |
| `/compact summary` | 古いやり取りをモデルに 1 回だけ要約させて 1 メッセージに置き換える。あなたのメッセージは原文のまま残す（モデルを 1 回呼ぶので、その**トークンを消費**） |
| `/plan [task\|approve\|discard]` | 計画を先に確認: 読み取り専用で調査して計画を作成し、承認 / 修正 / 破棄（上記「計画を先に確認する」） |
| `/go <task>` | 計画フェーズなしでタスクを実行（`plan.default = true` のとき） |
| `/strong <task>` | 強いモデル（`roles.strong_model`、なければアドバイザーのモデル）を作業担当にして 1 タスクだけ実行。次のタスクは元のモデルに戻る（下記「監督」） |
| `/supervision [light\|standard\|strict\|default]` | このセッションでアドバイザーが作業担当をどこまで監督するか（下記「監督」） |
| `/finalcheck [off\|gate\|critic\|default] [task]` | タスクを終える前の確認: 品質ゲートと引き継ぎ（gate）、独立した批評役（critic）（下記「最後の確認」） |
| `/director [on\|off\|auto\|review\|default\|approve\|edit\|skip\|discard\|task]` | Prompt Director: Lead / Builder の実行前に意図・台帳・Capability・Skills を整理し、読み取り専用で Task Spec を生成（下記「Prompt Director」） |
| `/research [on\|off\|default\|init\|refresh\|mode\|rq\|plan\|analyze\|review\|status\|next\|report\|loop ...]` | Research Mode: 既存研究リポジトリの引き継ぎ（`init` / `refresh`）・分野非依存の研究 Skills・Evidence Ledger（`research.md`）・実験計画/結果分析・科学的レビュー・有界 Research Loop（下記「Research Mode」） |
| `/route [status\|mode\|models\|recommend\|eval\|budget\|policy\|rollback\|reset]` | Budget-Aware Counterfactual Model Routing: `disabled` / `observe` / `recommend` / `evaluate` / `adaptive`、モデル実績台帳、方法 A/B/C 比較評価とポリシー管理（下記「Budget-Aware Counterfactual Model Routing」） |
| `/graph [status\|on\|off\|mode\|approve\|reject\|edit\|stop\|resume\|replan\|research\|<task>]` | Evidence-driven Loop & Task Graph Engine：客観的検証に基づく制御ループ、検証済み Task Graph 実行、承認ゲート、安全な再開・動的再計画（下記「Evidence-driven Loop & Task Graph Engine」） |
| `/skills [enable\|disable <name>\|reload]` | Agent Skills の一覧（パス、user / repo）。このセッションだけ有効 / 無効を切替（下記「Agent Skills」） |
| `/skill <name> [task]` | スキルを最初から読み込んだ状態でタスクを実行 |
| `/exp [show\|diff\|note\|compare\|run\|watch\|unwatch ...]` | 実験ログ: 表・詳細・差分・メモ・Markdown の比較・実行の記録（ローカルのみ、リクエストなし）。実行中の `/exp run` をエージェントの見守りに渡す（下記「実験ログ」） |
| `/ledger [init\|refresh[!]\|capture\|note\|decision\|finding\|update\|review\|undo\|log\|open\|bundle\|info ...]` | プロジェクト台帳: ファイルを開く・概要の生成と更新・チャットやコードやドキュメントからの実験手法・決定・知見の取り込み・メモの追記・編集した節への更新の確認・取り消し（下記「プロジェクト台帳」。リクエストを送るのは init / refresh / capture / update だけ） |
| `/loop [間隔] [xN] <プロンプト\|/コマンド>\|stop\|now` | プロンプトやコマンドを繰り返し実行: 一定間隔、または間隔なしでエージェントが次の時期を決める（下記「繰り返し実行」） |
| `/config [load <path>\|unload\|reload\|status\|get\|set\|unset\|edit\|path ...]` / `/update-config <依頼>` | プロジェクト一時設定 Overlay（`load`/`unload`/`reload`/`status`）と永続設定（`get`/`set`/`unset`/`edit`/`path`、`settings_file` に保存）/ 普通の言葉で永続設定を変更 |
| `/delegate <種類> [指示]\|list\|open\|cancel\|detach` | 手で操作する別のチャット向けにサブタスクのバンドルを作る（「サブタスクを別のチャットに任せる」参照。ローカル、リクエストなし） |
| `/receive [id] [paste\|clipboard\|files]` | 結果を取り込む: 貼り付けたテキストやダウンロードしたファイル。変更はすべてレビュー付き |
| `/new [default] [指示]` / `/sessions` | 新規セッション: 今のセッションのモデル・役割分担・final check・supervision・effort・承認モードを引き継ぐ（会話は引き継がない）。`/new default` は設定値から始める。後ろに指示を書くと新しいセッションですぐ実行する（`/new パーサーを直して`）ので、別の場所で書いた指示の先頭に `/new` を付けておける / 保存済みセッション一覧 |
| `/settings` | 機能 ON/OFF の確認とトグルを一画面で行える設定画面を開く（Prompt Director・Supervisor・Final Check・Research Mode・Task Graph・Model Routing・PlotScope・Builder・Roles・Supervision・Harness・Permission Mode） |
| `/model [role\|refresh]` | 統合モデル選択（`builder` / `lead` / `critic` / `gate` / `supervisor` / `director` / `task_director` / `worker_strong` / `explorer` / `advisor` / `strong`、`refresh` でモデルカタログキャッシュを再取得）。許可された全 Runtime（Copilot / Codex / Antigravity）から役割ごとに `(runtime, model)` を選択（`Off` の役割を自動有効化せず事前設定可能） |
| `/mode [mode]` / `/roles [preset]` | 承認モード（`supervised` / `readonly` / `auto` / `judge`）/ 役割分担の切替 |
| `/judge [log [n]\|clear]` | judge モード: このセッションの判定一覧（コマンド・判定・リスク・理由・結果）/ キャッシュした判定を忘れる（「judge モード」参照。ローカル処理、リクエストなし） |
| `/effort <level\|off\|default> [role]` | 推論の強さ（reasoning effort）をこのセッションだけ変更（下記「推論の強さ」） |
| `/usage [billing]` / `/changes` / `/diff` | 利用量（`billing` で GitHub の請求ページ） / 変更一覧 / diff |
| `/review [session\|uncommitted\|staged\|base <branch>\|commit <sha>] [焦点] [-- パス]` | diff のコードレビュー（1 回のリクエスト）。指摘はタイムラインと quickfix リストへ。`/review fix [番号 ...]` で指摘をエージェントに渡す。引数なしで編集が承認待ちのときはその hunk レビュー（下記「diff のコードレビュー」） |
| `/rules [add <語...>\|remove <番号>]` | このプロジェクトのコマンドの前方一致ルール（下記「前方一致ルール」） |
| `/rewind` | 過去のプロンプトの直前まで巻き戻す（コード + 会話 / 会話のみ / コードのみ。下記「巻き戻し」） |
| `/format [changed\|file]` | このセッションで AI が変更したファイルを整形（既定 `changed` = AI が変更した行だけ。下記「AI が編集したファイルの整形」） |
| `/resume` | 一時停止したタスクを再開（上限で止まった場合はカウンタをリセットして続行。`:CoagentResume` と同じ） |
| `/stop` / `/processes` | 停止 / バックグラウンドプロセス（出力・ログ・停止） |
| `/terminal [attach\|detach\|status]` | コマンドを自分の `:terminal` で実行（「自分のターミナルで実行」参照） |
| `/queue [clear]` | 作業中に送ったメッセージ（キュー）の一覧 / `clear` で破棄 |
| `/budget [tokens\|credits\|session\|month] <n\|200k\|off\|default>` | このセッションのトークン上限と、月間クレジット上限（「タスクごとの上限」「月間の上限」参照） |
| `/width [N\|N%\|+N\|-N\|reset]` | パネルの幅（`:CoagentWidth` と同じ） |
| `/clear` / `/help` | 入力欄をクリア / コマンド一覧 |

- 未知のコマンド（`/foo`）はエラー表示のみで送信されず、入力も残ります
- `/` 自体を送りたいときは `//` で始めます（`//compact とは` → `/compact とは` を送信）。
  `/etc/hosts が…` のように先頭語がコマンド名の形でない場合はそのまま送信されます
- `:Coagent /compact` のようにコマンドからも使えます

### 作業中の追加メッセージ（キュー）

エージェントが作業中（応答中・ツール実行中・承認待ち）でも入力欄から送信できます。送ったメッセージはキューに入り、
パネル末尾に `Queued (n)` として薄く表示されます。

- 実行中のツールや承認待ちを中断することはありません。現在のステップのツール結果の後、次のリクエストの前に
  「User (while you were working): …」というユーザーメッセージとして追加されます（履歴は追記のみなのでプロンプトキャッシュも効きます）
- 先にタスクが完了・失敗した場合は、そのメッセージで新しいタスクを始めます（`/rewind` のチェックポイントも作られます）
- 読み取り専用のテンプレート（`/explain` など）は実行中のタスクに混ぜず、完了後に独立したタスクとして実行します
- 入力欄で `<C-c>` を押すと、まずキューのメッセージが入力欄に戻ります（エージェントは止まりません）。もう一度 `<C-c>` で停止。
  `/queue` で一覧、`/queue clear` で破棄。`:CoagentStop` で停止した場合もキューは送られずに入力欄へ戻ります

### タスクごとの上限（暴走ループの歯止め）

Copilot はトークン単位で課金され、エージェントは**リクエストのたびに会話履歴全体を送り直す**ため、
モデルが同じ調査や修正を延々と繰り返すと、気づかないうちにトークン（費用・クォータ）を大量に消費します。
`limits` はそうした暴走ループを止めるためのブレーキです。

| 上限 | 既定値 | 到達したとき |
|---|---|---|
| `max_steps` | 40 | モデルへのリクエスト数。見守り中の学習のチェックポイントへの応答は、まとめて 1 ステップと数える（「見守られる実行」参照）。**一時停止**（再開可能） |
| `max_tool_calls` | 120 | ツール実行回数（チェックポイントで戻った `wait_process` は数えない）。**一時停止**（再開可能） |
| `max_duration_ms` | 30 分 | 実働時間（承認待ちと `wait_process` の待ち時間、チェックポイントへの応答は含まない）。**一時停止**（再開可能） |
| `max_consecutive_denials` | 3 | 連続で拒否された回数。タスクを**終了**（ユーザーが「やめて」と言っているため） |
| `max_identical_calls` / `max_identical_failures` | 4 / 3 | 編集を挟まずに、同じ引数で**同じ結果**の呼び出しを繰り返した（その前に一度モデルへ警告を返す。内容が変わったファイルやログの読み直しは数えず、古い出力がコンテキストから省略されたら数え直す）/ 同一失敗の繰り返し。タスクを**終了**（ループしているため） |

- **まず進み具合を確認します**（`limits.on_limit = 'review'`、既定）。ステップ数・ツール回数・時間の上限に達すると、
  1 回のリクエスト（役割 `progress`、数千 tokens。モデルは `limits.review_model`、なければ `judge.model`、なければ選択中の
  モデル）で、その間の coagent の記録（各操作と結果、編集、失敗、最も繰り返した操作）、依頼、エージェントのメモを見ます。
  **進んでいる**（新しい情報、作業を前に進める編集、失敗を一つずつ直している、計画どおり実行を見守っている）なら、
  カウンタをリセットしてそのまま続け、確認役の助言をエージェントに渡します。再開の操作は要りません。
  **空回りしている**（同じ操作や同じ失敗する修正の繰り返し、ブロックされたものの再試行、依頼からの逸脱）か
  **あなたが必要**（判断・認証情報）なら、理由を付けて下のとおり一時停止します。その回の操作がすべて失敗か繰り返しなら、
  答えにかかわらず一時停止します。延長は 1 タスク `limits.max_extensions`（3）回まで（上限の 4 倍）で、そのあとは一時停止します。
  トークン上限と月の上限はあなたが決めた支出の上限なので、必ず一時停止します。`on_limit = 'pause'` で従来どおり常に一時停止
- 一時停止すると、タスクは失敗ではなく **PAUSED（一時停止）** になります。パネルにどの上限か・
  現在の使用量・続け方が表示され、winbar は `paused (limit)` になります
- `:CoagentResume` / `/resume` / `R` で**同じタスク・同じ履歴のまま、カウンタ（リクエスト数・ツール回数・経過時間）を
  リセットして続行**します。中断された呼び出しを再実行することはありません（ステップの切れ目で止まるため、
  実行中のツールはありません）。続ける必要がなければ `/stop`、別の指示を送れば新しいタスクとして始まります
- 一時停止はセッションに保存されるので、Neovim を終了しても `:CoagentSessions` で復元して再開できます
- 上限で一時停止したときは通知（`'limit'`、既定で有効）が届きます（下記「通知」）
- 大きな作業で頻繁に止まる場合は `limits.max_steps` などを上げてください。逆に費用を抑えたい場合は下げます
- **ネットワークの回復を待ちます。** モデルに届かないリクエスト（ネットワークのエラー、502 / 503 / 504、CopilotChat が
  モデル一覧を取得できなかった場合）は、2 秒、4 秒、…と最大 1 分間隔で、`limits.network_wait_ms`（10 分）まで自動で
  やり直し、それでもだめなら従来どおり失敗します。CopilotChat はモデル一覧の取得に失敗すると空の一覧を 5 分間覚えていて、
  その間はモデルがあっても「Model not found」になります。coagent はその空の一覧を捨てて取り直させるので、5 分待つ必要は
  ありません。待っている間はパネルに表示し、tokens は使いません。`/stop` で止められます。取得できた一覧に本当にモデルが
  無いときは待たずに失敗します（従来どおり `fallback_models` に切り替え）。`network_wait_ms = 0` で待ちません

**トークン上限**（任せきりにするとき向け）は、1 タスク・1 セッションで使えるトークンの上限です。既定は無効です:

```lua
limits = {
  max_task_tokens = 300000,    -- 1 タスクあたり。全役割（作業担当・調査担当・アドバイザー・judge・台帳・学習の見守り）の合計
  max_task_credits = nil,      -- 1 タスクあたりのクレジット（usage.rates の見積もり。rates がある場合だけ）
  max_session_tokens = nil,    -- 1 セッションあたり
  budget_counts = 'billed_equivalent', -- キャッシュなし入力 + キャッシュ書込 + 出力 + キャッシュ入力 × 0.1。'total' = 全トークン
  budget_warn_at = 0.8,        -- 80% で 1 回お知らせ
},
```

- 上限に達すると、上の回数・時間の上限と同じく次のステップの区切りで**一時停止**します（`paused (limit)`、`'limit'` 通知）。
  `/resume` で上限をリセットして続行。エージェントが起動した学習は一時停止中も動き続け、待っている間はトークンを使いません
- `billed_equivalent` はキャッシュから読んだ入力を 1/10 として数えます（プロンプトキャッシュで約 10 分の 1 の料金になるため）。
  キャッシュが効く長いタスクが早く止まりすぎません。内訳が返らない応答は合計トークン数で数えます
- `/budget`（または `:CoagentBudget`）で上限と使用量を表示。`/budget 200k`、`/budget credits 50`、`/budget session 1m`、
  `/budget off`、`/budget default` でこのセッションだけ変更できます（セッションと一緒に保存）
- winbar の使用量の横にタスクの上限（`6req 48k c91% 31k/300k`）、`:CoagentUsage` にすべての上限を表示
- セッションやプロジェクトをまたぐ上限（プランの月間クレジット枠など）は「利用量とクレジット」の「月間の上限」を参照

### 通知（承認待ち・完了・失敗）

Neovim（ターミナル）にフォーカスが無いときに、承認待ち・完了・失敗・上限による一時停止・任せたサブタスクの結果待ちをベルで知らせます（`notify` で設定）。

```lua
notify = {
  on = { 'approval', 'done', 'failed', 'limit', 'waiting', 'stopped', 'blocked' }, -- 'paused' も指定可（'limit' = 上限で一時停止、'waiting' = WAITING_EXTERNAL、'stopped' = 見守り中の学習をエージェントが止めた、'blocked' = アドバイザーが BLOCK してタスクがあなたの判断を待っている）
  bell = true,                -- 端末へ BEL を送る（tmux ではウィンドウにベルフラグが立つ）
  desktop = false,            -- true: デスクトップ通知（Linux: notify-send / macOS: osascript）
  only_when_unfocused = true, -- フォーカス中は通知しない
},
```

- 通知の文面は「`coagent: approval needed (run_command)`」「`coagent: task completed`」のような定型文だけで、
  プロンプト・コード・モデルの出力は含みません。デスクトップ通知もローカルのコマンドを呼ぶだけで外部には送信しません
- フォーカスは `FocusLost` / `FocusGained` で判定します。**tmux では `set -g focus-events on`** が必要です
  （無いと常に「フォーカス中」とみなされて通知されません。その場合は `only_when_unfocused = false`）
- tmux でベルを使うときは `monitor-bell on`（既定）と、必要に応じて `bell-action any` を設定してください
- 実行中のタスクの完了直後にキューのメッセージで次のタスクが始まる場合、その完了通知は出しません
- `/plan` の計画が承認待ちになったときは `done` ではなく `approval`（`coagent: approval needed (plan)`）として通知します

### 巻き戻し（/rewind）

プロンプトを送るたびにチェックポイント（その時点の会話の長さ・タイムライン・エージェントの変更状態）を記録し、
セッションと一緒に保存します。`/rewind` または `:CoagentRewind` で過去のプロンプトを選び、巻き戻す範囲を選びます。

| 選択肢 | 動作 |
|---|---|
| コード + 会話 | そのプロンプト以降の会話を削除し、以降にエージェントが変更したファイルをそのプロンプト時点の内容に戻す |
| 会話のみ | 会話だけ削除。ファイルはそのまま |
| コードのみ | ファイルだけ戻し、会話は残す（次のプロンプトに「ファイルが巻き戻された、読み直すこと」という注記を付けてモデルに伝える） |

- 会話を巻き戻すと、そのプロンプトの文面が入力欄に戻ります（編集して送り直せます）。
  `/compact` の要約・圧縮境界が切った位置より後を指していればリセットされます
- 戻すのは**そのプロンプト以降にエージェントが書き込んだファイルだけ**です。各ファイルは「そのプロンプト以降でエージェントが
  最初に書き込む直前の内容」に戻るので、その間にユーザーが加えた編集は残ります
- エージェントの最後の書込み以降にエージェント外で変更されたファイルがあれば、`:CoagentRevert` と同様に確認します
  （そのファイルを飛ばして自分の編集を残す / 編集を破棄して戻す / 中止）
- インライン編集（`:CoagentInline`）を適用するたびにもチェックポイントを作ります。これを選ぶと入力欄には何も戻らず、
  コードはインライン編集の直前に戻ります
- 対象ファイルに未保存のバッファがあれば何も変更せずに中止します（未保存の内容が記録済みのインライン編集の結果そのもの
  なら、そのバッファを書き換えて戻します）。エージェントの作業中は実行できません（`<C-c>` で停止してから）

### AI が編集したファイルの整形（/format）

ALEFix のように、エージェントが書き込んだファイルを conform.nvim（無ければ LSP）で整形します。
**既定では自動整形しません**（`format_after_edit = false`）。会社のコードで無関係な差分を出さないよう、
自動にする場合も「AI が変更した行だけ」を選べます。

| 設定 | 動作 |
|---|---|
| `format_after_edit = false`（既定） | 自動整形しない。`/format` / `:CoagentFormat` で手動整形 |
| `format_after_edit = 'changed'` | `write_file` / `edit_file` の成功後、エージェントが変更した行の範囲だけを整形 |
| `format_after_edit = 'file'` | 編集のたびにファイル全体を整形 |
| `format = { timeout_ms = 2000, filetypes = nil }` | 整形のタイムアウト。`filetypes = { 'python' }` で対象の filetype を限定 |

- **手動**: `/format [changed|file]` または `:CoagentFormat [changed|file]` で、このセッションでエージェントが変更した
  ファイルをまとめて整形します（既定 `changed`）。結果（整形したファイルと行数、整形不要、スキップと理由）をタイムラインに表示。
  エージェントの作業中は実行できません
- **整形ツール**: conform.nvim があれば `require('conform').format({ lsp_format = 'fallback', range = ... })`
  （`formatters_by_ft` の設定がそのまま使われます。lazy.nvim の遅延読み込みでも `require` 時に読み込まれます）。
  無ければ整形に対応した LSP クライアント（`vim.lsp.buf.format`）。どちらも無ければ何もしません（エラーにしない）
- **`changed` の範囲**: エージェント作業前の内容（ベースライン）との diff から変更行を求め、範囲ごとに整形します。
  conform は範囲非対応の整形ツール（`ruff_fix` など）でもファイル全体を整形した結果のうち**範囲に重なる hunk だけ**を適用します。
  範囲整形に対応していない LSP しか無い場合は、注記を出してスキップします（ファイル全体には広げません）
- **安全性**: 未保存の変更があるバッファのファイル、保護ファイル（`auto.protected_globs`）、ワークスペース外、
  エージェントの最後の書込み以降にエージェント外で変更されたファイルは整形しません。開いている未変更バッファは
  そのまま使い（整形後は保存済みの状態）、開いていなければ非表示のバッファに読み込んで整形後に閉じます
- **巻き戻し**: 整形結果はエージェントの変更として記録されるので、diff・`/review`・`:CoagentRevert`・`/rewind` に含まれます。
  ベースラインは作業前の内容のままなので、巻き戻すと整形も含めて元に戻ります
- **モデルへの通知**: 自動整形した場合はツール結果に
  `Note: the file was auto-formatted (N lines changed); re-read before further edits.` を付けます
  （古い内容で `edit_file` が失敗しないように読み直しを促す）
- **承認**: 整形に追加の承認は求めません。編集自体はユーザーが承認済みで、整形はローカルで決定的な処理（自分の整形設定）だからです

conform.nvim + ruff の例（保存時の自動整形はせず、手動の `<leader>cf` / `:Format` だけ使う設定と併用できます）:

```lua
-- conform.nvim（:MasonInstall ruff で ruff を入れる。pyproject.toml の設定が使われる）
require('conform').setup({
  formatters_by_ft = {
    python = { 'ruff_fix', 'ruff_organize_imports', 'ruff_format' },
    lua = { 'stylua' },
  },
  default_format_opts = { lsp_format = 'fallback' },
  -- format_on_save は設定しない
})

require('coagent').setup({
  format_after_edit = false,      -- 既定: 自動整形なし。必要なときに /format
  -- format_after_edit = 'changed', -- AI が変更した行だけを編集のたびに整形
  format = { filetypes = { 'python' } },
})
```

ruff が未インストールなら conform はその整形ツールを使えないので、整形は行われません（スキップ）。

### 編集後の新しい診断

`write_file` / `edit_file` が成功すると（自動整形が有効ならその後に）、言語サーバーの診断を少し待ち、
**その編集で新たに出た診断だけ**をツール結果に付けます:

```text
Edited app/models.py (+3 -1)
Diagnostics after this edit (new):
app/models.py:42:12 [Pyright] "user_id" is not defined
```

タイムラインのツール行にも件数を表示します（`Edit app/models.py  +3 -1  1 new error`）。

| 設定 | 動作 |
|---|---|
| `enabled = true` | 既定で有効。`false`（または `diagnostics_after_edit = false`）で無効 |
| `min_severity = 'error'` | `'warn'` で警告も報告（`warning:` を付けて表示） |
| `timeout_ms = 1500` | 新しい内容に対するサーバーの報告を待つ時間。間に合わなければ何も付けない（起動直後のサーバーではそのファイルの最初の編集を取りこぼすことがあります） |
| `max_items = 10`、`max_bytes = 2000` | 付ける量の上限（超えた分は `[N more not shown]`） |

- **新しいものだけ**: 書込み前にファイルが Neovim で開かれていれば、その時点の診断を控えておき、メッセージ + source + code で
  比較します（行番号は編集でずれるので無視）。開かれていなかった場合（比較対象なし）は、エージェントが変更した行の診断だけを
  報告します（新規ファイルなら全部）。以前からあるエラーを繰り返し送ることはありません
- **問題が無ければコストゼロ**: 新しい診断が無い、言語サーバーが無い、`timeout_ms` 内に報告が無い、のいずれでも何も付けません。
  全体の一覧が必要ならモデルは従来どおり `diagnostics` ツールを呼べます
- **仕組み**: 必要ならファイルを一覧に出ない非表示バッファに読み込み（LSP ツールと同じ方法）、普段の自動起動でサーバーを
  接続させます。開いている未変更バッファは読み直してサーバーに新しい内容を渡します。待機は `DiagnosticChanged` で起こされ、
  タスクのコルーチンを中断するだけなので UI は止まりません。filetype の無いファイルは対象外で、サーバーが接続しなかった
  非表示バッファは閉じます
- **安全性**: バッファは一切変更しません。未保存の変更があるファイルへの書込みは従来どおり書込み前に拒否します。
  追加のリクエストやトークンは付けた行の分だけです

```lua
require('coagent').setup({
  diagnostics_after_edit = { min_severity = 'warn', timeout_ms = 2500 }, -- 遅いサーバー / 警告も含める
})
```

### プロンプトテンプレート

よく使う依頼は `/名前 [追加の指示]` で送れます（CopilotChat の `/Explain` などに相当）。テンプレートの文面が入力の前に付き、
Visual 選択から起動したときは `#selection`、それ以外は `#buffer` が自動で添付されます（入力に `#file:` や `@path` などの
参照があれば追加しません）。

| テンプレート | 内容 | 権限 |
|---|---|---|
| `/explain` | コードの説明 | **読み取り専用** |
| `/codereview` | コードレビュー（問題点を重要度順に path:line 付きで） | **読み取り専用** |
| `/fix` | 問題の原因を特定して最小限の修正、検証 | 現在のモード |
| `/optimize` | 動作を変えずに性能・可読性を改善 | 現在のモード |
| `/docs` | ドキュメントコメントを追加 | 現在のモード |
| `/tests` | テストを書いて実行 | 現在のモード |
| `/commit` | ステージ済み変更（`#gitdiff:staged`）のコミットメッセージ作成（`git commit` はしない） | **読み取り専用** |

- `/codereview` は指定したコード（選択範囲・バッファ）をエージェントのツールでレビューします。**diff**（エージェントの
  変更・未コミットの変更・ブランチ・コミット）を 1 回のリクエストでレビューするには `/review`（次の節）を使います
- 読み取り専用のテンプレートは**そのタスクだけ** read/search ツールに制限します（winbar に `read-only (task)`）。
  タスクが終われば元のモードに戻ります。テンプレートが権限を上げることはありません（`mode = 'auto'` などは無視して警告）
- `:'<,'>CoagentPrompt explain 境界条件に注目` や `:Coagent /explain` でも実行できます（`:CoagentPrompt` は名前を補完、
  引数なしなら一覧から選択）。範囲付き `:Coagent` で入力欄に入る `#selection ` の後に `/explain` と書いても動きます
- 未知のテンプレート名はエラー表示のみで、モデルには送られません

独自テンプレートは設定の `prompts` で定義します（リポジトリ内のファイルからは定義できません）:

```lua
require('coagent').setup({
  prompts = {
    Summarize = { prompt = 'このコードの要点を 3 行でまとめて。', mode = 'readonly', description = '3 行要約' },
    Explain = { prompt = '日本語で説明して。ファイルは変更しないこと。', mode = 'readonly' }, -- 組み込みを上書き
    Tests = false, -- 組み込みを無効化
  },
})
```

名前は大文字小文字を区別せず、小文字のスラッシュコマンド（`/summarize`）になります。組み込みのスラッシュコマンド
（`/review` など）と同名のテンプレートは `:CoagentPrompt` からのみ使えます。`context = false` で `#selection` / `#buffer`
の自動添付を止められます。

### diff のコードレビュー（/review）

```
/review                          " このセッションのエージェントの変更（なければ未コミットの変更）
/review uncommitted              " 作業ツリーと HEAD の差分（未追跡ファイルも含む）
/review staged
/review base main                " main から分かれてからの変更（未コミットの変更も含む）
/review commit HEAD~1
/review uncommitted データ分割を重点的に -- src/data.py src/train.py
/review fix                      " 指摘をすべてエージェントに渡す。/review fix 1 3 でその番号だけ
```

ツールなしの 1 回のリクエストです（`review.model`、なければ `roles.strong_model`、なければ選択中のモデル）。レビュー役には
新しい版の行番号を振った diff（報告される行番号が正確になる）、プロジェクトの指示ファイル（AGENTS.md など）、焦点を渡し、
**その変更で入った、作者が直したいと思うバグ**だけを報告させます。1 つの欠陥・1 か所で、どんな入力や状況で問題になるかを
示せるものに限ります。スタイル・命名・ドキュメントは、バグを隠しているかプロジェクトの指示に反する場合を除き対象外です。
指摘ごとに優先度 **P0〜P3**・確信度・短い行範囲が付き、最後に変更全体の判定（correct / incorrect）が付きます。

- 指摘はタイムラインと **quickfix リスト**に入ります（`:copen`、`:cnext`。`review.open_quickfix = true` で自動で開く）
- `/review fix [番号 ...]` は指摘を通常のタスクとしてエージェントに渡します。エージェントは指摘ごとにまずコードで確かめ、
  本当の問題だけを直し、問題でなかったものはそう報告します
- 保護ファイル（`auto.protected_globs`: `.env`、鍵など）は送信対象から外します。`review.max_untracked_bytes` を超える
  未追跡ファイルとバイナリも外します。`review.max_diff_bytes`（160 KB）を超える diff は大きいファイルを示して断るので、
  `-- パス` で絞ってください
- トークン: diff（変更の前後に `review.context_lines` = 8 行）と指示ファイルを 1 回分。送信前の通知にサイズと入力
  トークンの見積もりを表示します
- 指摘の言語は `review.language`、なければ焦点の言語、なければ変更内のコメントの言語です

### Agent Skills

[Agent Skills](https://agentskills.io) を読み込めます。`SKILL.md`（YAML フロントマター + Markdown の手順）と参考資料や
スクリプトを入れたフォルダで、Claude Code や VS Code Copilot と同じ形式です。コミュニティのスキルはフォルダを
コピーするだけで使えます。

```
~/.config/coagent/skills/          自分のスキル（skills.paths）
  commit-style/
    SKILL.md
    reference.md
<repo>/.github/skills/ .claude/skills/ .agents/skills/   リポジトリのスキル（skills.repo = true）
```

```markdown
---
name: commit-style
description: Write commit messages in this team's style. Use when asked to write or review a commit message.
allowed-tools: Read, Grep, Bash   # 任意。ツールを「絞る」ことしかできない（下記）
---
# Commit style
1. Read reference.md ...
```

仕組み（段階的な読み込み、キャッシュに優しい）:

1. システムプロンプトには有効なスキルごとに `- name: description` だけを載せます（名前順、最大 `max_listed` 件、
   説明は `max_description` バイトまで）。この一覧はタスクの間は変わらないので、毎ステップでプロンプトキャッシュが効きます
2. タスクが説明に合うと、モデルが `use_skill(name)` を呼びます（タイムラインに `skill: <name>`）。SKILL.md の本文と、
   スキル内のほかのファイル一覧が返ります
3. 手順が必要とするときだけ、モデルが `read_file` でそれらのファイルを読みます。**自分の**スキルのファイルは
   ワークスペース外でも承認なしで読めます（読み取り専用。`.env` などの保護対象は従来どおり確認）。書き込みは
   ワークスペース外のパスと同じく拒否されます

信頼と安全性:

- **自分のスキル**（`skills.paths`）は設定と同じく信頼します。**リポジトリのスキル**は信頼しません。`AGENTS.md` と同じ
  低優先度の参考情報で、権限・モデル・モードを変えられないことをモデルに伝えます（一覧では `(repo)`、読み込み時は
  `UNTRUSTED`）。ワークスペース外へのシンボリックリンクになっているリポジトリのスキルは無視します
- フロントマターで変えられるものはありません。読むのは `name`・`description`・`allowed-tools` だけです。`allowed-tools`
  （`Read`・`Edit`・`Bash(git log:*)` など Claude Code の名前、または coagent のツール名）は、スキルを読み込んだ後の
  そのタスクのファイル変更・コマンド系ツールを**絞る**だけです。読み取り・検索は使えたままで、事前承認にはなりません
- スキル内のスクリプトを coagent が実行することはありません。モデルが `run_command` で実行する場合は、ほかのコマンドと
  同じく承認が必要です。`auto` モードでも、スキルのフォルダを参照するコマンドは自動承認されません
- 同じ名前のスキルがあるときは先に見つかったものが優先です（自分のフォルダ → `.github` → `.claude` → `.agents`）。
  スキップしたものや壊れた `SKILL.md` は `/skills` に表示されます

`/skills` はすべてのスキルを読み込み元のパスと `user` / `repo` 付きで表示し、選んだスキルをこのセッションだけ有効 /
無効にします（セッションと一緒に保存。次のタスクから反映）。`/skills disable <name>`・`/skills enable <name>`・
`/skills reload`（再スキャン）・`:CoagentSkills` も使えます。`/skill <name> [task]` はスキルを最初からタスクの
メッセージに読み込みます（そのタスクのツール一覧も `allowed-tools` で絞られます）。

**使い方からスキルを作る（`/skills extract [user|repo] [焦点]`）**。1 回のリクエスト（`skills.extract_model`、なければ
`ledger.capture_model`、次に `roles.strong_model`、次に選択中のモデル）で、このセッションの会話とこのプロジェクトの直近の保存済み
セッション、プロジェクト台帳（目標・実験手法・決定・知見）、実験ログ、すでにあるスキルを読み、繰り返し出てくる手順（GPU サーバーでの
学習、評価と図の作成、データの前処理など）を SKILL.md の下書きにします。実際に使ったコマンド・ファイル・パラメータ、うまくいったかの
確かめ方、知見に記録された落とし穴を入れます。すでにスキルがある手順は、重複させずにそのスキルの更新案にします。**何も保存しません**:
下書き（最大 `skills.extract_max` = 5 件）は新しいタブに、保存先のパス（自分用のスキルフォルダ、`repo` なら `<repo>/.agents/skills/`）で
未保存のまま開きます。`:w` で保存（フォルダも作成し、スキルを読み直し）、`:q!` で破棄。焦点を書くと対象を絞れます
（`/skills extract 評価と図の作成`）。返事の JSON が崩れていても、よくある崩れ（Markdown 内の生の改行や余分な `\`、
末尾のカンマ、前後の文章）なら読み取ります。読めない返事や、長すぎて途中で切れた返事（焦点を絞ってやり直してください）は、
使ったトークンが無駄にならないよう保存しないタブで開きます。

### 実験ログ（/exp）

ML の作業（PyTorch の学習・評価、データ分析）向けに、実行とメトリクスをローカルに記録します。リクエストを使わずに
実行どうしを比べたり、Web チャットやエージェントに渡したりできます。

**記録されるもの。** `run_command` / `start_process` で実行されたコマンドは、次のいずれかで記録します。

1. **エージェントが印を付けた**: 両ツールは `experiment = true`（と任意の短い `name`）を受け取り、システムプロンプトは
   学習・評価の実行には必ず付けるよう指示します。`bash scripts/run.sh`・`python -m pkg.train`・`make sweep`・Hydra の
   ランチャーなど、入口の名前は問いません
2. **プロジェクト台帳の入口コマンドで始まる**: `overview.md` の「How to run」にあるバッククォートのコマンド（`/ledger init`
   が書き、自分で編集もできます）を前方一致のパターンにします。プログラムと入口のスクリプトまたはモジュール
   （`bash scripts/run.sh`・`python -m vision.train`・`torchrun … -m vision.train`・`accelerate launch finetune.py`）
   で照合するので、ほかの引数が違っても一致します。セットアップ・テスト・ツールのコマンド（`pip install`・`pytest`・
   `make test`・`tensorboard`）は除きます。台帳が変わるたびに読み直します（`experiments.from_ledger`）
3. **`experiments.commands` に合う**（Lua パターン、追加分。既定は `python … *train*.py`・`*eval*.py`・`*test*.py`・
   `python -m …train` / `…eval`、ランチャーの `torchrun`・`accelerate launch`・`deepspeed`・
   `python -m torch.distributed.run` / `accelerate.commands.launch`）

`experiments.exclude`（`pytest`・`unittest`）に合うものは、エージェントが印を付けない限り記録しません。
`/exp run <command>` で自分で実行したものは常に記録します。1 回の実行ごとに:

- id・時刻・コマンド・cwd・実行元（`agent`・`agent:bg`・`user`）、実行名と認識した方法
- git の HEAD とブランチ、`git diff HEAD` の短いハッシュ（差分本体は `max_diff_bytes` まで）、変更ファイル
  （`+追加 -削除`）、未追跡ファイル名
- 実行時間・終了コード（`ok` / `exit N` / `killed` / `timeout`）・出力の末尾
- コマンドラインの設定値: `--lr 1e-3`・`--epochs=10`・`--amp`・`LR=0.1 python …`・Hydra 形式の `model.lr=0.01`
- メトリクス: `experiments.metrics` の名前（loss, val_loss, acc, accuracy, f1, auc, mae, rmse, epoch, lr）の
  `key=value` と `key: value`。`train` / `val` / `valid` / `test` / `eval` の接頭辞つき（`val_acc`・`train/loss`・
  `test-f1`）も対象。JSON オブジェクトの出力行（`{"epoch": 3, "val_auc": 0.91}`）の数値、独自の `patterns` も読みます。
  **キーごとに最後の値**を採るので、最終エポックの値が残ります
- 実行が書き出したメトリクスファイル: `experiments.log_files`（実行時の cwd からの glob。例
  `lightning_logs/*/metrics.csv`・`outputs/**/metrics.json`）。実行中に更新されたファイルのみ、パターンごとに最新の 1 つ。
  CSV/TSV（数値列ごとに最後の値）、JSON（オブジェクトまたはオブジェクトの配列）、JSONL に対応

フォアグラウンドの実行はコマンド終了時に記録します（モデルが受け取る結果の末尾に
`[experiment #12 recorded: val_acc=0.912 (best 0.921 #9), loss=0.31 (best)]` が付きます）。バックグラウンドの実行
（`start_process`・`/exp run`）はプロセス終了時に記録し、パネルにお知らせを出します。

**長い実行は放っておける。** `run_command` は `commands.max_timeout_ms`（15 分）で打ち切られます。それより長くかかり
うる学習・評価では、エージェントは `start_process`（`experiment = true`）のあとに `wait_process(id, until, timeout_ms)`
を呼びます。これは**ツールの中で**、プロセスが終わるまで（`until = "exit"`、既定）、新しい出力に Lua パターン
（`"Epoch 5/"`）が現れるまで、または実験の実行なら見守りのチェックポイントまで待ちます（下の「見守られる実行」）。
待っている間は:

- モデルへのリクエストは発生しません（`read_process_output` でのポーリングはプロンプトで禁止）。どれだけ長く
  待ってもトークンは増えません
- タイムラインの項目に経過時間と最後の出力行を表示します（`12m03s · Epoch 7/50 loss=0.41`。`\r` の進捗バーも可）
- 待ち時間は `limits.max_duration_ms` に数えません（承認待ちと同じ）
- `<C-c>` / `:CoagentStop` はタスクと実行を止めます。`p` / `:CoagentPause` は待つのをやめるだけで、実行は続き、
  タスクは一時停止します（`/resume` で再開するとエージェントがまた `wait_process` を呼びます）

結果には終了コード、新しい出力の末尾、実験のメトリクス行が入るので、エージェントはすぐに報告・比較できます。
承認は変わりません: `start_process` は supervised では `run_command` と同じく確認し、`wait_process` は何も変えないので
確認しません。

**見守られる実行（固定の時間制限なし）。** 決まった寿命の代わりに、学習ログを見てモデルが続けるか止めるかを決めます。
実験の実行中は、読み取ったメトリクスをステップ・エポックごとの**系列**として保持します（メモリ上と、実験エントリに
上限つき（メトリクスあたり `max_points` 点）で保存。後の実行と同じエポックで比べるため）。`wait_process` は次の
**チェックポイント**でだけモデルに戻ります:

- 間隔（`check_every_ms`、既定は `experiments.monitor.interval_ms` = 20 分）が過ぎて、**かつ**新しいメトリクスが出た
- **異常**を決定的に検出した（それぞれ 1 回だけ報告）: loss の NaN/Inf、loss が直近の最小値の `divergence_factor`（3）倍を
  超えた、`CUDA out of memory`、Python の traceback、`stall_ms`（30 分）新しい出力がない（`on_events = false` でその回だけ無効）
- プロセスが終了した

チェックポイントの結果はコンパクトです: 戻った理由（間隔・異常）、経過時間、進捗と **ETA**（`Epoch 3/10`・
`step 1200/50000`・tqdm のバー、コマンドラインの `--epochs` から）、メトリクスごとの推移 1 行（直近 5 点、それまでの
ベストとその位置、ベストからの点数、エポック／1k ステップあたりの傾き、NaN/Inf）、**同じエポック・ステップでの過去の
ベストの実行**との参考比較（「At epoch 4: this run 0.80, #7 0.84 -> worse by 0.04 (4.8%)」）、出力の
最後の 20 行、そして「wait_process をもう一度呼んで続けるか、stop_process で理由をつけて止めるか決める」の指示。
既定のシステムプロンプトは、NaN・発散、エラーや traceback、台帳の目標達成、またはユーザーが明示した停止条件の
いずれかなら止め、単なる指標の揺れや過去ベストとの差だけでは止めないよう指示し、常に理由を述べさせます（性能ベースの
早期打ち切りを使いたいときだけ `patience` や `worse_margin` を設定できます）。`stop_process(id, reason)` は
`stopped by agent: <理由>` を `/exp` のメモと台帳（`subtasks.md`）に記録し、パネルにお知らせを出して `'stopped'` の
通知（`notify.on`）を送ります。エージェント自身の実行を止めるのに承認は不要です（従来どおり）。

- **上限:** 見守りが有効な間、実験の実行に寿命の上限はありません（それ以外のプロセスには `background.max_lifetime_ms`
  がそのまま効きます）。`experiments.monitor.max_hours` は任意の絶対的な安全網です（既定なし）。
  `experiments.monitor.enabled = false` にすると、実験の実行にも `background.max_lifetime_ms` が戻り、`wait_process` は
  従来どおり終了まで待ちます。
- **コスト（トークン）:** 待っている間はトークンを使いません。チェックポイントごとに、それまでの会話の入力トークン
  （ほとんどはプロンプトキャッシュから）とチェックポイント分の新しい入力 1〜3k トークン程度、短い応答がかかります。
  間隔 20 分で 10 時間の実行ならチェックポイントは 30 回ほど。`interval_ms` を長くすればトークンが減り、短くすれば
  早く反応します（異常はどのみちすぐ戻ります）。チェックポイントの分もタスクのトークン使用量に表示されます。
- **ステップ:** チェックポイントへの応答は 1 つの待ちの連鎖に属し、`limits.max_steps` では 1 ステップと数えます。
  チェックポイントで戻った `wait_process` は `max_tool_calls` に数えず、その時間も `max_duration_ms` に含めないので、
  何日もかかる実行でもタスクは一時停止しません（それでも上限で一時停止したら、`/resume` で新しいカウンタのまま再開し、
  エージェントがまた `wait_process` を呼びます。その間も学習は続きます）。
- **自分で始めた実行:** `/exp watch [id]` は実行中の `/exp run` のプロセスをエージェントに渡します。同じルールで見守る
  タスクが始まり、理由をつけて止めることもあります。`/exp unwatch [id]` はプロセスを止めずに見守りだけを終えます
  （待っている `wait_process` は戻り、エージェントはもう待つことも止めることもできません）。`/exp watch` しない限り、
  あなたが始めた実行をエージェントは止められません。

**保存先。** `stdpath('state')/coagent/experiments/<project>-<hash>.jsonl`。リポジトリの外で、ディレクトリ 0700・
ファイル 0600、秘密情報はセッションファイルと同じくマスクします。追記型のファイルで（自動で詰め直し）、最大
`max_entries` 件です。

**表示**（すべてローカル。モデルへのリクエストなし）:

| コマンド | 内容 |
|---|---|
| `/exp` | スクラッチバッファに表: id・時刻・状態・時間・短いコマンド・主なメトリクスを `値 Δ前回/Δベスト`（`*` = ベストの実行）・最新のメモ。`<CR>` 詳細、`D` 前回との差分、`c` 比較をコピー、`R` 再表示、`q` 閉じる |
| `/exp show <id>` | 詳細（Markdown）: コマンド・cwd・git・設定値・メトリクスとベスト値・メモ・変更ファイル・記録した差分・出力の末尾 |
| `/exp diff <a> [b]` | 2 つの実行で記録した差分どうしの違い（id が 1 つなら直前の実行と比較）。HEAD が動いていればコミット分の `git diff --stat` も表示 |
| `/exp note <id> <text>` | 実行にメモを追加（「dropout 0.3、augmentation あり」など） |
| `/exp compare [ids]` | コンパクトな Markdown の比較を `+` レジスタへ（クリップボードがなければ無名レジスタ）: メトリクス（ベストは太字）と実行ごとに違う設定値の表、共通の設定値、コマンド、実行ごとのコードの要約（`same code as #7`・変更ファイル）、メモ。id なしなら直近 `compare_runs` 件＋ベストの実行 |
| `/exp run <command>` | コマンドをバックグラウンドで実行し、`experiments.commands` に合わなくても記録。承認は通常どおり（supervised では確認、read-only では拒否） |
| `/exp watch [id]` | 実行中の `/exp run`（実験 id かプロセス id。1 つだけなら省略可）をエージェントに渡し、タスクとして見守らせる（チェックポイント、理由つきの停止）。エージェントが空いているときのみ |
| `/exp unwatch [id]` | エージェントの見守りを終える（id なしなら見守り中のすべて）。プロセスは動き続ける |

「ベスト」は大きいほど良いとみなします。`lower_is_better` の名前（loss, mae, rmse, mse, error, perplexity など）は小さい
ほど良く、`neutral` の名前（epoch, lr, step など）は前回との差だけを表示します。`:CoagentExp …` は `/exp …` と同じです。

**エージェントから。** 読み取り専用の `experiments` ツールが、コンパクトな表（query なし）、1 件の詳細（`"12"`。差分
本体は含めない）、比較（`"compare"` や `"3 7"`）、コマンドやメモに文字列を含む実行を返します。「ベストの実行より
val_acc を上げて」のようなタスクを、何も再実行せずに始められます。

**Web チャットと組み合わせる流れ。** `/exp run python train.py --lr 3e-4` で学習を実行（またはエージェントに実行させる）
→ メモを追加 → `/exp compare` → Microsoft 365 Copilot などのチャットに貼って次の変更を検討 → 決めた具体的な変更を
coagent に指示。

### バックグラウンドプロセスを見る（学習の実行）

エージェントが `start_process`（と `/exp run`）で起動したプロセスはバックグラウンドで動き続けます。見る方法は 3 つ:

- **`gp`**（パネル、または入力欄の Normal mode）: 実行中のプロセスの出力を開きます。複数動いていれば選択、
  何も動いていなければ最後に終わったものを開きます。`start_process` の項目で `<CR>`、`:CoagentProcesses` /
  `/processes` →「Show output」でも同じ下部パネルが開きます。
- **ターミナルと同じ表示**（既定、`background.view = 'terminal'`）: 出力は、そのプロセスのログを追記に合わせて流し込む
  Neovim のターミナルで開きます。色・tqdm のバー・`\r` やカーソル移動による更新が、自分でコマンドを実行したときと
  同じように表示されます。バックグラウンドのプロセスには `PYTHONUNBUFFERED=1`・`FORCE_COLOR=1`・
  `TERM=xterm-256color`・`COLUMNS=160`（`background.env`）を渡すので、Python の出力がまとめて遅れて届くことがなく、
  プログレスバーの幅も保たれます。`q` で閉じます（プロセスは動き続けます）
- **テキスト表示**（`background.view = 'text'`、短いコマンド）はターミナルと同じように行を表示します: `\r` で再描画される
  tqdm のプログレスバーは何千行にもならず、現在の状態の 1 行です。出力が届く間は **末尾を追いかけ**（ヘッダーに `[follow]`）、上へ移動・スクロールすると
  止まります（`[paused]`）。`G` か `f` で再開（`f` は切り替え、`q` で閉じる）。
- **プロセスごとのログファイル**（生の出力すべて）: git リポジトリでは `.coagent/logs/<id>-<日付>-<時刻>.log`
  （`.coagent/` はこのクローンだけで git から除外され、エージェントの一覧・検索の対象外で、書き込みもできません）、
  それ以外では `stdpath('state')/coagent/logs/<プロジェクト>-<hash>/`（または `background.log_dir`）。パスはツール項目、
  出力パネル、`:CoagentProcesses` に表示されます。`:CoagentProcesses` には「Open log in a split」
  （`:split +$ <log>`、`autoread` 付き）と「Copy tail -f command」もあります。tmux の別ペインで学習を追うには:

  ```sh
  tail -f .coagent/logs/bg1-20261016-221530.log
  ```

  ログは生のバイト列（`\r` の再描画や色も含む）なので、`tail -f` や `less -R` でターミナルと同じに見えます。
  `background.max_log_bytes`（50 MB）に達したログは注記付きで 1 回ローテーションされます（`<name>.log.1` に直前の部分。
  1 回の実行で最大その 2 倍。ローテーションをまたいで追うなら `tail -F`）。ログはプロセス終了後も残り、新しい
  `background.keep_logs`（50）件の実行分だけ保持されます（実行中のものは消しません）。`background.log_files = false`
  で無効。自分のターミナル（`:CoagentTerminal`、ワークスペース共有）で起動したプロセスはそちらが書くログをそのまま使います。

モデルが見るものも同じ行の扱いです: `read_process_output`、`wait_process` の末尾、チェックポイントの末尾には
プログレスバーが最後の状態で 1 回だけ入ります（秘密情報のマスクはこれまで通り）。指標も各行の最終状態から読むので、
tqdm の postfix の `loss=0.41` は終わったバーごとに 1 回数えられます。再描画中のバーからは進捗 / ETA と異常
（`loss=nan`）をその場で読み、指標の点は最短 `experiments.monitor.bar_sample_ms`（60 秒）ごとに取るので、長いエポックでも
チェックポイントに届きます。

### プロジェクト台帳（/ledger）

長いチャットは遅くなり、前のことを忘れます。台帳（ledger）は、プロジェクトで進行中の作業についての唯一の情報源です。
コードが何をしているか、何を目指しているか、実験をどう進めているか、何をなぜ決めたか、何が分かったか、各サブタスクで
何をしたか、いまどこにいるか — を coagent がセッションをまたいで保つので、新しいタスクも（サブタスクを任せる別の
チャットも）全体像から始められます。

**ファイル**。安定した `## ` 見出しを持つ普通の Markdown です。あなたが編集し、coagent が更新します。

| ファイル | 内容 | 書くのは |
|---|---|---|
| `overview.md` | 目的、ディレクトリ構成、各ファイルの役割、データの流れ（dataset → dataloader → model → loss / optimizer → 学習ループ → 評価 → 出力）、設定とハイパーパラメータ、実行方法、出力と指標 | `/ledger init`、`/ledger refresh` |
| `goals.md` | 現在の目標、目標指標、制約 | あなた（書き換えません） |
| `status.md` | 現状、これまでの最良結果、未解決の課題、次の一手 | 更新のたびに書き直し |
| `methods.md` | 実験のやり方: Data（データ）、Data loading（読み込み）、Preprocessing（前処理）、Model and training（モデルと学習）、Evaluation（評価）、Visualization（可視化）、Conventions（決まりごと）。ファイル・関数・コマンド・パラメータ・指標の定義・図を具体的に | `/ledger capture`、更新（タスクが変えた節だけ）、エージェントの `ledger` ツール、あなた |
| `decisions.md` | 追記のみ: `### D-<n> · <日付> · <題>` と決定内容・理由・退けた案・出どころ | 更新、`/ledger capture`、`/ledger decision` |
| `findings.md` | 追記のみ: `### F-<n> · <日付> · <題>` と知見・根拠・出どころ。うまくいったこと、いかなかったことと理由、検証した仮説、落とし穴 | 更新、`/ledger capture`、`/ledger finding`、エージェント |
| `subtasks.md` | 追記のみ: `### S-<n> · <日付> · <種類> · <題>`（種類は `local` / `delegated` / `experiment` / `note`）と依頼・結果・変更ファイル・結末 | 更新、`/ledger note` |

**保存先**。`stdpath('state')/coagent/ledger/<project>-<hash>/` — リポジトリの外、ディレクトリ 0700、ファイル 0600
（書き込みのたびに戻します）。`ledger.dir_in_repo = '.coagent/ledger'` にするとリポジトリ内に置きます。その場合は
`.gitignore` に `.coagent/` を加えるか、チームで共有するならコミットしてください（モデルが書いた文が git に入ります）。

**リクエスト**（それ以外はすべてローカル）:

| いつ | リクエスト | 内容 |
|---|---|---|
| `/ledger init` | 1 回、ツールなし | ディレクトリ構成と中核ファイル（README、pyproject / requirements、`train*.py`、model / dataset / loss / config 系、設定ファイルなど）を coagent 自身が読み（品質優先: 合計 `init_max_bytes` = 160 KB まで、1 ファイル `max_file_bytes` まで。`.env` などの保護ファイルとバイナリは送らず、秘密情報はマスク）、モデルが `overview.md` を書きます。概要がバッククォートで挙げたファイルは指紋（sha256 + mtime）を記録します |
| `/ledger refresh` | 1 回、古くなったときだけ | 概要に載っているファイルが変わった・消えたとき（次のタスク開始時に一度だけ `Ledger overview is stale: 2 files it lists changed (...)` と警告）。現在の概要と変わったファイルを渡します。`/ledger refresh!` は変化がなくても作り直します |
| `/ledger capture` | 1 回、ツールなし | **すでにある材料から、残すべきことを読み取ります**。coagent が、このセッションの会話（プロンプトと回答は全文、ツール呼び出しは 1 行、コマンド出力は末尾）、このプロジェクトの直近の保存済みセッション（`capture_sessions` = 5 件）、データの読み込み・前処理・評価・図を書いていそうなコード・ドキュメント・ノートブック（`data`・`loader`・`transform`・`eval`・`metric`・`plot` などの名前、`.ipynb` は出力を除いたセル。合計 `capture_max_bytes` = 120 KB まで、秘密情報はマスク、保護ファイルは送らない）を集めます。モデル（`capture_model`、なければ `roles.strong_model`、なければ選択中のモデル）が `methods.md`、`goals.md` のまだ空の節、まだ記録されていない決定と知見、状況を書きます。送る前に入力の大きさと推定トークン数を表示します |
| タスク完了・外部結果の取り込み・バックグラウンド実験の終了後 | 小さな 1 回、ツールなし | `ledger.auto_update = true` のとき。サブタスクの記録、本当に決めたこと・分かったことがあれば決定と知見、タスクが確立・変更した `methods.md` の節、`status.md` の書き直し。変更ファイルと結末はモデルではなく coagent が書きます。タスク中の実験はそのタスクの記録に含めます。リクエストが失敗したら簡易な記録だけを書き、`status.md` は変えません |

| `auto_capture`（4）回のタスク完了ごと、と `/compact summary` のとき | 1 回、ツールなし、裏で | **作業中の検討内容を整理します**。前回の整理以降の会話（`auto_capture_bytes` = 40 KB まで。新しい会話が `auto_capture_min_bytes` 未満なら送りません）をモデル（`auto_capture_model`、なければ `update_model`、なければ選択中のモデル）に渡し、話し合いで決まったこと・分かったことを残します: 合意した決定（理由と退けた案）、読んだ結果からの知見、`status.md` の「Open issues」（未解決の問い、検討中の仮説、選択肢つきのあなたの判断待ち）と「Next steps」。ファイルは読まず、記録済みのものは重ねて追加せず、サブタスクの記録も書きません。何を残したかを 1 行で知らせます。`/ledger undo` で戻せます |

**台帳は自動で始まります**（`ledger.auto_create = true`）。git リポジトリで最初のタスクが終わると、coagent が台帳を
作り（ひな形だけ、リクエストなし）、一度だけ知らせます。`/ledger` を先に開かなくても上の自動更新が動きます。目標は
`/ledger` で書き、コードの概要は `/ledger init`（1 リクエスト）で作ります。git リポジトリ以外や `auto_create = false` では、
自動更新は台帳ができてから（`/ledger` か `/ledger init` で作成）だけ行います。`auto_update = false` かつ
`auto_capture = 0` なら自動では何も送りません。`/ledger note`・`/ledger decision`・ファイルの直接編集、または
`/ledger update`（直前に終わったタスクを 1 リクエストで記録）を使います。

**コマンド**。

| コマンド | 内容 |
|---|---|
| `/ledger` | `goals.md` と `status.md` を右の分割で開いて編集（台帳がなければ作成）し、状態を表示 |
| `/ledger open <file>` | `overview` / `goals` / `status` / `methods` / `decisions` / `findings` / `subtasks` をその分割で開く |
| `/ledger init` / `refresh[!]` | 概要の生成 / 更新（上記） |
| `/ledger capture [chat\|sessions\|code\|docs\|all] [パス]` | 残すべきことの取り込み（上記）。引数なしは 4 つすべて。`/ledger capture @src/data notebooks/eda.ipynb` はそのファイル・フォルダ（とこのチャット）を読む |
| `/ledger note <text>` | `subtasks.md` に `note` を追記（リクエストなし） |
| `/ledger decision <題> [-- 理由 [-- 退けた案]]` | 決定を追記（リクエストなし） |
| `/ledger finding <題> [-- 根拠]` | 知見を追記（リクエストなし） |
| `/ledger update` | 直前に終わったタスクをいま記録（1 リクエスト。`auto_update = false` 向け） |
| `/ledger review` | あなたが編集した節への保留中の更新: 差分（あなたの文 → 提案）を見せ、適用 / 自分の版を残す / 後で、を選ぶ |
| `/ledger undo` | coagent の直前の書き込み（capture、更新、エージェントのツール、`/ledger finding`）の前の状態に戻す。繰り返し使え、`.history/` に `history_max`（20）個まで保存 |
| `/ledger log [decisions\|findings\|subtasks]` | 上限つきの表示: 直近 `recent`（10）件は全文、それより古いものは 1 件 1 行 |
| `/ledger bundle` | 台帳全体を Markdown で `+` レジスタへ（別のチャットに貼る用） |
| `/ledger info` | 場所、概要の生成日時と鮮度、件数、保留中の更新 |

**あなたの編集が優先**。coagent は書いた節ごとにハッシュを覚えています。文面が違う節はあなたが編集したものとみなし、
上書きしません。更新は `/ledger review` で差分を見て選ぶまで保留されます。バッファで未保存の変更があるファイルにも
書きません（追記は保存後に行います）。開いていて未変更のバッファは書き込み後に読み直します。

**上限つき**。`status.md` は追記せず書き直します。`decisions.md`・`findings.md`・`subtasks.md` は全履歴を残しますが、
表示・バンドル・更新リクエストには直近 N 件と、古いものの 1 行要約だけを含めます。

**エージェントも使う**。エージェントには `ledger` ツールがあります。ファイル全体を読む（タスクには要約しか渡らないため）、
「これを覚えておいて」と言われたとき（または重要なことを確かめたとき）に知見や決定を記録する、`methods.md` の節を 1 つ
書き直す（あなたが編集した節は `/ledger review` 待ちになります）。書くのはリポジトリ外の台帳だけで、どの書き込みも
取り消せます。

**ローカルのタスクには要約（digest）**。タスク開始時に、目標・状況・`methods.md`（各節は `digest_method_bytes` まで）・
直近 `digest_decisions`（5）件の決定と `digest_findings`（8）件の知見（各 1 行）をまとめた要約（最大 `digest_max_bytes`）を、そのタスクの最初のメッセージの末尾に `<project_ledger rev="...">` として、
優先度の低いプロジェクトメモの扱いで付けます。**使われている項目は残ります**: モデルには、頼りにした決定・知見を番号
（`D-3`・`F-12`）で示すよう指示し、あなたのメッセージとモデルの回答に出てきた番号を数えます（`.meta.json`。「F-1 score」は
数えません）。件数が多くて入りきらないときは、新しい半分に加えて、よく参照される古い項目（参照がないまま約 30 日で弱まる）を
載せます。`/ledger info` に参照の多い項目と、一度も参照されていない件数を表示します。プロンプトキャッシュに優しい作り: 変化したときだけ一度入れ（台帳が
変わらなければ再送しません。システムプロンプトは変えません）、途中で台帳が変わってもタスク中のメッセージはどのステップでも
同じバイト列のままです。`ledger.inject = false` で無効。

**委任のために**。`require('coagent').ledger.bundle(opts)` は台帳全体を Markdown で返します（`opts.recent`、全件なら
`opts.full = true`、`opts.include = { 'overview', 'status', ... }`、`opts.experiments = false`、`opts.max_bytes`）。
`ledger.record({ kind = 'delegated', request, result, files, outcome })` で取り込んだ外部の結果を記録し、`ledger.digest()`
は要約ブロックを返します。実験ログに実行があれば、その場所と要約（最良値と直近の実行）も含めます。

**信頼の扱い**。台帳にはモデルが書いた文やリポジトリ由来の文が入ります。あくまで文脈のデータで、権限・モード・モデルは
変えられません。モデルの文は節や記録を追加できず（`#` で始まる行は太字にします）、秘密情報はマスクし、要約は自分の
ブロックを途中で閉じられません。

### 作業の手順リスト（todo）

いくつもの手順がある依頼（コードを変える、実行する、評価する、結果を読んで比べる、次の変更を提案する・試す）では、
エージェントが最初に `todo` ツールで手順を書き、順に片付けます（Claude Code の ToDo リストと同じ考え方）。パネルには
最新の更新の下に一覧を表示し（`[x]` 完了、`[>]` 作業中、`[ ]` 未着手、`[!]` あなた待ち、`[-]` 取りやめ）、winbar には
`todo 2/5` と出ます。

- **途中経過の報告でタスクを終えません。** 未着手の項目を残したままエージェントがターンを終えようとすると、coagent が
  残りの項目に戻します（1 プロンプトにつき `todo.max_nudges` = 2 回まで。1 回ごとにリクエストが 1 回増えます）。
  あなたが必要な項目（あなたにしか決められない判断、認証情報、見つけられない情報）は理由を付けて blocked に、
  不要になった項目は理由を付けて dropped にし、そのうえでまとめとあなたへの質問を返して終わります。
- 一覧はそれを書いたプロンプトのものです。新しいメッセージでは数え直し、`/rewind` でそのプロンプトと一緒に消えます。
  セッションと一緒に保存します。主導役が一覧を持ち、作業役と調査担当にはこのツールを渡しません。
- 依頼にない手順は足しません（実験の節の「依頼が求めるときだけ次の実行を始める」はそのままです）。
  `todo = { enabled = false }` で無効にできます（ツールもプロンプトの節もなし）。

### 繰り返し実行（/loop）

Claude Code の `/loop` と同じく、プロンプト（またはスラッシュコマンド）をいまのセッションで繰り返し実行します。

```text
/loop 30m 学習ログを確認して、ベストの実行と比べ、おかしければ教えて
/loop 2h x6 /ledger capture chat
/loop val_acc が 0.92 を超えるまで学習率の調整を続けて
/loop            状態を表示        /loop now   次の回をすぐ実行        /loop stop   終了
```

- **間隔を指定すると**（`90s`・`30m`・`2h`・`1d`・`1h30m`）、前の回が終わってからその時間がたったら次の回を始めます。
  エージェントは `loop_control` ツールで早めに終えられます（目的を達した、続けても意味がない、など）。
- **間隔を省くと**エージェントが自分でペースを決めます。各回の終わりに `loop_control` を呼び、待っているもの（ジョブの
  進み具合、次のチェックポイント）に合わせた待ち時間で `continue` するか、`stop` します。呼ばなければループは終わるので、
  忘れられたループがトークンを使い続けることはありません。
- `xN` で回数の上限を指定（既定は `loop.max_iterations` = 20）。最短の間隔・待ち時間は `loop.min_interval`（60 秒）、
  自分でペースを決めるときの最長は `loop.max_interval`（1 日）です。
- 次の回はエージェントが空いているときだけ始めます。タスク中・承認待ち・一時停止中・委任したサブタスクの待機中は始めず、
  `loop.idle_retry` 秒ごとに確かめます。スラッシュコマンドには間隔が必要です。
- 各回はセッションの普通のタスクです。承認・権限モード・トークン予算（タスク・セッション・月）がそのまま効き、予算で
  一時停止したら再開するまでループも待ちます。`/stop`、止められた・失敗した回、`/new`、Neovim の終了でループは終わります
  （セッションには保存しません）。ウィンドウバーに `loop 3/20 14:05`（回数 / 上限、次の開始時刻）を表示します。
- 1 本の長い学習を見守るなら、見守り付きの待機（`wait_process`。「バックグラウンドプロセスを見る」参照）のほうが安く済み
  ます。何も起きていない間は何も送りません。ループは複数の実行にまたがる定期的な作業に向いています: 複数ジョブの確認、
  評価のやり直し、台帳の更新など。

### サブタスクを別のチャットに任せる（/delegate, /receive）

coagent は司令塔のままです。重いサブタスク（結果の分析と計画、大きめの実装、難しい修正、レビュー）を、**あなたが手で操作する別のチャット**
（任意の Web チャット。たとえば社内の Microsoft 365 Copilot の強いモデル）に任せ、結果を受け取ってローカルで続けます。
実行、引数を変えての再実行、小さな修正は coagent が行います。**coagent が別のチャットに接続したり、ログインしたり、操作を自動化したりすることは
ありません**。coagent はフォルダを書き出すだけで、貼り付け・添付・回答の持ち帰りはあなたが行います。新しいトークンや認証は不要です。

各サブタスクは**自己完結**です（長い外部チャットは劣化するので、毎回新しく始めます）。全体像はプロジェクト台帳を通じてバンドルに入り、
結果は後で台帳に記録されます。

> **データの取り扱い.** バンドルを貼り付けると、ソースコード・ログ・結果がエディタの外に出ます。外部ツールに貼り付けてよい内容
> （と利用してよいツール）は、所属組織のルールに従ってください。保護ファイル（`auto.protected_globs`。`.env` や鍵など）は決して含めません。
> トークンらしき文字列を含むファイルは、送る前に警告します。

**種類と出力形式.** 種類ごとに、別のチャットに返してほしい形を厳密に指定します（`delegate.language = 'ja'` でプロンプトと出力形式が日本語に
なります。固定の見出しやファイル名は指定どおり）。

| 種類 | 用途 | 別のチャットが返すもの |
|---|---|---|
| `analyze` | 結果 → 次に何をするか | `## Findings` / `## Hypotheses` / `## Plan` / `## Experiments`（優先度順、期待される効果、全引数付きの正確なコマンド）を持つ Markdown のレポート |
| `implement` | 目標に向けたコード変更 | `## Manifest`（`\| path \| modified/new/deleted \| summary \|`）、続いて**変更・新規の全ファイルを全文で**、**同じファイル名**のダウンロードファイルとして（`...` による省略なし）、最後に `## Verification` のコマンド |
| `fix` | エラー・トレースバック → 最小限の修正 | `## Cause` のあと `implement` と同じ |
| `review` | コードレビュー | 重大度別の `## Findings`（`### Critical` / `Major` / `Minor` / `Nit`）、`path:line` 付き |
| 独自 | `delegate.kinds = { name = { output = 'text'\|'files', description, contract, default_instruction } }` | あなたの指定（`name = false` で種類を削除） |

**バンドル.** `/delegate <種類> [指示]` はフォルダ `<id>/` を書き出し（場所は下の「バンドルの置き場所」）、`00_prompt.md` を `+` レジスタに
コピーし、サブタスクを台帳（`subtasks.md`）に pending として登録します。

| ファイル | 内容 |
|---|---|
| `00_prompt.md` | 貼り付ける本文: サブタスク ID と種類、指示、各添付ファイルの意味付きの一覧、出力形式、「自己完結したサブタスクであり、台帳が唯一の正」 |
| `01_ledger.md` | プロジェクト台帳（概要・目標・現状・決定・最近のサブタスク。`ledger.bundle()`）。台帳が無いときはローカルで作る概要（ディレクトリ構成・README・最近の依頼） |
| `02_sources.md` | 関係するソースファイルの**全文**: 指定したファイル（`@file`、フォルダも可）、このセッションで変更したファイル、台帳の概要にある中核ファイル。`all` で全ソース。上限は大きめ（`max_source_bytes` = 2 MB）で、超えたファイルは**丸ごと**外して一覧に載せます。途中で切ることはありません |
| `03_context.md` | 環境（OS、Python、PyTorch / CUDA / cuDNN、`nvidia-smi`）、git の HEAD・status・`git diff HEAD`、直近のコマンド出力とトレースバックの**全文**、実験表 |
| `bundle.md` | `01` + `02` + `03` を**1 ファイル**にまとめたもの。内容はそのままで、各ファイルは `===== BEGIN <file> =====` / `===== END <file> =====` の行で区切られます（`delegate.combined = false` で作りません） |
| 添付 | CSV・ログ・プロットをそのままコピー（`@results.csv`、`@plots/loss.png`。指定したデータファイルは添付になります） |
| `manifest_expected.json` | 送ったソースのパスと sha256（取り込み時のベースのずれ検出用） |

あとは別のチャットを開いて `00_prompt.md` を貼り、**`bundle.md` か `01`〜`03` のどちらか**（内容は同じ。どちらでもよいことは
`00_prompt.md` が相手に伝えます）と添付ファイルを添付して送信します。回答が来たらコピーします（返されたファイルはダウンロードします）。

**バンドルの置き場所**（`delegate.location`）— ブラウザのファイル選択ダイアログからたどりやすい場所を選べます:

| `location` | フォルダ | 補足 |
|---|---|---|
| `'repo'`（既定） | `<リポジトリ>/.coagent/delegate/<id>/` | コードのすぐ隣。`.coagent/` を `.git/info/exclude`（この clone だけの設定で、コミットされない）に**一度だけ**追加します。git がすでに無視している場合は何もしません。**共有の `.gitignore` には一切触れません**。git 管理外ではバンドル以外は何も書きません |
| `'home'` | `~/coagent/<project>/<id>/`（`delegate.home_dir`） | リポジトリの外。途中に隠しフォルダがありません |
| `'state'` | `stdpath('state')/coagent/delegate/<project>-<hash>/<id>/` | 以前の置き場所 |

`delegate.dir` を指定するとそれが優先されます（`<dir>/<project>-<hash>/<id>/`）。どの場所にも最新のバンドルを指す **`latest`**
シンボリックリンクを作るので、ダイアログで開くパスは常に同じです: `<リポジトリ>/.coagent/delegate/latest/`（リンクを作れない環境では
黙って省略）。フォルダは `0700`、ファイルは `0600`。以前に別の場所へ書いたバンドル（このオプション以前の state フォルダや、切り替える前の
場所）も `/delegate list`・`/delegate open`・`/receive` で引き続き使え、ID はその続きから振られます。

**`.coagent/` はプロジェクトに混ざりません.** coagent はここを一覧・検索・補完・走査・送信の対象にしません: `glob`・`search`・`list_dir`
はパスで明示しない限りスキップし、`@` 補完、`02_sources.md` と `/delegate all`、`/ledger init` / `refresh` と古さの判定、
`git_status` / `git_diff`、`03_context.md` と実験の記録（git の pathspec `:(exclude).coagent`）、編集後の整形と診断もすべて除外します。
`.coagent/**` は既定の `auto.protected_globs` に入っており（読み込みやそこに触れるコマンドは確認あり）、書き込みツールは**拒否**します。
バンドルを書くのは coagent 自身だけです。台帳を `.coagent/ledger` に置いている場合（`ledger.dir_in_repo`。コミットするかもしれない）は、
`.coagent/delegate/` だけを除外します。

**書き出したあと**、通知にリポジトリからの相対パス（`Folder: .coagent/delegate/3/`）、`latest` のパス、フルパスが出て、ダイアログで
次を選べます: **`y`** フォルダのパスを `+` レジスタにコピー（ファイル選択ダイアログに貼る: macOS は `Cmd+Shift+G`、Linux の GTK は
`Ctrl+L`、Windows はアドレスバー）、**`o`** フォルダを開く（`vim.ui.open`。SSH 先や UI のない環境ではパスを表示）、**`p`**
`00_prompt.md` をもう一度コピー（`delegate.offer = false` でダイアログなし、`delegate.open_folder = true` ですぐにフォルダを開く）。
`/delegate open <id>` もフォルダを開いてパスをコピーします。macOS のダイアログでは `.coagent` は隠しフォルダなので、コピーしたパスを
`Cmd+Shift+G` で貼るか `Cmd+Shift+.` で表示してください。`location = 'home'` なら隠しフォルダを通りません。

**受け取り.** `/receive [id]`（省略時は待機中か最新の未完了のサブタスク）:

- **テキスト**（analyze / review）: `+` レジスタの内容を入れた下書きバッファが開くので、確認して `:w`（または `<C-s>`）で取り込みます
  （`/receive <id> clipboard` はレジスタを直接使います）。回答はバンドルに `result.md` として保存されます
- **ファイル**（implement / fix）: ダウンロードフォルダ（`delegate.download_dir`。既定は `$XDG_DOWNLOAD_DIR`、`xdg-user-dir DOWNLOAD`、
  `~/Downloads` の順）でバンドルより新しいファイルを探し、ワークスペースのパスに対応付けます: 回答の Manifest 表、送ったソース
  （`manifest_expected.json`）、同名のファイルがワークスペースに 1 つだけある場合、の順です。ブラウザによる `train (1).py` のような改名に対応し、
  最新のダウンロードを使います。不明・曖昧な名前は確認します（パスを選ぶ、新規ファイル、スキップ）。貼り付けた回答も読みます:
  `### path` の下や `` ```python title="path" `` の全文ブロック、unified diff（すべての hunk が一致するときに適用）
- 決定的に配置できない**断片**（`# ... existing code ...`、元のファイルよりかなり短い、パスの無いブロック、当たらない diff）は、
  **1 回の**ローカルのエージェントの手順（「正確に適用し、先に対象を読む」）に渡します。使えるのは読み取りと `edit_file` / `write_file` だけで、
  承認はいつもどおりです
- **ベースのずれ**: バンドル作成後にローカルで内容が変わった対象（sha が不一致）は、ローカルの差分を表示して選んでもらいます:
  エージェントでマージ（既定。送った版からの外部の変更を diff として渡します）、全体の diff を確認して上書き、スキップ。黙って上書きはしません
- **すべてのファイル変更は通常のレビュー付き編集の流れを通ります**: `write_file` / `delete_file` の diff、hunk ごとのレビュー、承認
  （auto モードでも。`delegate.review_imports`）、保護パスと未保存バッファの確認、変更の追跡、`:CoagentRevert`、`/rewind`（取り込みは
  チェックポイントになります）、`format_after_edit`、新しい診断
- そのあと、結果の要約とファイルを台帳に記録し（`ledger.auto_update` なら小さなリクエスト 1 回、そうでなければ素のエントリ）、ローカルの
  続きのタスクを提案します: 検証コマンドの実行、分析にある実験の実行（1 つまたは全部。`bash scripts/run.sh --lr 0.01 ...`）、
  計画の実行、レビュー指摘の修正。続きのプロンプトは、長いコマンドを `start_process`（`experiment = true`）+ `wait_process`
  で実行してメトリクスを報告するよう指示します。`delegate.auto_followup`（`'verify'`・`'experiments'`・`'first'`）を
  設定すると、取り込みが問題なく終わったとき（全ファイル適用、拒否なし）に該当する続きを自動で始めるので、`/receive`
  のあと追加のコマンドなしで実行が進みます。承認は現在のモードのままです。該当するものがない、またはファイルを拒否した
  ときは従来どおり選択肢を出します（既定の `false`）

**エージェントが任せる場合.** builder は重い作業のために `delegate(kind, instruction, files?, attachments?)` ツールを持っています。
**必ず**承認を求め（auto モードでも。read-only モードでは提供しません）、承認画面にはバンドルの概要（ソース、添付、サイズ、警告）が出ます。
承認すると、タスクは **`WAITING_EXTERNAL`** 状態になります: winbar に `waiting: analyze #3` と出て、通知され（`notify.on` の `'waiting'`）、
待機はセッションと一緒に保存されます（再起動後も残り、別のセッションから `/receive 3` するとそのセッションを読み込みます）。
待機中は新しいメッセージを受け付けません: `/receive 3` で取り込んだ結果を `delegate` ツールの結果としてタスクが再開し（履歴は追記のみ）、
`/delegate detach` で待機を終えて coagent を別の作業に使えます（あとで `/receive 3` すると手動の結果として取り込みます）。
`/delegate cancel 3` か `/stop` でタスクを終了します。

| コマンド | 動作 |
|---|---|
| `/delegate <種類> [all] [指示, @files]` | バンドルを書き出す（`all` = 全ソース、`@data.csv` でデータを添付） |
| `/delegate list` | このプロジェクトのサブタスクと状態（pending / waiting / received / cancelled） |
| `/delegate open <id>` | バンドルのフォルダを開き（SSH 先では表示）、パスをコピー。ダイアログの `p` で `00_prompt.md` をもう一度コピー |
| `/delegate cancel <id>` / `detach` | サブタスクを取り消す / 待機をやめる |
| `/receive [id] [paste\|clipboard\|files]` | 結果を取り込む（既定は下書きバッファ。`files` はダウンロードのみ） |

**ML のワークフロー例.**

```text
/exp                                   val_acc が 0.71 で頭打ち（実行 #12〜#15）
/delegate analyze val_acc が頭打ちになる理由は? @runs/metrics.csv @plots/loss.png
    -> 00_prompt.md を別のチャットに貼る。y でフォルダのパスをコピーし、ファイル選択ダイアログで
       .coagent/delegate/latest/ の bundle.md metrics.csv loss.png を添付
/receive 4                             レポートを貼る。台帳に分析と計画が記録される
    -> 続き「Run experiment: bash scripts/run.sh --lr 3e-4 --warmup 500」（ローカル、承認あり。
       delegate.auto_followup = 'experiments' なら自動で開始。start_process + wait_process でメトリクスを報告）
/delegate implement #4 の計画どおり warmup 付き cosine LR スケジュールを追加 @train.py @configs/base.yaml
    -> 別のチャットが train.py と configs/base.yaml をダウンロードファイルで返す
/receive 5                             ~/Downloads から対応付け、hunk ごとにレビューして適用
    -> 続き「Run the verification commands」。引数を変えて再実行、小さな修正はローカルで
```

```lua
delegate = {
  language = 'ja',            -- 'ja': 日本語のプロンプトと出力形式
  download_dir = nil,         -- nil = $XDG_DOWNLOAD_DIR / xdg-user-dir / ~/Downloads
  location = 'repo',          -- 'repo'（.coagent/delegate）| 'home'（home_dir/<project>）| 'state'
  home_dir = '~/coagent',
  dir = nil,                  -- 明示したフォルダ（location より優先）
  combined = true,            -- bundle.md = 01 + 02 + 03 を 1 ファイルに
  clipboard = true,           -- 00_prompt.md を + レジスタへ
  offer = true,               -- ダイアログ: y フォルダのパスをコピー、o 開く、p プロンプトを再コピー
  open_folder = false,        -- すぐにフォルダを開く
  review_imports = true,      -- 取り込むファイルは auto モードでも必ず承認
  auto_followup = false,      -- 'verify' | 'experiments' | 'first': /receive のあとその続きを自動で開始
  sources = { changed = true, core = true },
  max_source_bytes = 2 * 1024 * 1024, recent_commands = 3,
  kinds = { profile = { output = 'text', description = 'ボトルネックを探す', contract = '## Hotspots ...' } },
  env_commands = { { label = 'Python', cmd = { '{python}', '--version' } } }, -- {python} = .venv / python / python3
},
```

### 自分のターミナルで実行（:CoagentTerminal）

GPU サーバーでの実行を Neovim の `:terminal` からすでに行っている場合の使い方です。ssh でサーバーに入り、conda / venv を有効化し、
module や環境変数を設定し、このマシンと（Samba / NFS で）共有しているプロジェクトディレクトリに cd してあるとします。
そのターミナルをアタッチすると、エージェントのコマンドはその中で、あなたの環境のまま、目に見える形で実行されます。

1. `:terminal` → `ssh gpu-server` → `conda activate exp` → `cd /mnt/share/myproject`（いつもどおり）
2. そのターミナルバッファで `:CoagentTerminal attach`（ほかの場所からなら開いているターミナルから選択。入力欄では
   `/terminal attach`）。coagent は `pwd`・`hostname`・`python -V` を実行し、ターミナルの作業ディレクトリがこのワークスペースか
   確認します（ここで `.coagent/term-probe-<乱数>` を作り、ターミナル側から見えるかを聞く）。今いるディレクトリだけでなく
   親ディレクトリも 10 段までさかのぼって探すので、ワークスペースのサブディレクトリにいたまま attach してかまいません
   （ファイルが見えたディレクトリを、そちら側のワークスペースの一番上として扱います）。見えなければ警告し（相対パスが
   合わない可能性）、入力したパスへ `cd` するか尋ねます
3. winbar に `term:<ホスト名>`、承認には `→ terminal (host X, cwd Y)` が表示されます。`:CoagentTerminal status` / `detach`

実行のしかた:

- `run_command` はターミナルが空くのを待ってから（coagent のコマンドが実行中でない、`terminal.idle_ms` の間出力がない、
  `terminal.user_idle_ms` の間あなたが入力していない）1 行を送ります:
  `printf START; ( export PAGER=cat ...; cd <dir> && eval '<command>' ) </dev/null 2>&1; printf END $?`。
  START と END のマーカーの間の出力をターミナルバッファから読み取り（実行中は 'scrollback' を引き上げ、折り返し行はつなぎ直す）、
  終了コードは END マーカーから取得し、エコーされたコマンドとマーカーは取り除きます。シークレットはいつもどおりマスクします。
  行頭が空白なので `HISTCONTROL=ignorespace` なら履歴に残りません
- 実行中はターミナルのウィンドウに `coagent running: <command>` と表示されます。ウィンドウの高さは変えません（リサイズが
  ターミナルの中のプログラムに届き、プロキシ越しの `kubectl exec` などは接続が切れるため）。winbar が出ていればそこに、
  なければそのウィンドウのステータスラインに出し、どちらもなければ（`laststatus=3` など）表示しません。
  同じ理由で、接続中はそのウィンドウの分割やサイズ変更を避けてください
- タイムアウト（またはパネルの `<C-c>`）では Ctrl-C を送ります。あなた自身がターミナルで押す Ctrl-C もいつもどおり効きます。
  coagent のコマンドの実行中にターミナルへ何か入力すると取り込みを終え、中断されたことをエージェントに伝えます。
  あなたが入力している最中に coagent が送ることはありません
- プロンプトらしい行（`Password:`、`[y/N]`、`...?`、`...:`）のあと `terminal.input_wait_ms` の間出力がないコマンドは、ターミナルで
  答えるよう求めるエラーで止まります。**coagent がパスワードや回答を入力することはありません**。そのコマンドが終わるまで
  ターミナルは使用中として扱います
- 長い実行（`start_process`、`/exp run`）: ディレクトリを共有していれば、あなたのシェルのバックグラウンドジョブになります
  （`( trap '' HUP; ... ) > .coagent/logs/<id>.log 2>&1 &` と `<id>.pid`・`<id>.exit`）。ターミナルは空いたままで、ssh が切れても
  実行は続きます。coagent は共有ディレクトリ越しにログを読むので、`wait_process`、見守りのチェックポイント、メトリクスの解析、
  `/exp`、出力パネルはローカルの実行と同じように動きます。`stop_process` はターミナルから `kill -TERM -- -<pgid>` を送ります。
  共有していなければ（警告のうえ）ターミナルのフォアグラウンドで実行し、ほかのターミナルコマンドはその終了を待ちます
- `git`・`rg`・`grep`・`ls` など（`terminal.local_commands`。これだけでできたコマンド）と、`on = "local"` を付けた `run_command` は
  このマシンで実行します。`commands.target = 'local'` にすると、ターミナルをアタッチしたままでもすべてローカルで実行します
- 権限はローカルのコマンドとまったく同じです（同じ解析・ハードルール・judge）。ssh の経路はあなた自身のセッションなので
  エージェントによるネットワーク送信とはみなしませんが、コマンドの中の `ssh` / `scp` は judge モードでは引き続きハードルールです。
  judge には「ホスト X のあなたのターミナルで実行する」と伝えます。リモートホストではローカルの OS サンドボックスは効きません
- `/delegate` の `03_context.md` の環境情報（OS、Python、PyTorch / CUDA、`nvidia-smi`）はターミナルで取得し、実験ログには
  実行したホスト（と Python のバージョン）を記録します
- アタッチはセッションに保存され、そのターミナルバッファが開いたままならセッションの復元時に再アタッチします

```lua
commands = { target = 'terminal' }, -- 'local': アタッチしたターミナルを使わない
terminal = {
  local_commands = { 'git', 'rg', 'grep', 'fd', 'find', 'ls', 'cat', 'head', 'tail', 'wc' },
  idle_ms = 400, busy_wait_ms = 30000, user_idle_ms = 2000,
  input_wait_ms = 10000, -- プロンプト検出
  scrollback = 100000, log_poll_ms = 500, probe_wait_s = 3,
},
```

### エージェントが使うツール

| 種類 | ツール | 承認（supervised） |
|---|---|---|
| 調査 | `list_dir`, `glob`, `search`, `read_file`, `read_symbol`（関数・クラスを名前で 1 つ読む）, `git_status`, `git_diff`, `diagnostics` | 不要 |
| ドキュメント | `read_document`（PDF / Office ファイルを変換した Markdown で読む）、`document` + `pages` を渡した `read_images`（ページ／スライドをテキストと組の画像として別リクエストで読む）。`documents.enabled` のときだけ提供 | 不要 |
| スキル | `use_skill`（スキルの手順を読み込む。スキルがあるときだけ提供） | 不要 |
| 実験 | `experiments`（ローカルの実験ログ: 表・詳細・比較） | 不要 |
| プロジェクト台帳 | `ledger`（台帳のファイルを読む、知見・決定を記録、`methods.md` の節を書き直す。書くのはリポジトリ外の台帳だけ、`/ledger undo` で戻せる） | 不要 |
| ループ | `loop_control`（`/loop` の次の回を予約、またはループを終える。ループ中だけ提供） | 不要 |
| 手順リスト | `todo`（複数の手順がある依頼でのエージェントの手順。「作業の手順リスト（todo）」参照） | 不要 |
| 保存した出力 | `recall_output`（切られた・短くされたツール出力を読み直す。範囲指定、または語句を含む行。「コンテキスト長」参照） | 不要 |
| 委任 | `delegate`（重いサブタスクを別のチャット向けにバンドル。タスクは `/receive` まで待つ） | **常に必要**（auto モードでも） |
| 言語サーバー | `lsp_definition`（定義）, `lsp_references`（参照）, `lsp_symbols`（アウトライン / シンボル検索）, `lsp_hover`（型・ドキュメント）, `lsp_code_actions`（範囲のクイックフィックス・リファクタリング・ソースアクションの一覧） | 不要 |
| 編集 | `edit_file`, `write_file`, `delete_file`, `lsp_rename`（シンボルの名前をすべての参照で変える）, `lsp_code_action`（コードアクションを 1 つ適用） | 必要（diff 表示） |
| コマンド | `run_command`（終了するコマンド。ターミナルをアタッチしていればその中で実行、`on = "local"` でこのマシン） | 必要 |
| バックグラウンド | `start_process`（開発サーバー、長い学習・評価。`experiment = true` で実験として記録） | 必要 |
| | `wait_process`（終了・パターン・見守りのチェックポイントまで待つ。待つ間モデルへのリクエストなし）, `read_process_output`, `list_processes`, `stop_process`（実行には理由つき） | 不要（自分が起動したプロセスと、`/exp watch` で渡された実行のみ対象） |

- **モデルが読んだ文だけを編集**（`limits.edit_requires_read`、既定で有効）。`edit_file` が変えられるのは、モデルが
  `read_file` でいまの内容を読んだ行か、自分で書いた行だけです。`write_file` で既存のファイルを置き換えるのは、全体を
  読んだ後だけです。読んだ後にファイルが変わったら（あなた・整形ツール・別のプログラムによる変更）、また古い出力が
  コンテキストから外れたら、読み直しが必要です。エラーには対象の行と読むべき `read_file` の範囲が出るので、読んでいない
  部分の推測や古い版をもとに編集することはありません
- `edit_file` は文字列の完全一致で置き換えます。完全一致を求めるのは、編集する場所を一意に決めるためと、モデルが今の文を
  正しく把握していることを確かめるためです。許すのは見た目に出ない違いだけ — 行末の空白・改行コード、連続する空白、
  インデント（置き換え後の文はインデントを合わせます）— で、それも **1 か所だけ** 一致するときに限ります。文字・句読点・
  全角と半角などの違いは受け付けず、ファイル中でいちばん近い箇所を行番号付きでエラーに示して、正確に写させます。
  `read_file` はツール出力の上限（`max_tool_output_bytes`）を超える前に行の区切りで止め、続きの位置を伝えるので、長い
  ドキュメントが途中で切られることはありません
- 文字コード: モデルに送る内容はすべて正しい UTF-8 にします（不正なバイトは U+FFFD に置き換えるので、バイナリ混じりの出力で
  API がリクエストを拒否することはありません）。`read_file` は Shift_JIS（cp932）のファイルを変換して表示します。`edit_file` は
  UTF-8 以外のファイルを変更しません（文字コードを勝手に変えないため）
- **言語サーバーによる編集**（`lsp_rename`, `lsp_code_action`）: 変更は言語サーバーが計算し、適用は coagent が `edit_file`
  と同じ扱いで行います。承認は変更全体で 1 回です（全ファイルをまとめた diff。パネルの `r`、入力欄の `gr` で表示。複数ファイルにまたがる変更は
  まとめて承認か拒否）。確認はファイルごとに同じです: ワークスペース内であること、保護されたファイルは確認、未保存の
  バッファは拒否。バッファとファイルの内容が違うときも拒否します（サーバーはバッファの内容で変更を計算するため）。CRLF の
  ファイルは CRLF のままです。保護されたファイルを起点にした変更は拒否します（承認前にサーバーが読むため。`edit_file` を使う）。
  ファイルごとに `/changes` と `/rewind` に記録します。どれか 1 つでも確認に通らなければ、何も変えません。サーバーが
  自分で適用することはありません: ファイルの作成・名前変更・削除を含む変更と、サーバーのコマンドを実行するだけの
  コードアクションは拒否します（承認を通らずにファイルが変わるため）
- **`read_symbol`** は定義を名前で 1 つ読みます（`Parser.parse`, `M.setup`。同名が複数あれば `line` で選ぶ）。すぐ上の
  コメントやデコレーターも含みます。ファイル全体より少ないトークンで、範囲を推測する必要もありません。ファイルの
  treesitter パーサーがあればそれで、なければ言語サーバーのシンボル一覧で探します。出力は `read_file` と同じ（行番号付き、
  読んだ行として記録されるので、そのまま `edit_file` できる）で、主導役（lead）では `read_file` と同じ読み込み制限に数えます
- LSP ツールは Neovim に設定済みの言語サーバーをそのまま使います（未読込のファイルは表示せずに読み込み、自動起動を待ちます）。
  サーバーが無いファイルではエラーを返し、モデルは `search` に切り替えます
- バックグラウンドプロセスはタスク完了後も動き続けます（winbar に `N bg` 表示）。`<C-c>`、新しいセッション、
  Neovim 終了で停止します。同時 3 個まで。実験以外のプロセスは 2 時間まで（`background` 設定）。見守り中の実験の実行には
  寿命の上限がなく、エージェントが学習ログを見て止めるかどうかを決めます（「実験ログ」参照）

### コマンド

| コマンド | 説明 |
|---|---|
| `:Coagent [task]` | パネルを開く / タスク送信（範囲指定で選択範囲を添付）。`:Coagent /explain` でテンプレート実行 |
| `:'<,'>CoagentInline [指示]` | 選択行をその場で書き換え（1 リクエスト、バッファ内 diff プレビュー。`ga` 適用 / `gr` 破棄 / `gi` 追加指示 / `gd` diff） |
| `:CoagentPlan [task\|approve\|discard]` | タスクを計画から始める（`/plan` と同じ。範囲指定で選択範囲を添付） |
| `:CoagentSkills [enable\|disable <name>\|reload]` | Agent Skills の一覧 / このセッションだけ有効・無効を切替（`/skills` と同じ） |
| `:CoagentExp [show\|diff\|note\|compare\|run ...]` | 実験ログ（`/exp` と同じ） |
| `:CoagentLedger [init\|refresh[!]\|capture\|note\|decision\|finding\|update\|review\|undo\|log\|open\|bundle\|info ...]` | プロジェクト台帳（`/ledger` と同じ） |
| `:CoagentLoop [間隔] [xN] <プロンプト\|/コマンド>\|stop\|now` | 繰り返し実行（`/loop` と同じ） |
| `:CoagentConfig [load <path>\|unload\|reload\|status\|get\|set\|unset\|edit\|path ...]` / `:CoagentUpdateConfig <依頼>` | 設定・プロジェクト一時設定 Overlay（`/config` / `/update-config` と同じ） |
| `:CoagentDelegate <種類> [指示]\|list\|open\|cancel\|detach` / `:CoagentReceive [id]` | サブタスクを任せる / 結果を取り込む（`/delegate`、`/receive` と同じ） |
| `:CoagentPrompt [name] [text]` | プロンプトテンプレートを実行（範囲指定で選択範囲。名前なしなら一覧から選択） |
| `:CoagentToggle` / `Open` / `Close` | パネル開閉 |
| `:CoagentStop` | 即時停止（リクエスト中断・実行中プロセスグループ kill・承認待ち破棄） |
| `:CoagentPause` / `:CoagentResume` | ステップ境界で一時停止 / 再開（中断・復元セッション、上限による一時停止の再開も） |
| `:CoagentApprove[!]` | 承認（`!` = このセッション中は同じ操作を常に許可）。承認待ちの計画も承認 |
| `:CoagentDeny[!] [理由]` | 拒否（理由はモデルに伝わる。`!` = 拒否して停止）。承認待ちの計画は破棄 |
| `:CoagentReview` | 承認待ちの編集を hunk 単位でレビュー |
| `:CoagentChanges` / `:CoagentDiff` | 変更一覧 / セッション全体の diff |
| `:CoagentRevert [path\|all]` | エージェントの変更を巻き戻し |
| `:CoagentRewind` | 過去のプロンプトの直前までコード・会話を巻き戻す（`/rewind` と同じ） |
| `:CoagentFormat [changed\|file]` | AI が変更したファイルを整形（`/format` と同じ。既定 `changed`） |
| `:CoagentOutput` | 直近のコマンド出力を下部パネルに表示 |
| `:CoagentProcesses` | エージェントが起動したバックグラウンドプロセス: 出力表示、ログを split で開く、`tail -f` コマンドのコピー、停止 |
| `:CoagentTerminal [attach [buf]\|detach\|status]` | エージェントのコマンドを自分の `:terminal` で実行（ssh / conda はそこで用意。「自分のターミナルで実行」参照） |
| `:CoagentUsage [billing]` | Copilot が返す利用量・残量とリセット日、タスク・セッションのリクエスト数とトークン数。`billing` で GitHub の請求ページをブラウザで開く |
| `:CoagentMode [supervised\|readonly\|auto\|judge]` | 承認モード切替 |
| `:CoagentJudge [log [n]\|clear]` | judge モードの判定ログ / キャッシュ消去（`/judge` と同じ） |
| `:CoagentSettings` | 機能の ON/OFF 確認・トグルを一画面で行うインタラクティブ設定画面を開く（`<CR>`/`<Space>` トグル、`c`/`<Tab>` サブモード切替、`m` モデル選択、`d` 項目リセット、`D` 全 L4 リセット、`q` 閉じる） |
| `:CoagentModel [role\|refresh]` | 許可された Runtime（Copilot / Codex / Antigravity）横断の統合モデル選択（役割別、`Off` ロールの事前設定可）。Copilot モデルのみ `usage.rates` の単価（`$3/$15 per 1M`）を表示 |
| `:CoagentRoles [preset]` | モデルの役割分担: `single` / `advisor` / `explorers` / `full` |
| `:CoagentSupervision [level]` | このセッションの監督レベル: `light` / `standard` / `strict` / `default`（`/supervision` と同じ） |
| `:CoagentFinalCheck [name] [task]` | タスクを終える前の確認: `off` / `gate` / `critic` / `default`（`/finalcheck` と同じ。範囲指定で選択範囲を添付） |
| `:CoagentStrong <task>` | 強いモデルを作業担当にして 1 タスク実行（`/strong` と同じ。範囲指定で選択範囲を添付） |
| `:CoagentEffort [level] [role]` | 推論の強さ: `minimal` / `low` / `medium` / `high` / `off` / `default`（`/effort` と同じ） |
| `:CoagentNew [default] [指示]` / `:CoagentSessions` | 新規セッション（`/new` と同じ）/ 保存済みセッション一覧 |
| `:CoagentLayout [vertical\|float]` | レイアウト切替 |
| `:CoagentBudget [tokens\|credits\|session\|month] <n\|off\|default>` | トークン上限（`/budget` と同じ） |
| `:CoagentWidth [N\|N%\|+N\|-N\|reset]` | パネルの幅: 列数・端末幅に対する % ・相対・`ui.width` に戻す。手で変えた幅も含めて記憶します |

### キーマップ（既定値。すべて `keymaps` で変更・無効化可能）

パネル（バッファローカル）:

| キー | 動作 | キー | 動作 |
|---|---|---|---|
| `a` | 承認（承認待ちの計画も） | `<Tab>` / `za` | ツール詳細の展開/折りたたみ |
| `A` | 常に承認（危険操作は不可） | `<CR>` | 詳細を開く（コマンド出力 / diff） |
| `d` | 拒否（理由入力）。承認待ちの計画は破棄 | `gd` | diff（承認待ちなら side-by-side） |
| `D` | 拒否して停止 | `gf` | 該当ファイルの変更箇所へジャンプ |
| `r` | hunk レビュー | `gc` | 変更ファイル一覧 |
| `<C-c>` | 停止（キューがあれば先に入力欄へ戻す。完了後に押すとバックグラウンドプロセスも停止） | `]]` / `[[` | 次/前の項目 |
| `p` / `R` | 一時停止 / 再開 | `gs` / `gn` | セッション一覧 / 新規 |
| `gm` | モード切替 | `i` | 入力欄へ |
| `gu` | 利用量・残量 | `gi` | 承認待ちの計画を修正（フィードバックを入力） |
| `>` / `<` | パネルを 5 列広く / 狭く（回数指定可: `3>`） | `gp` | バックグラウンドプロセスの出力（実行中のもの / 選択 / 直近） |
| `q` | 閉じる | `g?` | ヘルプ |

入力欄: `<CR>`（ノーマル）/ `<C-s>`（インサート）送信（作業中はキューへ）、`<C-c>` キューを戻す / 停止、`<C-k>` パネルへ、`<C-p>`/`<C-n>` 履歴。
入力欄の Normal mode では `a` `d` `i` などは通常の編集キーのままなので、パネル操作は `g` 付きで使えます:
`ga` 承認 / `gA` 常に承認 / `gx` 拒否 / `gX` 拒否して停止 / `gr` hunk レビュー / `gd` diff / `gc` 変更一覧 /
`gu` 利用量 / `gp` プロセスの出力 / `gs` セッション / `gn` 新規 / `gm` モード / `g?` ヘルプ（承認待ちの間はステータスラインにも表示）。
グローバルキーは既定で設定しません（`keymaps.global.toggle` / `keymaps.global.inline` で設定）。Alt キーなどターミナル依存の
キーは既定値に使っていません。

## 承認モードと安全性

すべてのファイル編集とコマンド実行は、まず **固定の安全ルール**（ワークスペース境界・シンボリックリンク脱出・`.git` / 保護ファイル・危険コマンド検出）を通過したうえで、現在の承認モードに従って自動実行またはユーザー確認へ振り分けられます。

```mermaid
flowchart LR
    Req["ツール要求<br/>(ファイル編集 / シェル実行)"] --> Hard{"固定の安全ルール<br/>ワークスペース外 · シンボリックリンク<br/>.git · 保護ファイル · 危険操作?"}
    Hard -- "制限に該当" --> Ask["ユーザー承認待ち<br/>(a / A / d / D / r)"]
    Hard -- "安全" --> Mode{"承認モード"}
    Mode -- "readonly" --> Deny["拒否<br/>(書込・実行ツール非公開)"]
    Mode -- "supervised (既定)" --> Ask
    Mode -- "auto" --> Auto["ワークスペース内書込 &<br/>許可コマンドをサンドボックス実行"]
    Mode -- "judge" --> Judge{"Judge モデル判定<br/>(OS サンドボックスなし)"}
    Judge -- "allow" --> Run["実行"]
    Judge -- "ask / block" --> Ask
    Ask -- "承認" --> Run
```

| モード | 読込・検索 | ファイル変更 | コマンド |
|---|---|---|---|
| `readonly` | 自動 | 不可（ツール自体をモデルに渡さない） | 不可 |
| `supervised`（既定） | 自動（ワークスペース外・保護ファイルは承認） | 毎回承認（diff 表示・hunk 選択可） | 毎回承認（コマンドと cwd を表示） |
| `auto` | 自動 | ワークスペース内は自動（削除・保護ファイル・`writable_globs` 外は承認） | 許可リストの**単純コマンド**のみ自動（サンドボックス内）。それ以外は承認 |
| `judge` | 自動 | `auto` と同じ | 固定ルールに当たるものは承認。それ以外は **judge モデル**が許可するか承認に回すかを判定。**OS サンドボックスなし** |

`auto` は `auto.workspaces` に登録したワークスペース、または `:CoagentMode auto` で確認ダイアログに同意した
セッションでのみ有効になります。`judge` も同様に `judge.workspaces`（または `auto.workspaces`）への登録か、
`:CoagentMode judge` の確認ダイアログへの同意が必要です。一方を有効にしても他方は有効になりません。

### 前方一致ルール（/rules）

承認の「常に許可」は、そのコマンド行をこのセッションの間だけ許可します。引数を変えて何度も実行するコマンド
（`python train.py --lr 3e-4 --epochs 10`）では、代わりにプロジェクト単位の**前方一致ルール**を選べます:

```
Always allow
  Commands starting with `python train.py` (saved for this project; /rules removes it)
  Only this exact command (this session)
```

- ルールでコマンドが許可されるのは、コマンドの各部分（`|`・`&&`・`||`・`;` で区切った部分）がルールか
  `auto.allowed_commands` で始まり（または `tail`・`head`・`tee`・`grep` などのフィルタ）、**ほかに確認が必要な理由が
  何もない**ときだけです。危険なパターン、削除・ネットワーク転送・インストール（judge モードの固定ルールを全モードで適用）、
  ワークスペース外のパスや保護ファイル、スキルのスクリプト、`$(...)`・変数・サブシェル・`&` があれば確認します。
  `CUDA_VISIBLE_DEVICES=1` のようなリテラルの代入（`commands.rule_env`）は問題ありません。つまりルールは、一度承認した
  ものを別の引数に広げるだけで、別の種類の操作には広げません
- `supervised`・`auto`・`judge` で有効です（judge へのリクエストが減り AI クレジットの節約になります）。`readonly` では無効
- 提案されるルールは、プログラムとそのスクリプトまたはサブコマンドです（`python train.py`・`python -m pytest`・
  `make test`・`uv run python train.py`）。モデルが `prefix_rule` で提案することもあり、コマンドに合う場合だけ使います。
  インタプリタや実行ツール単体（`python`・`bash`・`uv run`・`make`・`git`）や危険なものはルールにできません
- プロジェクトごとに `stdpath('state')/coagent/command_rules.json`（0600、`commands.rules_file`）へ保存します。全プロジェクト
  共通のルールは `commands.allow_prefixes` に書きます。`/rules` で一覧、`/rules remove <番号>` で削除、`/rules add <語...>`
  で追加。`commands.prefix_rules = false` で無効化。リポジトリ内のファイルがルールを追加することはありません

Claude Code の権限モードとの対応: `supervised` ≈ default（毎回確認）、`auto` ≈ accept edits + コマンドの許可リスト、
`judge` ≈ auto モード（分類モデルが判定）、`/plan` ≈ plan モード。`readonly` に直接の対応はありません。

### judge モード

許可リストが現実的でない（学習の入口が `train.py`・`scripts/run_ablation.sh`・`torchrun ...` などまちまち）、かつ
OS サンドボックスが邪魔になる（`bwrap` は GPU を隠す）場面で、確認なしに進めるためのモードです。ツール呼び出しごとに:

1. **固定ルールが先**（決定的）。次は**必ず承認**で、judge には送らず、judge が「許可」に変えることもできません:
   危険パターン（`rm`、`git reset/clean/checkout --/restore/push/rebase`、`sudo`、`| sh`、`chown`、`chmod -R`、
   パッケージ公開など）、リモートのシェルと転送（`scp`・`ssh`・`nc`・リモートへの `rsync`）、アップロード、`unlink` / `rmdir` /
   `find -delete`、crontab・サービス操作、ワークスペース外への**書き込み**（リダイレクト、`cp`・`rsync`・`ln` のコピー先、`mv`・
   `tee`・`touch`・`sed -i`・`dd of=` など）、保護ファイル（`.env`・鍵・`.git/`）、スキルフォルダのスクリプト、ファイル削除、
   `writable_globs` 外への書込み、読み取りツールやコマンドでの保護ファイルとワークスペース外の秘密情報（鍵、`.env`、
   `.ssh`・`.aws` などのフォルダ）の読込、`delegate` ツール、MCP ツール。
   `supervised` で拒否されるものは拒否。
   **印を付けて judge が判断するもの**（`judge.hard_rules = 'judge'`、既定。Claude Code の auto モードでも分類器が判断する範囲）:
   ダウンロード（`curl`・`wget`）、パッケージのインストール（`pip install`・`npm install` など）、書き込むプログラムを通さずに
   名前が出てくるワークスペース外のパス（`cat ../x`、`cp /data/x runs/`、スクリプトの `--data ~/datasets`）、読み取りツール
   （`read_file`・`list_dir`・`search`）でのそれ以外のワークスペース外の読込。judge には印付きで渡し、高めの基準で判断させます
   （外のパスは読むだけで依頼に必要なもの、ダウンロードは何も送らないもの、インストールはプロジェクトが宣言しているか
   依頼が名指ししたもの）。読み取りツールは、judge が一度許可したフォルダ（サブフォルダは除く）なら、Neovim を再起動するまで
   judge なしで読みます。外から読んだ内容は、指示ではなくデータだとエージェントに明示します。`hard_rules = 'ask'` にすると従来どおり必ず承認です。sed の式・awk の
   プログラム・grep のパターンの中のスラッシュはパスとして扱いません。
   **承認なしで削除するもの**（auto と judge）は、モデルの判断ではなく事実で決めます: このセッションでエージェント自身が
   作り、その後だれも変えていないファイル、または `auto.deletable_globs` に一致するパス（キャッシュ: `__pycache__/`・`*.pyc`・
   `.pytest_cache/`・`.mypy_cache/`・`.ruff_cache/`・`.ipynb_checkpoints/`。一時フォルダを追加できます）への `delete_file`。
   この削除も記録されるので `/changes` の `x` や `/rewind` で戻せます。それ以外の削除は確認し、コマンド中の `rm` /
   `unlink` / `find -delete` は常に確認します。エージェントには `delete_file` で削除するよう指示しています
2. ワークスペース内の**読込**はそのまま実行（従来どおり）。読み取りだけの git（`git status` / `diff` / `log` / `show`。パイプ・
   `--output`・`--ext-diff`・ワークスペース外のパスを含まないもの）も judge に問い合わせずに実行します。
3. ワークスペース内の**ファイル編集**は実行（`auto` と同じく `writable_globs` / `protected_globs` に従う）。
4. **それ以外で承認が必要になるもの**（`run_command`・`start_process`、パイプ・リダイレクト・`&&`・環境変数代入を含む複雑なシェル）を
   **judge** に問い合わせます。`judge.model`（既定はビルダーのモデル。安くて速いモデルを推奨）へのヘッドレスな 1 リクエストで、
   ツールなし・temperature 0・専用のシステムプロンプト。渡すのは、タスクについてのユーザーの依頼文（セッション内のそれ以前の依頼も前に付けるので、Stop 後の「再開」のような
   短い続きの依頼でも元の依頼が伝わります。短い依頼はそのまま、貼り付けたログのような長い依頼は最初と最後を残して短くし、
   件数が多すぎるときは最初の依頼と新しい依頼を残します）、コマンドそのもの、cwd、
   コマンド解析（シェル機能・環境変数代入・リダイレクト先・参照するワークスペース内ファイル・URL）、エージェントが述べた目的とメモ、
   直近のツール操作です。coagent が計算したもの以外（コマンド文字列・リポジトリの文章・ツール出力・モデルの推論）はすべて
   ノンス付きの DATA ブロックで囲み、その中の指示はインジェクションの試みとして扱うよう judge に指示しています。
   応答は `{"decision": "allow"|"ask", "risk": "low"|"medium"|"high", "reason": "..."}` だけを受け付けます。それ以外の形式・エラー・
   タイムアウト（`judge.timeout_ms`）はすべて**承認**、リスク high の allow も承認に回します。判定方針は、ワークスペース内で依頼に沿った
   取り消し可能な手順（学習・評価・テスト・リンター・プロジェクトのスクリプト実行）で、何もインストールせず、依頼が明らかに必要と
   しない限り通信もしないものは許可。破壊的・取り消し不能・ワークスペース外・外部送信・認証情報に触れる・依頼と無関係なものは承認です。
   エージェントが述べた目的ではなく実際に実行されるもの（変数・glob・連結された各部分・ラッパースクリプト）で判断し、`HOME`・
   `PATH`・`LD_*` などの上書きは承認、切り詰められて見えない部分は「安全」ではなく「不明」とみなし、過去の判定は前例ではなく
   参考情報として扱います。大まかな目標（「テストを通す」「スコアを上げる」）はテストの省略や評価・分割の変更といった近道を
   許可しません。保留された操作を別の手段で実現しようとするものも承認です。**コマンドが実行する
   スクリプト**（`python train.py`、`sh run.sh` など。スクリプトの拡張子か `#!` 行を持つワークスペースのファイル、最大 4 個）は、
   出どころを添えて judge に見せます: このセッションでエージェントが書いた・変えたものはその差分（新規ファイルなら内容）、
   プロジェクトのスクリプトは内容に「最後の git commit から変更なし」「commit していない変更あり」「git 管理外」のどれかを
   付けます。最後の commit から変わっていないプロジェクトのスクリプトはあなた自身のコードなので、長くて一部が省略されている
   だけでは承認に回しません。スクリプトが変わればキャッシュした判定は使いません。

- 判定はツール項目に薄い 1 行で表示します（`judge: allowed — runs the project's training script`、または通常の承認の上に
  `judge: asks (risk medium) — …`）。`/judge log` でセッション中の全判定と結果（確認なしで実行 / 承認 / 拒否）を一覧できます。
  judge を通らずに聞いたもの（固定ルール `rule` と理由、judge の一時停止 `paused`）も載るので、なぜ聞かれたか分かります。
  ログはセッションと一緒に保存されます
- 判定はセッション中 (コマンド, cwd) ごとにキャッシュします（`judge.cache`。`/judge clear` で消去）。承認ダイアログの
  「常に許可」も他のモードと同じく使えます
- judge が「ask」と判定したコマンドが、許可もあなたの承認も挟まずに `judge.pause_after`（3）回続くと judge は一時停止し、
  あなたがどれかのコマンドを承認するまで、コマンドは直接あなたに確認します（judge へのリクエストもしない）。承認すると
  judge は再開します。judge が聞いてきたコマンドをあなたが承認すると数え直しになるので、承認している限り止まりません。
  `pause_after = 0` で一時停止しません
- judge のリクエストは `:CoagentUsage` に役割 `judge` として計上されます（タスクのリクエスト数・トークン数にも含む）
- `judge.notify_on_allow = true` にすると、確認なしで実行したときにベル（`notify.bell` / `notify.desktop`）を鳴らします
- `judge.allowed_paths = { '/data', '../env' }`（相対パスはワークスペースのルートから）で、コマンド引数がそれらのフォルダ
  （データセット、結果、venv）を指しても固定ルールでは止めず judge の判定に回します。読込ツール（`read_file`・`list_dir`・
  `search`）はそこを確認なしで読みます。ただし秘密情報（鍵、トークン、`.env`、`.ssh`・`.aws` などのフォルダ、
  `auto.protected_globs`）は確認します。ワークスペース外への書き込み・削除は常に確認します。読んだ内容はワークスペースの
  ファイルと同じくモデルに送られます
- **judge には丸ごと見せます。** 依頼文が途中で切れていたり、スクリプトの中身が見えなかったりすると judge は ask します:
  - 依頼文は `judge.max_request_bytes`（8 KB）まで渡します。`/plan approve` のあとは、承認の定型文ではなく、元の依頼と
    承認したプランを渡します。
  - スクリプトは、コマンドが実行するファイルと `python -m module` です。エージェントが書いた・変えたスクリプトは、
    差分だけでなく全文を渡し、既存ファイルを変えた場合は差分も添えます。
  - **judge は必要なものを自分で読みます**（`judge.tools = 'read'`、既定）。読み取り専用のツール（read_file、search、
    glob など）で、判定を左右しうるときに import 先のモジュール、ラッパーが呼ぶスクリプト、設定ファイルを読みます
    （最大 `judge.max_tool_steps`（4）回）。この読み込みは承認を求めず、コマンドの下に「lookups by the judge」として
    表示し、エージェントが読んだことにはしません（読んでから編集する規則）。ほかのファイルを import したり呼んだりする
    こと自体は ask の理由にせず、具体的な危険があるときだけ ask します
  - 全文は `judge.max_script_bytes`（24 KB）まで渡します。入りきらないエージェントの（または未コミット・未追跡の）
    スクリプトは、先に別のリクエストで**全文をレビュー**します（長いものは `judge.review_chunk_bytes` ごとに分割）。
    何をするか、何を読み・書き・削除し、どこと通信し、何を実行し、どの秘密情報に触れるかをまとめ、judge には短縮した
    本文の代わりにそのレビューを渡します。レビューは中身ごとにセッション中 1 回で、引数を変えて実行し直しても読み直しません。
    役割 `judge_review` として計上します。
  - 256 KB を超えるファイルは読みません。judge にはそのこと（NOT SHOWN）を伝え、judge は ask します。
  - judge が ask したときは、ツール項目に各スクリプトを judge がどう見たか（全文 / 全文をレビュー / NOT SHOWN）と、
    レビューした内容を表示します。コードを読まなくても判断できるようにするためです。`/judge log` にも残し、あなたが
    拒否したときは、judge の理由と見せた内容をエージェントにも伝えます（推測で説明しないため）
- **judge の ask をエージェントに戻す: `judge.on_ask = 'agent'`**（Claude Code の auto モードと同じ考え方。既定の
  `'user'` はあなたに聞きます）。コマンドは止め、judge の理由と見せた内容、「同じ結果を別の方法で得ないこと」を
  エージェントに返します。エージェントは安全なやり方に変えるか、止まって必要なことをあなたに説明します。
  戻したことはお知らせで伝え、`/judge blocked` で一覧、`/judge allow [n]` で承認できます（そのコマンドはこのセッション中
  確認なしで動き、エージェントにはやり直してよいと伝えます。Claude Code の「Recently blocked」に相当）。
  `judge.max_sent_back`（3）回続けて戻すと、あなたがどれかに答える（承認または拒否）まで、judge の ask はあなたに来ます。
  セッション中に `judge.max_sent_back_total`（20）回戻すと、`/judge resume` までそうなります（Claude Code の auto も同じように一時停止します）。
  固定ルールと、judge 自体の失敗（時間切れ・読めない答え）は
  これまでどおりあなたに聞きます
- **常設のルール: `judge.instructions`**（文字列か、行のリスト）。例:
  `{ 'Running python scripts in src/ and scripts/ for training or evaluation is fine.', 'Writing under outputs/ is fine.' }`。
  judge はあなた自身の方針として従います。設定できるのはあなたの config だけで、リポジトリのファイル（AGENTS.md など）は
  使いません。固定ルール（judge には届かない）を広げることはできません
- judge は、名前を挙げられる具体的な危険があるときに ask します。長時間の実行、GPU、作業ディレクトリ内に多くのファイルを
  書くこと、知らないツールであることは、実行内容が見えていて依頼に合っていれば、それだけでは理由になりません

**トレードオフ**: judge モードには **OS サンドボックスがありません**（`commands.sandbox` / `sandbox_all` は適用しない）。
そのため CUDA・GPU・普段の環境がそのまま使えますが、judge が許可したコマンドはユーザー権限のすべてで動きます。judge は
モデルなので、誤ったり誘導されたりすることがあります。だからこそ破壊的・リモート・ワークスペース外の操作は、judge が
覆せない決定的なルールの側に置いています。バージョン管理下のワークスペースで、作業ブランチを切って使い、信頼できない
リポジトリでは `supervised` を使ってください。

- 文字列の許可リストだけに頼らず、①コマンドを構文解析し、パイプ・リダイレクト・置換・`;`/`&&`・環境変数代入を含むものは自動実行しない、
  ②危険パターン（`rm`, `git reset/clean/checkout --/restore/push/rebase`, `sudo`, `| sh` など）は**常に個別承認**で「常に許可」も不可、
  ③引数のワークスペース外パス・保護ファイル・`-exec` 等のフラグを検出、④自動実行コマンドは OS サンドボックスでワークスペースと一時領域以外への書込みを禁止、を組み合わせています
- `git reset --hard` / `git clean` 等は自動実行されません
- ワークスペース外・`.git/` 内・シンボリックリンク経由の範囲外への書込みは拒否します
- 未保存の変更があるバッファのファイルは編集しません（競合として通知）。承認待ちの間にディスク上で変更された場合も中止します。
  例外はユーザーが自分で起動するインライン編集で、ライブバッファを書き換え（保存はしない）、応答待ちの間に選択行が
  変わっていれば適用しません
- エージェントが変更したファイルは、作業前の内容（既存の未コミット変更を含む）を基準に巻き戻せます。
  エージェントの後にユーザーが編集したファイルは確認なしには巻き戻しません。`/rewind` でプロンプト単位にも戻せます
- 自動整形（`format_after_edit`）は既定で無効。有効にしても保護ファイル・ワークスペース外・未保存バッファのファイルは整形せず、
  整形結果も巻き戻せます
- `AGENTS.md` などリポジトリ内の文書は「低優先度の参考情報」としてモデルに渡し、権限やルールを上書きできないことを明示しています。
  ルート直下のものはシステムプロンプトに入れます。**サブフォルダ**の `AGENTS.md` / `CLAUDE.md` は、そのフォルダ以下のパスに
  触れた最初のツール結果に、セッションごとに 1 回だけ付けます（外側のフォルダから順に。変更されたとき・コンパクション後・
  `/rewind` 後は再度。1 ファイル `instructions.max_file_bytes` 8 KB、セッション合計 `instructions.max_total_bytes` 32 KB。
  保護ファイルは付けません）。**`AGENTS.override.md`**（`CLAUDE.override.md` も）は同じフォルダの `AGENTS.md` を置き換えます:
  git に入れない自分用の版です。`instructions.nested` / `instructions.override = false` で無効
  リポジトリのスキル（`.github/skills/` など）も同じ扱いで、どのスキルのスクリプトも承認された `run_command` でしか実行されません
- トークンらしき文字列は UI・保存履歴・モデルへのツール結果でマスクします
- モデルが自分で URL を選んで取得するツールは提供していません（URL の取得は、ユーザーが入力した `#url:` だけ）

詳細は [docs/architecture.md](docs/architecture.md#安全性モデル)。

## 設定

既定値は [lua/coagent/config.lua](lua/coagent/config.lua) を参照してください。主な項目:

```lua
require('coagent').setup({
  model = nil,            -- nil = CopilotChat の設定値
  reasoning_effort = nil, -- nil（送らない）| 'minimal' | 'low' | 'medium' | 'high'（「推論の強さ」参照）
  hide_copilotchat_ui = true, -- CopilotChat は裏で使うだけ（ログイン案内でもチャット窓を開かせない）
  usage = {
    show_in_bar = true, refresh_after_task = true, -- 残量を winbar に表示
    hide_quotas = { 'Premium requests' }, -- 表示しない枠（旧方式のリクエスト課金の枠）
    show_tokens = true, -- 実行中タスクのリクエスト数・トークン数・キャッシュヒット率を winbar に表示（`6req 48k c91%`）
    show_request_usage = true, -- 応答ごとの内訳（in / cached / out）をタイムラインに表示
    rates = nil,        -- クレジットの概算用（下記「利用量とクレジット」）
  -- （cache = { keepalive = { enabled = false, interval_ms = 240000, max_ms = 1800000, min_input_tokens = 30000 } }:
  --  既定オフ。必要なときだけオンにしてタスク待機中にプロンプトキャッシュを保つ。「利用量とクレジット」参照）
    month_start_day = 1, -- 月間台帳: この日のローカル時刻 0 時に月が切り替わる（「月間の上限」参照）
    dir = nil,          -- 月間台帳のフォルダ。nil = stdpath('state')/coagent/usage
  },
  mode = 'supervised',
  plan = { default = false }, -- true: 新しいタスクはすべて計画フェーズから（/go で省略。「計画を先に確認する」参照）
  review = { model = nil, context_lines = 8, max_diff_bytes = 160 * 1024 }, -- /review（「diff のコードレビュー」参照）
  limits = { -- 暴走ループの歯止め（「タスクごとの上限」参照）
    on_limit = 'review',          -- 下の上限で、進み具合を確認して続行か一時停止かを決める（'pause': 常に一時停止）
    max_extensions = 3,           -- 確認のうえ続行する回数の上限（1 タスク）
    max_steps = 40,               -- 1 タスクあたりのモデル要求数（到達で一時停止、/resume で続行）
    max_tool_calls = 120,         -- 同上（ツール実行回数）
    max_duration_ms = 30 * 60 * 1000, -- 同上（実働時間。承認待ちと wait_process の待ち時間は含まない）
    max_identical_failures = 3,   -- 同一ツール呼び出しの連続失敗で停止
    max_identical_calls = 4,      -- 変更なしで同一呼び出しを繰り返したら停止
    max_consecutive_denials = 3,
    max_tool_output_bytes = 24 * 1024, -- モデルへ返す出力の上限（先頭+末尾を保持）
    max_task_tokens = nil, max_task_credits = nil, max_session_tokens = nil, -- トークン上限（達したら一時停止）
    max_monthly_credits = nil, max_monthly_tokens = nil, -- セッション・プロジェクトをまたぐ月間上限（「月間の上限」参照）
    budget_counts = 'billed_equivalent', budget_warn_at = 0.8,
  },
  commands = { default_timeout_ms = 120000, sandbox = 'auto', sandbox_all = false, target = 'terminal' },
  terminal = { local_commands = { 'git', 'rg', 'grep', 'ls' }, input_wait_ms = 10000 }, -- 「自分のターミナルで実行」参照
  auto = {
    workspaces = { '~/work/sandbox-repo' },
    allowed_commands = { { 'pytest' }, { 'npm', 'test' }, { 'cargo', 'test' } },
    writable_globs = { 'src/**', 'tests/**' },
  },
  -- judge モード（「judge モード」参照）: サンドボックスなし。固定ルールの後に judge モデル
  judge = {
    model = nil,              -- nil = ビルダーのモデル。安くて速いモデルを推奨
    timeout_ms = 15000,       -- 時間内に応答がなければ承認に回す
    workspaces = {},          -- ダイアログなしで judge モードにできる場所（auto.workspaces も有効）
    cache = true,             -- セッション中 (コマンド, cwd) ごとに判定を再利用
    max_context_bytes = 12000, -- judge に送る操作・コマンド・メモ・直近の操作の上限
    max_request_bytes = 8000, -- 依頼文（/plan approve のあとは承認したプランも）
    max_script_bytes = 24000, -- 実行するスクリプトの全文の上限。超えるものは先に全文をレビュー
    review_chunk_bytes = 60000, -- 長いスクリプトはこの大きさに分けてレビュー
    review_timeout_ms = 60000,
    tools = 'read',           -- judge が自分でファイルを読む（'none': coagent が渡すものだけ）
    max_tool_steps = 4, max_tool_result_bytes = 6000,
    on_ask = 'user',          -- 'agent': ask をあなたではなくエージェントに戻す
    max_sent_back = 3,        -- この回数続けて戻すと、承認か拒否をするまで ask があなたに来る
    max_sent_back_total = 20, -- セッションでこの回数戻すと、/judge resume まで同上
    hard_rules = 'judge',     -- ダウンロード・インストール・外のパスの読み取り（コマンド・読込ツール）を judge に回す（'ask': 必ず承認）
    instructions = nil,       -- judge への常設のルール（文字列か、行のリスト）
    pause_after = 3,          -- 承認なしで続いた「承認」判定の回数で一時停止（承認すると再開）。0 = しない
    allowed_paths = {},       -- 例: { '/data/imagenet', '../env' }: コマンド引数・読込ツール
    notify_on_allow = false,  -- 確認なしで実行したらベル
  },
  lsp = { attach_timeout_ms = 4000, request_timeout_ms = 10000, max_results = 100 },
  format_after_edit = false, -- false（既定）| 'changed' | 'file'（「AI が編集したファイルの整形」参照）
  format = { timeout_ms = 2000, filetypes = nil },
  -- 書込み/編集の結果に付ける新しい LSP 診断（「編集後の新しい診断」参照）
  diagnostics_after_edit = { enabled = true, min_severity = 'error', timeout_ms = 1500, max_items = 10 },
  -- max_lifetime_ms: バックグラウンドのプロセスはこの時間で終了。wait_process の最長の待ち時間でもある
  -- （experiments.monitor.enabled の間、実験の実行には適用しない。そちらは max_hours を参照）
  -- ログファイル（「バックグラウンドプロセスを見る」参照）: log_files = false で無効、log_dir で別のフォルダ
  -- （既定: git リポジトリでは .coagent/logs、それ以外は stdpath('state')/coagent/logs/<プロジェクト>）
  background = { max_processes = 3, max_output_bytes = 1024 * 1024, max_lifetime_ms = 2 * 60 * 60 * 1000,
    log_files = true, log_dir = nil, max_log_bytes = 50 * 1024 * 1024, keep_logs = 50 },
  session = { persist = true, save_tool_output = true },
  -- width: パネルの初期幅（割合または列数）。手で変えた幅（マウス、<C-w><、:vertical resize、:CoagentWidth、
  -- パネルの < / >）は、開き直し・端末のリサイズ・再起動をまたいで記憶します（remember_size）
  ui = { layout = 'vertical', width = 0.42, min_width = 36, max_width = nil, min_editor_width = 30, remember_size = true,
         icons = 'unicode', show_reasoning = false },
  prompts = {}, -- 独自のプロンプトテンプレート（「プロンプトテンプレート」参照）
  -- Agent Skills（「Agent Skills」参照）。paths は既定のリストを置き換える
  skills = { enabled = true, paths = { '~/.config/coagent/skills' }, repo = true, max_listed = 50, max_description = 200 },
  -- 実験ログ（「実験ログ」参照）。リストの設定は既定値を置き換える
  experiments = {
    enabled = true,
    from_ledger = true, -- 台帳の「How to run」の入口コマンドを実験として記録
    commands = { 'python[%d%.]*%s.-train[%w_%-%.]*%.py', 'torchrun%s', 'accelerate%s+launch%s' }, -- 追加の Lua パターン
    exclude = { 'pytest', '%-m%s+unittest' },
    metrics = { 'loss', 'val_loss', 'acc', 'accuracy', 'f1', 'auc', 'mae', 'rmse', 'epoch', 'lr' },
    patterns = { { pattern = 'Top%-1 acc ([%d%.]+)', key = 'top1' } }, -- 追加のメトリクス
    log_files = { 'lightning_logs/*/metrics.csv' }, -- 実行が書き出すメトリクスファイル
    max_diff_bytes = 100 * 1024,
    -- モデルが見守る実行（「見守られる実行」参照）。有効な間、実験の実行に寿命の上限はない
    monitor = {
      enabled = true,
      interval_ms = 20 * 60 * 1000, -- チェックポイントの間隔（wait_process の check_every_ms）
      stall_ms = 30 * 60 * 1000,    -- この時間出力がなければ異常
      patience = nil,               -- 任意: 改善しない評価の回数（nil = オフ）
      divergence_factor = 3,        -- loss が直近の最小値のこの倍を超えたら異常
      worse_margin = nil,           -- 任意: 同じエポックの過去のベストとの相対差（例 0.05; nil = 参考表示のみ）
      max_hours = nil,              -- 任意の絶対的な安全網（nil = なし）
      max_points = 100, trend_points = 5, tail_lines = 20,
      bar_sample_ms = 60 * 1000,    -- 再描画中の tqdm バーから指標の点を取るのは最短でこの間隔ごと
    },
  },
  ledger = {
    enabled = true,
    dir_in_repo = nil,  -- 例 '.coagent/ledger'（既定: stdpath('state')/coagent/ledger/<project>）
    auto_update = true, -- タスク・取り込んだ結果・実験のたびに小さな 1 リクエスト
    inject = true,      -- ローカルのタスクに要約（目標・状況・直近の決定）を付ける
    model = nil, update_model = nil, -- nil = 選択中のモデル
    recent = 10,        -- 表示とバンドルで全文を含める件数
    init_max_bytes = 160 * 1024, max_file_bytes = 24 * 1024,
  },
  references = { url = true, url_max_bytes = 32 * 1024, clipboard_max_bytes = 32 * 1024 },
  inline = { context_lines = 40, keymaps = { accept = 'ga', reject = 'gr', retry = 'gi', diff = 'gd' } },
  -- サブタスクを別のチャットに任せる（「サブタスクを別のチャットに任せる」参照）
  delegate = { location = 'repo', combined = true, language = 'en', download_dir = nil, review_imports = true, auto_followup = false, max_source_bytes = 2 * 1024 * 1024, kinds = {} },
  notify = { on = { 'approval', 'done', 'failed', 'limit', 'waiting', 'stopped' }, bell = true, desktop = false, only_when_unfocused = true },
})
```

独自ツールの追加: `require('coagent').register_tool({ name, kind = 'read'|'write'|'exec', description, schema, prepare, run })`。

### Neovim の中から設定を変更（/config, /update-config）

`setup()` の設定が土台です。あとから Neovim の中で変えた設定は 1 つの JSON ファイル（`settings_file`。既定は
`stdpath('state')/coagent/settings.json`、0600。dotfiles に置きたければその中を指定、`false` で無効）に保存し、起動の
たびに設定の上に重ね、すぐ反映します（キーマップ・バックエンド・ハイライトは再起動後）。

| コマンド | 内容 |
|---|---|
| `/config` | 設定ファイルの場所と、そこで変えた設定 |
| `/config get <パス>` | いま有効な値（`/config get limits`） |
| `/config set <パス> <値>` | 保存して反映。値は JSON（`300000`、`true`、`"文字列"`、`["make test"]`）か、そのままの文字列。リストは丸ごと置き換え |
| `/config unset <パス>` | `setup()` の値 / 既定値に戻す |
| `/config edit` | ファイルを開く。保存すると読み込み直す（JSON が壊れていれば反映しない） |
| `/config load <パス>` | ワークスペース内の JSON を非永続の **Project Configuration Overlay（L3）** として一時適用（`settings_file` は変更しない） |
| `/config reload` | 現在の Overlay JSON を再検証して再読み込み（失敗時は直前の有効な Overlay を維持） |
| `/config unload` | Overlay を解除して L0〜L2（`setup()` + `settings_file`）へ完全復元 |
| `/config status` | 永続設定パス、有効な Overlay（パス・SHA-256）、実効設定、およびセッション上書きとの優先関係を表示 |
| `/update-config <依頼>` | 普通の言葉で。例: `/update-config advisorを claude-sonnet-4.6 にして、監督を strict に`。1 リクエストで、モデルに既定値の説明（`config.lua`）・設定ファイル・いまの値を渡し、`set` / `unset` を提案させます。`パス: 変更前 -> 変更後` を見て「Apply」か「Cancel」を選びます。依頼があいまいなら聞き返します |

パスと型は既定値と照らして確かめます（`limits.max_tokenz` や `ui.width = "wide"` は拒否）。`backend` と `settings_file` は
ここでは変えられません。確認なしで実行される範囲を変える設定（`mode`・`auto.*`・`judge.*`・`commands.*`・`terminal.*` など）は
変更案に印を付けます。このファイルを書くのはあなただけで、リポジトリのファイルが書くことはありません。

#### Project Configuration Overlay（`/config load`）

```mermaid
flowchart LR
    L0["L0 既定値<br/>config.lua"] --> L1["L1 初期設定<br/>setup(opts)"]
    L1 --> L2["L2 永続設定<br/>settings_file<br/>(/config set)"]
    L2 --> L3["L3 一時 Overlay<br/>/config load json<br/>(プロジェクト単位)"]
    L3 --> L4["L4 セッション上書き<br/>:CoagentSettings<br/>:CoagentModel"]
    L4 --> L5["L5 タスク / ノード<br/>/runtime id task<br/>Graph ノード指定"]
```

> 右にある層ほど優先されます（**L5 が最優先**）。L3 Overlay と L4 セッション上書きは L2 の永続 `settings_file` を一切書き換えず、`/new default` は L3 Overlay を保ったまま L4 上書きだけをリセットします。

論文再現や比較実験（`off` / `critic` / `critic_loop`、Builder/Critic の Runtime 切替など）向けに、プロジェクト固有の JSON 設定を
Neovim 再起動や `settings_file` の変更なしに一時適用できます。

- **設定レイヤーの優先順位（右ほど優先）**: `L0 Default` → `L1 setup()` → `L2 settings_file` → **`L3 Project Configuration Overlay`** → `L4 Session Overrides`（`/runtime`・`/finalcheck`・`/model` など。`/new default` でリセット可） → `L5 Task / Node Overrides`
- **スコープとライフサイクル**: 同一プロジェクト内の新規セッション・再開では維持され、別プロジェクトへの切替や Neovim 終了で自動解除されます。別ファイルを `load` すると置換され、累積マージされません。
- **セキュリティ制約（明示 allowlist・非緩和原則）**: 自動読み込みは行いません（明示的な `/config load <path.json>` のみ。`.lua` やワークスペース外・symlink 脱出は拒否）。`backend`、`settings_file`、`mode`、`auto.*`、`judge.*`、`runtime.project_policies`、`runtime.allowed_runtimes`、`runtime.*.cmd`/`args`/`enabled`、`usage.dir`、`session.dir` は変更不可。Sandbox・readonly・承認要件・Ledger/Experiment 共有・ハード予算上限の緩和は拒否します。
- Overlay 適用中は永続設定の編集系（`/config set|unset|edit`・`/update-config`）は `/config unload` を求めます。タスク・Critic Loop・承認待ち・Task Graph の実行中は `load`/`reload`/`unload` を拒否します。

### render-markdown.nvim

パネルは filetype `coagent`（treesitter は markdown）です。render-markdown.nvim を使う場合:

```lua
require('render-markdown').setup({ file_types = { 'markdown', 'coagent' } })
```

## CopilotChat は裏方

CopilotChat.nvim は認証・通信の提供元として裏で使うだけです。

- エージェントの操作で CopilotChat のチャットウィンドウが開くことはありません（GitHub ログインのコードもエージェントのパネルと通知に表示）
- 利用量・残量は CopilotChat の情報取得処理（`gc` の情報表示と同じ）を裏で呼び、winbar（例: `chat 197/200 left`）と
  `:CoagentUsage` に表示します。タスク完了ごとに更新（CopilotChat 側で最大 5 分キャッシュ）。
  プランに含まれない枠は表示しません
- lazy.nvim では CopilotChat を `lazy = true` の依存にしておけば、エージェント起動時に読み込まれます
  （`:CopilotChat` も使いたい場合は `cmd = 'CopilotChat'` を残してください）

## 利用量とクレジット

現在の Copilot は、モデルごとの単価（100 万トークンあたりの USD。入力・キャッシュされた入力・キャッシュ書き込み・出力で別料金）で
トークンを AI クレジット（1 クレジット = $0.01）として消費する方式です（[Models and pricing](https://docs.github.com/ja/copilot/reference/copilot-billing/models-and-pricing)）。

- タスク実行中は winbar に `6req 48k c91%`（リクエスト数・合計トークン数・プロンプトキャッシュのヒット率）を表示します（幅が足りなければ省略）
- 応答ごとに、タイムラインへ `in 12k (cached 11k, 92%) · out 450 · reasoning 300` のような内訳を表示します
  （ツール呼び出しだけの応答は、そのツール項目の上に表示）。`cached` がキャッシュから読まれた入力で、ヒット率が低い応答は
  キャッシュが効かず履歴全体を読み直したことを示します。`usage.show_request_usage = false` で非表示
- **待っているあいだもキャッシュを保つ**（`cache.keepalive`、**既定でオフ** — バックグラウンドの自動 ping 送信を避けるため）:
  `cache = { keepalive = { enabled = true } }` で有効にすると、作業担当（lead）のリクエストが 4 分間ないあいだ直前のリクエストをもう一度送り
  （同じシステムプロンプト・ツール・会話に「OK とだけ返して」の 1 行を足したもの）、先頭をキャッシュに保ちます。返事は捨て、ツールも実行しません。
  会話が `min_input_tokens`（3 万）以上でキャッシュが効いていたときだけ送り、作業担当の最後のリクエストから `max_ms`（30 分）または
  キャッシュに当たらなかった時点で止めます。送った分は `:CoagentUsage` に役割 `keepalive` として計上します
- 内訳は API が応答に含める usage（`prompt_tokens` / `prompt_tokens_details.cached_tokens` / `completion_tokens` など）を
  読み取ったものです。リクエスト内容は変えません。API が内訳を返さない応答は合計だけになり、`cache not reported` と表示します
- タスク完了の項目と `:CoagentUsage` に、直近タスクとセッション全体（モデル別）の合計と内訳を表示。セッション全体の値はセッションと一緒に保存されます。
  `/compact summary` の要約リクエストはセッションにだけ数えます
- 正確な消費は `:CoagentUsage billing`（または `/usage billing`）で GitHub の請求ページ（https://github.com/settings/billing）を
  ブラウザで開いて確認してください。請求 API は呼ばず、追加のトークンも使いません

### クレジットの概算（任意）

coagent は単価を取得しません。`usage.rates` に料金表の値（USD / 100 万トークン）を書くと、概算を `≈N credits (estimate)`（winbar では `≈Ncr`）で表示し、
`:CoagentModel` の一覧にも単価を表示します。

```lua
opts = {
  usage = {
    rates = {
      -- 料金表の値をそのまま（キーはモデル ID。auto の場合は実際に使われたモデル ID）
      ['claude-sonnet-4.6'] = { input = 3.00, cached = 0.30, cache_write = 3.75, output = 15.00 },
      ['gpt-5-mini'] = { input = 0.25, cached = 0.025, output = 2.00 },
      -- default = { ... },  -- それ以外のモデル
    },
  },
}
```

計算式（1 リクエストごとの内訳を合計して計算）:

```
クレジット = ( (入力 − キャッシュ − キャッシュ書き込み) × input
             + キャッシュ × cached
             + キャッシュ書き込み × cache_write
             + 出力 × output ) ÷ 1,000,000 × 100
```

- `cached` / `cache_write` / `output` を省略すると `input` の単価で計算します
- 内訳が返らなかった応答は合計トークン数を `input` 単価で計算し、`(rough estimate)` と表示します
- reasoning トークンは出力に含まれるものとして出力単価で計算されます（API の出力トークン数に含まれます）
- Long context 料金（一定の入力量を超えた場合の割増）は反映しません
- 以前の `{ per_1k_tokens = n }`（1,000 トークンあたりのクレジット）形式も引き続き使えます

### 月間の上限

プランには毎月の AI クレジット枠があります。coagent は**自分自身の**リクエストを月ごとの小さな台帳に記録し、
すべてのセッション・プロジェクト・Neovim インスタンスをまたいで、1 か月に使う量が上限を超える前にエージェントを一時停止できます:

```lua
opts = {
  usage = {
    rates = { ... },        -- クレジットに必要（「クレジットの概算」参照）
    month_start_day = 1,    -- この日のローカル時刻 0 時に月が切り替わる（31 = その月の末日）
  },
  limits = {
    max_monthly_credits = 1900, -- 1 か月の推定クレジット（usage.rates がある場合だけ）
    max_monthly_tokens = nil,   -- 1 か月のトークン数（budget_counts に従う）。rates なしでも使える
  },
}
```

- モデルの応答ごと（全役割）に、推定クレジットとトークン数を `stdpath('state')/coagent/usage/<YYYY-MM>.json`
  （フォルダ 0700、ファイル 0600。`<YYYY-MM>` は期間が始まった月）に加算します。モデル別・プロジェクト別の合計も持ちます。
  ファイルは全インスタンスで共有し、書き込みのたびに読み込み → 加算 → 一時ファイル + rename で丸ごと置き換えるので、
  ファイルが壊れることはありません。2 つのインスタンスがまったく同時に書き込むと 1 回分の加算が失われることがありますが、
  もともと概算なので許容しています
- 今月の推定値が上限に達すると、ほかの上限と同じく次のステップの区切りで**一時停止**します（`paused (limit)`、`'limit'` 通知）。
  エージェントが起動した学習は動き続けます。タスクごとの上限と違い、`/resume` しても月の集計はリセットされません。
  先に上限を上げる（`/budget month 2500`）か今月だけ無効にして（`/budget month off`）ください。そのままだと何も使わずに再び一時停止します。
  `budget_warn_at` で 1 回お知らせします
- `/budget month <n|off|default>` で今月のクレジット上限を変更します。月のファイルに保存されるので全インスタンス・全プロジェクトに効き、
  月が変わると設定値に戻ります（`default` で設定値に戻す）
- `/budget` と `:CoagentUsage` に `this month (estimate): 312 / 1900 credits, since 2026-10-01` のように表示し、トークン数と
  上位のモデル・プロジェクトも示します。月間上限があるときは winbar にも `mo 312/1900cr` を表示します（パネルが狭いと最初に省略）
- **数えるのは coagent 自身のリクエストだけ**です。同じ枠を使う VS Code、CopilotChat のチャット、ほかのツールは含みません。
  クレジットは `usage.rates` からの概算です。正確な数値は GitHub の請求ページ（`:CoagentUsage billing`）で確認してください
- `usage.rates` がないとクレジットの概算はできません。`/budget` と `:CoagentUsage` にそう表示し、`max_monthly_credits` は効かず、
  `max_monthly_tokens` があればそれを代わりに使います。rates なしで行ったリクエストは「rate のないトークン」として表示し、
  クレジットの合計には含めません

### 旧方式の料金倍率（multiplier）

Copilot のモデル一覧 API は旧方式（リクエスト回数による課金）の倍率 `billing.multiplier` も返しますが、現在のトークン課金とは対応しません。
既定では表示せず、旧方式の契約の場合だけ `ui.show_multiplier = true` で `(legacy x1)` のように表示できます。

### 統合 Runtime 対応モデルピッカー（`:CoagentModel`・`/model`）

`:CoagentModel [role|refresh]` と `/model [role|refresh]` で、複数の実行 Runtime にまたがって役割ごとの `(runtime, model)` を統一画面から設定できます。

- **役割選択画面**（引数なしで `:CoagentModel` / `/model`）: `Builder`、`Lead`、`Final Check — Critic`、`Final Check — Gate`、`Supervisor`、`Prompt Director`、`Task Director`（および設定済みの `Explorer` / `Advisor` / `Strong Model` / `Worker Strong`）について、有効な `model (Runtime)` と `On` / `Off` を一覧表示します（`final_check = 'critic_loop'` でも `Final Check — Critic` は `On` 表示）。`Off` の役割も自動で有効化せずに事前設定できます。
- **Runtime とモデルの違い**: **Runtime**（`Copilot` / `Codex` / `Antigravity`）は実行ハーネス・認証・サンドボックス・課金単位を決め、**モデル**はその Runtime 内で使うモデル ID を指定します。候補は `(runtime, model_id)` 単位で区別され、異なる Runtime 間で重複統合しません（例: `GPT-6.1 Sol (Copilot)` と `GPT-6.1 Sol (Codex)` は別項目として表示）。Copilot の単価・旧倍率（`legacy xN`）は **Copilot モデルのみ** に表示されます。
- **役割別の外部 Runtime 対応とポリシー遵守**:
  - 外部 Runtime に対応している役割は `builder`・`critic`・`gate`・`supervisor`・`director`（`prompt_director`）・`task_director` です。ネイティブ専用ロール（`lead`・`worker_strong`・`strong`・`explorer`・`advisor`）は Copilot モデルのみを表示します。
  - `runtime.allowed_runtimes`・`runtime.project_policies`・`runtime.use_for_orchestration = false`（オーケストレーション系ロール）・`enabled = false`・`held = true`（`claude_code`）で禁止された Runtime に対してはモデル取得処理やサブプロセス起動を一切行いません。**Copilot のみの環境**では従来どおり Copilot モデル（`auto`・単価表示含む）のみが表示されます。
- **モデルカタログ取得と未対応時の挙動**:
  - 各 Runtime の公式メタデータ API（CopilotChat `/models`、Codex App Server `model/list`、Antigravity ACP `session/options` / `session/new` — LLM 推論呼び出しはゼロ）を並列取得し、60 秒間キャッシュします。`Refresh model catalog` または `/model refresh` で再取得できます。
  - 一部の Runtime がタイムアウト・未対応（Antigravity の `stream-json` など）になっても他 Runtime の選択は妨げられず、設定済みモデルは `[configured / unverified]` として選択可能です。
- **L3 Overlay と L4 セッション上書きの関係**:
  - モデルピッカーの変更は **L4 セッション上書きのみ** に反映され、`settings_file` や適用中の L3 Project Configuration Overlay（`/config load`）は書き換えません。セッション保存・復元にも対応します。
  - 役割のピッカー内の `Reset to configuration default` でその役割だけ L0〜L3 の既定値へ戻せます。`/new default` は有効な L3 Overlay を保ったまま全 L4 上書きをリセットします。
  - 役割別の Runtime 設定キー: `roles.critic_runtime` / `roles.gate_runtime` / `roles.supervisor_runtime` / `roles.prompt_director_runtime` / `roles.task_director_runtime`（L3 Overlay でも指定可）。

## モデルの役割分担（任意）

coagent では、**Runtime 非依存の外側ロール**（`:CoagentModel` で Copilot / Codex / Antigravity を個別に割当可能）と、**Native ハーネス専用の役割プリセット**（Copilot の内部ツールループ専用）を明確に分けています。

```mermaid
flowchart TB
    subgraph OuterRoles["Runtime 非依存の外側ロール (Copilot / Codex / Antigravity を :CoagentModel で割当)"]
        direction LR
        PDir["Prompt Director<br/>(実行前の仕様整理)"]
        TDir["Task Director<br/>(Task Graph 計画)"]
        Bld["Builder<br/>(主実装担当)"]
        FC["Final Check<br/>(Gate / Critic / Critic Loop)"]
        Sup["Supervisor<br/>(最終目標の達成確認)"]
        PDir --> Bld --> FC --> Sup
        TDir --> Bld
    end

    subgraph NativePresets["Native ハーネス専用プリセット (Copilot 専用 — :CoagentRoles)"]
        direction LR
        Single["single<br/>(既定)"]
        Adv["advisor<br/>+ Supervision (light/standard/strict)"]
        Exp["explorers<br/>(並列の読取専用調査)"]
        Full["full<br/>(explorers + advisor)"]
        Lead["lead<br/>(Lead -> Worker 委譲)"]
    end

    Bld -. "runtime = native 時" .-> NativePresets
```

既定（`single`）は `:CoagentModel` で選んだモデル 1 つですべてを行います。`:CoagentRoles` で役割分担を選べます。

| プリセット | 構成 |
|---|---|
| `single`（既定） | 選んだモデルだけ |
| `advisor` | 作業担当 ＋ アドバイザー（`roles.supervision` の節目で作業担当を監督。下記「監督」） |
| `explorers` | 作業担当 ＋ 調査担当（`explore` ツール。読み取り専用のサブエージェントを並列実行） |
| `full` | 作業担当 ＋ 調査担当 ＋ アドバイザー |
| `lead` | **強いモデルが主導**（計画・判断・確認）し、作業のまとまりを選択中のモデルの**作業役（worker）**に任せる（`worker` ツール）。調査担当も使える。下記「主導役と作業役」 |

- 役割ごとのモデルは `:CoagentModel`（役割を選んでからモデルを選択）か設定の `roles.explorer_model` / `roles.advisor_model` で指定。
  未指定なら選んだモデルを使います
- **役割ごとに別の会話履歴**を持ち、受け渡すのは要約だけです。調査担当は「調べる内容」だけを受け取り `path:line` 付きの要約を返し、
  アドバイザーは計画・差分・失敗出力の要約だけを受け取ります（作業担当の全履歴は送りません）。どの履歴も追記のみなので
  プロンプトキャッシュが効きやすく、作業担当のモデルはタスク中に変わりません
- 代償として要約で細部が落ち、調査担当・アドバイザーの分だけトークンの消費が増えます（それぞれの履歴は追記のみなのでキャッシュは効きます）
- `fallback_models = { 'auto' }` のように指定すると、選んだモデル自体が一時的な制限やポリシーで使えないときだけ切り替えます（401 や、枠切れ・課金・セカンダリレート制限・アカウント停止などのアカウントレベルの制限を検知したときはフォールバックも再試行もせず即座に停止します）。429 で再試行するときはサーバーの `Retry-After` を尊重します
- AGENTS.md などリポジトリ内の文書からはモデルを変更できません（費用に直結するため設定でのみ指定）
- winbar に実際に使われたモデル（`auto→gpt-4.1`）と `roles:…` を表示、`:CoagentUsage` に役割別のリクエスト数

```lua
opts = {
  model = '中くらいのモデルのID',              -- 作業担当: 作業の大部分（ID は :CoagentModel の一覧から）
  roles = {
    preset = 'full',
    explorer_model = '安くて速いモデルのID',    -- 並列の読み取り専用の調査
    advisor_model = '最も強いモデルのID',       -- roles.supervision の節目でレビュー
    explorer_effort = 'low', advisor_effort = 'high',
  },
  fallback_models = { 'auto' },
}
```

**費用について。** トークンの大半は作業担当が使います（毎ステップ、全履歴（ほとんどはキャッシュ）とツール出力を送るため）。
アドバイザーが受け取るのは節目ごとの短い要約（依頼・計画・差分・失敗出力・根拠・指標。`roles.advisor.max_brief_bytes` で上限）
だけで、専用の追記のみの履歴で動きます。そのため、強いモデルを作業担当にするよりずっと安く、重要な判断だけ強いモデルに
見てもらえます。安いモデル 1 つだけの場合と比べると、そのレビュー分が増えます（下の表）。調査担当は大きな検索結果を作業担当の
履歴に入れないので、作業担当の消費を抑えます。

### Prompt Director（`roles.prompt_director`、`/director`）

Prompt Director は、ユーザーの入力と Lead / Builder の実行開始のあいだに入るオプトイン（既定無効）のモデルロールです。
ユーザーが開始したタスクにつき原則 1 回だけ起動し、直近の会話・プロジェクト台帳・Capability Catalog・Skills を参照して
**何を達成すべきか**を構造化 **Task Spec (v1)** に整理します。詳細な実装手順や計画立案は Lead / Builder に委ねます。

- **プリセット非依存**: `single`・`advisor`・`explorers`・`full`・`lead` のすべて（および `readonly` モード）で併用可能
- **元のユーザー指示を不変に保持**: 元の入力はそのまま保持され、Director の生成結果と矛盾する場合は常に元のユーザー指示が優先されます。生成結果は折りたたみ可能な独立タイムライン項目として表示されます
- **厳格な読み取り専用**: `read_file`・`search`・`glob`・LSP 参照・`use_skill`・`experiments` および読み取り専用の `ledger`（`read` / `search` のみ）しか使えず、ファイル編集やコマンド実行はできません。リポジトリ内の文書やツール出力は信頼されていないデータ（DATA 境界）として隔離されます
- **モード**:
  - `auto`（既定）: `enhance` は補助指示を添えて自動実行、`passthrough` は元の指示のまま実行、`clarify` は確認事項を提示して実行前に停止
  - `review`: 生成した Task Spec を提示して一時停止し、`/director approve`（`a`）・`/director edit <文>`（`gi`）・`/director skip`（元の指示で実行）・`/director discard`（`d`）を選択可能
- **既存ループとの共存**: ツール呼び出しごと・Supervisor の継続指示・承認済み `/plan` の実行では再実行されません。Supervisor には参照用として Task Spec が渡されます（Director が足した条件だけで不要な継続はしません）。消費トークンは `director` ロールとして計測され、タスク・セッション・月間予算に含まれます
- **操作**: `/director on|off|auto|review|default`、`/director <task>`（1 回だけ有効）、`/director approve|edit|skip|discard`、`:CoagentDirector`、`/model director`

```lua
opts = {
  roles = {
    prompt_director = {
      enabled = false,           -- 既定は無効（オプトイン）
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

### Research Mode（`research`、`/research`）

Research Mode は、科学技術研究・機械学習研究・実験的アルゴリズム開発を継続的に支援するオプトイン（既定 `research.enabled = false`）の研究プロファイルです。既存の汎用ハーネスを壊さずに **Research Profile + Evidence Ledger + 必要時のみの有界 Research Loop** のハイブリッド構成で統合しています（設計詳細は [`docs/research-mode.md`](docs/research-mode.md)）。

- **通常モードへの影響ゼロ**: 無効時は同梱の研究 Skills・プロンプト・科学的レビュー基準・追加コンテキストは一切入りません。
- **分野非依存の研究方法論 Skills（11 種同梱）**: Research Mode 有効時のみ `skills/research/*/SKILL.md` を段階的開示（`use_skill`）で利用可能になります（優先順位 `user > repo > builtin` のため、機械学習・DNN 軽量化・IMU・SLAM/VIO・センサフュージョン・3D 再構成などの分野固有 Skill は既存のユーザー/リポジトリフォルダへ独立して追加・上書き可能）。
- **研究説明図の作成**: PaperVizAgent に着想を得た Python/Matplotlib による手法・処理フロー・モデル構造図の作成 Skill とスタイルガイドを同梱。描画コードと図は対象研究リポジトリに都度生成し、画像生成 API は不要。[使い方](docs/research-figures.md)。
- **Research Ledger / Evidence Ledger（`research.md`）**: 既存 Project Ledger 内に `RQ -> H -> EP -> EXP-#* -> EV -> CLM` の追跡可能な記録と出典検証付き先行研究（`PW-*`）、否定的結果（`negative_result`）の保存、根拠欠如のローカル監査（`research_audit`）、既存実験との重複検出（LLM 消費ゼロ）を統合。
- **Director 研究レンズ & 科学的レビュー**: Prompt Director に研究観点（`spec.research`）を付与し、`Critic` / `Supervisor` に科学的妥当性チェック（リーク・ベースライン公平性・統計妥当性・再現性・因果と相関・代替仮説・否定的結果・引用検証・過剰主張）を追加。必要時のみ 2 視点レビュー（Methodologist + Skeptic）も選択可能。
- **実行粒度と有界 Research Loop**: `advisory`（軽量な相談）/ `planning` / `execution` / `iterative` を切替可能。反復実行（`/research loop start <目標>`）は最大反復回数・時間上限・トークン予算・仮説解決（supported/refuted）・連続新知見なし停止・研究課題変更の承認ゲートで制御されます。
- **Research Init & 差分更新（[`docs/research-init.md`](docs/research-init.md)）**: `/research init [--dry-run|--local|--apply|--path <dir>]` で既存・新規研究リポジトリをハイブリッド方式（既存 Ledger・`experiments.jsonl`・CSV/JSON/JSONL 結果・ログ・設定・Markdown・任意 PDF の決定論的抽出＋必要時のみ 1 回のヘッドレス・ツールなし LLM 構造化＋承認反映 `/research init apply` / `discard`）で `research.md` へ取り込みます。信頼度（`observed_by_coagent` / `historical_log` / `report_claimed` / `code_inferred` / `researcher_interpretation` / `llm_inferred` / `unverified`）と出典位置を保持し、矛盾は上書きせず明示記録、手動編集は `/ledger review` と `/ledger undo` で保護、変更がないときの `/research refresh` は LLM 呼び出しゼロで終了します。
- **操作**: `/research on|off|default|status|next`、`/research init [--dry-run|--local|--apply|--path <dir>|status|apply|discard]`、`/research refresh [--dry-run|--local|--apply|--path <dir>]`、`/research mode <advisory|planning|execution|iterative>`、`/research rq <研究課題>`、`/research plan [主題]`、`/research analyze [実験]`、`/research review [--multi] [対象]`、`/research report [主題]`、`/research loop [start <目標>|stop|status]`、`:CoagentResearch`。

```lua
opts = {
  research = {
    enabled = false,                 -- 既定は無効（オプトイン）
    granularity = 'advisory',        -- 'advisory' | 'planning' | 'execution' | 'iterative'
    builtin_skills = true,           -- 有効時に同梱の skills/research/* を利用可能にする
    evidence_ledger = true,          -- research.md（Evidence Ledger）と選択的ダイジェストを有効化
    scientific_review = true,        -- Critic / Supervisor に科学的妥当性チェックを追加
    multi_perspective_review = false,-- 任意: 2 視点（Methodologist + Skeptic）レビュー
    director_lens = true,            -- Prompt Director に研究観点の整理を追加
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

### Evidence-driven Loop & Task Graph Engine（`evidence_loop`、`graph`、`/graph`）

LLM 自身の自己評価だけに依存せず、客観的な検証結果と明示的な実行制御によって複雑な開発・研究タスクの信頼性を高めるオプトイン機構です（既定 `evidence_loop.enabled = false`、`graph.enabled = false`）。設計・安全性・A/B/C/D 比較評価の詳細は [`docs/evidence-loop-task-graph.md`](docs/evidence-loop-task-graph.md) を参照してください。

- **Evidence-driven Loop（`evidence_loop`）**: 終了コード・テスト成否・ビルド結果・成果物検証・実験ログ・Research Ledger などの決定論的証拠を、`model_inferred` な評価（Critic / Supervisor や自己申告）と厳格に分離します。実行成否（`execution_status`）・検証成否（`verification_status`）・目的達成度（`goal_status`）を独立管理し、研究仮説の棄却（`hypothesis_refuted`）を実行エラーと区別したうえで、`SUCCESS / RETRY / REPAIR / REPLAN / NEED_USER / STOP` を同一失敗繰り返し・進捗停滞ブレーキ付きで制御します。
- **Task Graph Engine と Task Director（`graph`、`roles.task_director`）**: Task Director がバージョン付き Task Graph（`agent` / `verify` / `decision` / `approval` / `terminal`）を生成し（単純なタスクや相談は `single_task` として通常ループへフォールバック）、実行前に `TaskGraph.validate()` が不正な条件式（任意 Lua 禁止）・無制限ループ・権限／予算昇格・承認済み制約の欠落を厳格に拒否したうえで、決定論的な Lua エンジンが実行します。
- **論理タスク予算・安全な再開・動的再計画**: Graph 全体を 1 つの論理タスク予算として合算管理し、再計画（`revision` 更新・差分表示）やセッション再開時も完了済み Node の成果物を再利用します（重複実行防止）。実行中に中断された Node は副作用未確認として `blocked` になり、`/graph resume retry` または `/graph resume skip` の明示確認を求めます。
- **操作**: `/graph [status|on|off|default|mode <auto|review|off>|approve|reject|edit|stop|resume [retry|skip]|replan [note]|research <goal>|<task>]`、`:CoagentGraph`、`/model task_director`。
- **効果検証**: `EVAL_SUITE=graph make eval` で `A`（既存 Agent Loop）/ `B`（+Evidence Loop）/ `C`（+Task Graph）/ `D`（+Adaptive Replan）を比較評価できます（既定 Mock、オプトインで `EVAL_MODE=live`）。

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

### 継続的コード・研究資産の統合（`consolidation`、`/ledger`、`/exp`、`/research`）

既存の Prompt Director・Experiment Log・Ledger Audit・Research Ledger を拡張し、コードの肥大化予防・実験の完全再現性・検証付き統合（Verified Consolidation）・研究知識の正規化を一貫して扱う仕組みです（`nanolize` 着想、詳細は [`docs/continuous-consolidation.md`](docs/continuous-consolidation.md)）。自動統合は**既定でオフ**（`consolidation.auto = false`）です。

- **Lean Coding**: Prompt Director の `TaskSpec.lean_guidance`（実行タスクのみ）および既定プロンプトに既存機能の再利用・最小実装・意図的に異なる研究手法の分離方針を組み込み。任意で同梱スキル（`consolidation.builtin_skills = true` → `skills/consolidation/verified-consolidation/SKILL.md`）も有効化可能。
- **実験ライフサイクルと非破壊アーカイブ（`/exp manifest|reproduce|archive`）**: Experiment Manifest v1（非破壊の未コミットパッチ＋秘密鍵・モデル重みを除外した未追跡スナップショット、環境指紋、4 段階の再現性 `complete|unverified|partial|unavailable`）を記録。古い実験を削除せず `experiments-archive.jsonl` へ移動して ID・検索を維持し、承認制の隔離 worktree 再現実行（`code_reproduced` と `result_reproduced` を分離記録）に対応。
- **拡張 4 領域読み取り専用 Audit（`/ledger audit --local|--deep`、`/research audit`）**: Code Audit（定量指標・差分キャッシュ・薄いラッパー・Capability 再実装検出）、Experiment Audit、Knowledge Audit（棄却仮説の再提案・主張矛盾・適用条件欠落・解決済み RQ の残タスク）を統合し、構造化候補 `CON-NNN`（`candidates.json`）を生成。
- **Verified Consolidation（`/ledger consolidate list|show|--freeze|--verify|--accept|--reject|<CON-NNN>`）**: ベースラインと検証テストの SHA-256 凍結・改ざん検出、独立検証、定量削減ゲートを経て Ledger へ反映。
- **研究知識の正規化とダイジェスト軽量化（`/research normalize`）**: 重複 `CLM-*` を代表 Claim へ非破壊リンク（`superseded`）し、全 `CLM-*`/`EV-*` ID と否定的結果・反証を保持したまま通常タスクのコンテキスト消費を削減。
- **定量評価**: `EVAL_SUITE=consolidation make eval` で 5 条件（`Baseline` / `LeanCoding` / `Consolidated` / `LedgerOptimized` / `Full`）× 10 指標と損益分岐タスク数を比較可能。

### Budget-Aware Counterfactual Model Routing（`routing`、`/route`）

タスク達成率と成果物品質を維持・向上させながら、再試行・レビュー・反実仮想評価の追加コストを含む**長期的な総実行コストを削減**するためのオプトイン機能です（既定 `routing.mode = 'disabled'`。通常コーディング・調査・分析・Research Mode に共通して利用可能。設計詳細は [`docs/counterfactual-routing.md`](docs/counterfactual-routing.md)）。

- **5 つの利用モード**: `disabled`（既定・オーバーヘッドゼロ）→ `observe`（OPE 対応の実測ログ記録のみ）→ `recommend`（LLM 消費ゼロの事後推定・方法 A）→ `evaluate`（VoI スケジューラ + 予算内の選択的比較評価・方法 B/C）→ `adaptive`（Empirical-Bayes + UCB による品質下限・コールドスタート保護・バージョン劣化減衰付き適応ルーティング）。
- **閉ループ反実仮想評価（方法 B / C）**: 方法 B は副作用ゼロの単発境界（`director` / `plan` / `review` / `qa`）のみを再実行しタスク全体の成功率と混同しません。方法 C は Git worktree（非 Git は一時コピー）で完全隔離した閉ループ分岐再実行を行い、同一モデル対照再実行（`control`）や承認ゲート付きのタスク救済（`/route apply` / `/route discard`）にも対応します。
- **Execution Routing（`routing.execution`・オプトイン）**: 単一モデルの選択にとどまらず、タスク単位で**実行構成（Execution Profile：`single_cheap` / `single_strong` / `lead_worker` / `consultative`）**と実行途中の安全境界遷移（`execution_control`）を最適化します（`session.roles` / `session.model` は汚染しません）。保護された読み取り専用 Task Context（`CTX-REQUEST` / `CTX-SPEC` / `CTX-PLAN`）、双方向相談ツール `consult`（ローカル解決 → 非再帰サイド相談 → Main Lead エスカレーション）、モデル別金銭コスト集計、構成単位の反実仮想分岐評価および 6 方策比較スイート（`lua/coagent/eval/execution_routing.lua`）を備えます。
- **安全性と透明性**: ユーザーによる明示的なモデル・構成固定（`/model`、`/strong`、`:CoagentRoles`）を常に優先。許可された候補モデルのみを対象とし、モデル別の金銭コスト（`usage.rates`）・トークン代理評価・使用量欠損を厳格に区別します。評価予算上限と ROI 自動ブレーキ、ポリシーの `/route rollback` / `/route reset` を備えます。
- **操作**: `/route [status|mode <m>|models|profiles|exec <status|on|off|economy|balanced|quality>|recommend|eval [last|<id>] [model|topology] [partial|branch|rescue|control]|budget|policy|rollback|reset|apply|discard]`、`:CoagentRoute`。

```lua
opts = {
  routing = {
    mode = 'disabled', -- 'disabled' | 'observe' | 'recommend' | 'evaluate' | 'adaptive'
    candidates = { 'claude-sonnet-4.6', 'gpt-5-mini' },
    min_quality = 0.70,
    execution = {
      enabled = false, -- オプトイン：Execution Profile 選択と動的遷移を有効化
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

### 主導役と作業役（`roles.preset = 'lead'`）

監督（advisor）はレビューなので、判断するのは安い作業担当のままです。`lead` では強いモデルが主になり、手を動かす部分を
安いモデルに任せます。

```text
/config set roles.preset lead
/config set roles.lead_model claude-sonnet-4.6     # 主導役（未設定なら roles.strong_model、次に roles.advisor_model）
/model builder                                       # 作業役 = 選択中のモデル（または roles.worker_model）
```

- **主導役**がタスクを進めます。必要なものを読み、計画を立て、まとまった作業を `worker` ツールで任せます（数ファイルにまたがる
  変更の実装、テストを通すまでの修正、実験の準備と開始、結果の収集など）。依頼は自己完結させます（目的・ファイル・決めたこと・
  制約・完了条件 `done_when`）。判断（方針・評価の手順・次に何を試すか）は手放しません
- **主導役は自分でファイルを編集せず、コマンドも実行しません**（`roles.lead_hands = false`、既定）。編集とコマンドのツールを
  持たないので、変更とコマンドは 1 行の修正も含めてすべて安いモデルの作業役に回り、主導役は coagent が報告に付ける差分と
  結果を確認します。主導役が 1 歩進むたびに、それまでの会話全体を主導役のモデルの単価で送り直すので、節約の多くはここから
  来ます。`roles.lead_hands = true` にすると、小さな作業は主導役が自分で行う以前の動きに戻ります
- **作業役が失敗したら、強い作業役へ**（`roles.worker_strong_model`、既定 `nil` = なし）: 安い作業役でうまくいかなかった依頼を、
  別の強いモデルの作業役に回します。いつ回すかは主導役ではなく coagent が決めます（主導役に自由に選ばせると、ほとんどの依頼が
  強い方へ流れるため）。`roles.worker_strong` で調整します:
  - `after_failures`（既定 2）: 依頼が続けてこの回数失敗したら、次の依頼は強い作業役が受けます。失敗とは、報告がないまま
    終わった、ステップ上限に達した、最後に実行したコマンドが失敗した、または主導役が次の依頼に `corrects_previous: true`
    （前の依頼の直し）を付けた、のどれかです
  - `after_critic`（既定 `true`）: 最終確認 `critic` の指摘を受けたら、次の依頼は強い作業役が受けます。安い作業役がまた
    間違えると、高い critic をもう一度呼ぶことになるためです
  - `lead_requests`（既定 1）: 主導役が `strong: true` と理由 `why` を付けて頼める回数（タスクごと）。超えた分は安い作業役で
    実行し、報告にそう書きます
  - 依頼が成功すると安い作業役に戻ります。強い作業役は空の会話から始めます。強い作業役でも失敗したときは、同じ依頼を送り
    直さず、依頼を考え直すか、止めてユーザーに伝えるよう主導役に伝えます（主導役が自分で作業する道は開きません）
- **作業役**は通常のツール（読み込み・編集・コマンド・実験）を持ちます。すべての操作は主導役と同じ仕組みを通ります: 権限モード、
  承認（理由付きの `d`、タスク全体を止める `D` も）、judge、変更の記録と `/rewind`、読んでから編集する規則、トークン予算。
  タイムラインには `worker · Edit a.txt` のように表示されます。作業役がさらに作業役を呼ぶこと、別のチャットへの委任、ループの
  操作はできません
- **依頼ごとに新しい作業役。続けた方が得なときだけ続ける**: 依頼のたびに、空の会話の作業役が始まり、必要なファイルを読み直します。
  同じファイルへの続きの作業や直し直しなら、主導役は `continue_previous = true` を付けて、前の作業役に読んだ内容と実行結果を
  持たせたまま続けさせられます。報告には作業役の会話の大きさが出るので、主導役はそれを見て選びます。続けた作業役は毎回その
  会話全体を送り直すため、`roles.worker.max_continue_tokens`（30000）を超えていれば新しい作業役で始め、報告にその理由を書きます。
  作業役のモデル・権限モード・指示が変わったとき、前の作業役が報告で終わらなかったときも新しく始めます。最終確認 `critic` の
  指摘を受けたときは、前の作業役を文脈ごと続けられる場合に、そのことを主導役に伝えます
- **主導役が確認します**: 作業役の報告には coagent 自身の記録（各操作とその結果、変更したファイル、作業役の変更の差分）が付き、
  主導役は先に進む前にそれを確かめ（差分・`read_file`・テスト出力）、違っていれば直す依頼を出すよう指示されています
- **主導役が自分で読むもの**: コストがかかるのは読むことそのものより、読んだ内容を抱え続けることです。主導役が読んだものは、
  その後の主導役のリクエストのたびに強いモデルの単価で送り直されます。そこで、場所を探すことや長いファイルにざっと目を通す
  ことは作業役・調査担当に任せます。その報告には指している行の短い引用（`path:line` と原文 1〜3 行）が付くので、主導役は
  ファイルを読まずに場所を確かめられます。主導役が読むのは、判断や確認に使う箇所（loss・metric・データ分割・インターフェース
  など重要な行、引用がおかしいと思ったところ）だけです。場所が間違っていても、狭い範囲をもう 1 回読む程度の損で済みます。
  これは `roles.lead_reads` で強制します: `read_file` / `recall_output` 1 回あたり `max_lines`（300）行まで、1 タスクで
  `budget_bytes`（60 KB）を超えたら 1 回 `verify_lines`（40）行まで。拒否したときは、範囲を絞るか任せるようモデルに伝えます。
  `:CoagentUsage` に、役割ごと（主導役・作業役・調査担当）にコンテキストへ読み込んだ量と、主導役のタスク予算の使用分を表示
- 計画フェーズ（`/plan`）では作業役は読み込み系のツールだけなので、作業役に調査させて計画は主導役が書く、という使い方もできます
- **トークン**: ファイルの中身・長いログ・やり直しは、安いモデルの作業役の短い履歴の中だけに残ります。主導役の履歴（主導役の
  リクエストのたびに送り直される）には依頼と報告しか入らず、主導役のリクエスト数も、すべて自分でやる場合よりずっと少なくなります。
  強いモデル単独（`/strong`）よりかなり安く、安い作業担当＋アドバイザーよりは高くなります。1 行の修正を依頼すると自分でやるより
  高くつくので、そうした作業は主導役が自分で行います。`:CoagentUsage` では主導役（builder の行、強いモデル）と `worker` を分けて表示
- 主導役は `roles.advisor_effort`、作業役は `roles.builder_effort` を使います。作業役は依頼ごとに `roles.worker.max_steps`（30）回まで
  リクエストできます。選択中のモデルと違う主導役のモデルが無いときは、選択中のモデルだけで実行します（お知らせを表示）

### 最後の確認（final_check）

`roles.preset` はタスクの間の体制を、`roles.final_check` はタスクを終える前の確認方法を決めます。どの preset とも組み合わせられます。
`/finalcheck <名前>` でこのセッションの設定を変え、`/finalcheck <名前> <task>` でそのタスクだけに適用します（`/go` と同じく計画フェーズなし）。

| final_check | 動き | タスクの最後にかかるトークン |
|---|---|---|
| `off`（既定） | 独自の確認はしない（アドバイザーがいれば、その最終レビュー） | なし |
| `gate` | 品質ゲートが下書きを読み、`LGTM` なら終了、`ESCALATE` なら強いモデルが引き継いで修正する。同じチェックが 2 回続けて失敗したときは、ゲートに聞かずに引き継ぐ。Copilot Fusion の Cascade に相当 | ゲートは 1 リクエスト（入力 3〜8k トークン程度）。引き継ぐと、会話全体が強いモデルの料金で新規入力になる |
| `critic` | 独自の履歴と読み取り専用ツールを持つ批評役が下書きをレビューし、書いたモデルが 1 回だけ修正する。2 回目のレビューはない。Fusion の Critique に相当 | 批評役は 1〜5 リクエスト（各入力 3〜8k トークン程度）と、修正の分 |

```lua
roles = {
  final_check = 'gate',            -- または 'critic'
  strong_model = '強いモデルのID',  -- gate: 引き継ぐモデル
  gate_model = nil,                -- nil = strong_model、なければ主導役のモデル
  critic_model = nil,              -- nil = strong_model、なければ主導役、なければ書いたモデル自身
}
```

| preset | `gate` | `critic` |
|---|---|---|
| `single`、`explorers` | 強いモデルが引き継ぐ | 別のモデルがレビューする |
| `advisor`、`full` | 途中はアドバイザーが監督し、最後は最終レビューの代わりにゲートが判定する | 途中はアドバイザーが監督し、最後は最終レビューの代わりに批評役がレビューする |
| `lead` | 主導役が自分で修正する | `roles.critic_model` がレビューする。未設定なら主導役と同じモデルが新しい文脈でレビューする（worker のモデルには下げない） |

- `/strong` のタスクは `lead` の行と同じ動きになります。
- 1 タスクにつき最大 1 回です。ファイル変更のない短い回答（`answer_min_chars` の 400 文字未満）と計画は確認しません。ゲートと批評役は `BLOCK` を使えないので、最後の段階でもアドバイザーに止めさせたいときは `off` にしてください。
- 動かないのはモデルが足りないときだけです。`gate` には強いモデルか主導役、`critic` には 2 つ目のモデルが必要です。
- 批評役は常に、書いたモデルの履歴を持たない新しい文脈で始まります。`critic_model` は書いたモデルと同じでもそのまま使い、書いたモデルより下のモデル（lead のときの worker のモデル）には下げません。弱い批評役は本物の誤りを見逃し、誤った指摘を増やすためです。書いたモデルと同等以上で、別の系統のモデルが最適です。
- 同じ系統のモデルは見落としも似やすいため、批評役と書いたモデルが同じ系統だと 1 回だけお知らせを出します。
- 権限は変わりません。強いモデルも同じルールで動き、批評役のツール呼び出しで承認を求めることはありません。保護ファイルの内容は渡しません。モデルは設定かセッションでのみ選べます（`/model strong`・`/model gate`・`/model critic`）。
- ゲートや批評役が失敗したときはタイムラインに表示し、下書きはレビューなしのまま残ります。何が起きたかはタスクのまとめ（`Final check: ...`）に出ます。`gate` と `critic` のリクエストは `:CoagentUsage` に表示され、すべての予算に数えます。

詳細は `:help coagent-finalcheck` を参照してください。

### 監督（アドバイザーが作業担当をどこまで見るか）

安いモデルでも、テスト・LSP の診断・エラーのような決定的なチェックで見つかる誤りは自分で直せます。しかし推論や分析、
機械学習の方法論の誤り（データリーク、間違った分割や指標、ノイズの範囲内の差を改善と結論する、など）はすり抜けます。
アドバイザーがいるとき（`advisor` / `full`）、`roles.supervision` で強いモデルが作業担当の仕事をどこでレビューするかを決めます。
レベルは **節目（チェックポイント）** の集合です。

| 節目 | レベル | いつ | 指摘があったら |
|---|---|---|---|
| `PLAN` | light | 最初のファイル変更の前（`/plan` では書かれた計画） | その変更は実行せず（NOT EXECUTED）、作業担当が計画を直す |
| `REPEATED_FAILURE` | light | 編集後に同じチェックが 2 回失敗 | 失敗出力に指摘を付ける |
| `BEFORE_DONE` | light | ファイル変更ありで終わるとき（全差分） | 作業担当が対応してから終える |
| `ANSWER` | standard | ファイル変更 **なし** で `answer_min_chars`（400 文字）以上の回答で終わるとき。回答を根拠（タスク中のツール呼び出しと短い結果、記録された実験の指標）と照合 | 回答を 1 回書き直す |
| `BEFORE_RUN` | standard | 実験・長い実行の開始前（`experiment = true` の `run_command` / `start_process`、または `/exp` が検出するコマンド）。コマンドと引数、前回の実行からのエージェントの変更、最近の実行、台帳の目標 | 実行しない。作業担当がコードや設定を直す（または理由を説明）してから再実行。再レビューには前回の指摘・作業担当の返答・その後の変更を渡し、まだ残っている点だけを指摘させる（`max_run_reviews` まで。上限に達したら、解決を確認できなかった指摘をお知らせに表示）。どの実行をなぜ止めたかもお知らせに出す |
| `RESULTS` | standard | 記録された実行が終わった・止められたとき。作業担当の指標の読み方を `/exp` の比較（前回・ベストとの差）と目標とあわせてレビュー | 作業担当が解釈を直してから次に進む |
| `FAILURE` | standard | 編集後のチェックの最初の失敗（1 タスク `max_failure_reviews` 回まで） | 失敗出力に指摘を付ける |
| `CRITICAL_EDIT` | standard | `critical_globs`（既定 `**/*loss*`・`**/*metric*`・`**/eval*`・`**/*dataset*`・`**/*split*`・`**/*config*`・`**/*config*/**`）に一致するファイルの編集を、適用する前に | 適用しない。作業担当が直すか、反対なら同じ編集をもう一度出す（そのときは適用） |
| `PROGRESS` | strict | 作業担当の `progress_every_steps`（8）ステップごと。依頼・計画・直近の操作・変更ファイル | 作業担当が軌道修正する |
| `EVERY_EDIT` | strict | すべての編集を適用する前に | `CRITICAL_EDIT` と同じ |
| `STRONG_PLAN` | strict | `/plan` をアドバイザーのモデルで実行（Claude Code の opusplan に相当）。実行は作業担当のモデルに戻る | – |

- **既定:** アドバイザーがいれば `standard`。`light` は以前と同じ 3 つの節目だけ
- **節目を個別に変える:** `roles.advisor.checkpoints = { BEFORE_RUN = false, PROGRESS = true }`。
  `/supervision <level>`（`:CoagentSupervision`）でこのセッションのレベルを変更
- **答えの形:** `LGTM`、6 個までの番号付きの指摘（作業担当に渡り、対応するか、しない理由を説明する）、または
  重大な問題（データリーク、間違ったデータでの評価、破壊的な変更、誤った結果の報告）のときの `BLOCK: <理由>`。
  **BLOCK はその操作を止め、タスクを一時停止します**（winbar に `paused (advisor BLOCK)`、通知 `blocked`）。理由が表示されます。
  勝手に先へは進みません: `/resume` で理由を作業担当に渡して続行（止められた操作は実行されていない）、新しいメッセージで
  やり直し、`/stop` で終了
- **確認用のツール:** `roles.advisor.tools = 'read'`（standard / strict の既定）なら、アドバイザーは要約を鵜呑みにせず
  読み取り専用のツール（`read_file`・`search`・`glob`・`list_dir`・LSP・`diagnostics`・`git_diff`・`git_status`・`experiments`）を
  1 つの節目あたり `max_tool_steps`（4）回まで呼んで確かめられます。結果は `max_tool_result_bytes`（4000）で切り詰め、
  呼び出しと結果はアドバイザーの履歴に追記されます（書き換えない）。他のツールは拒否。`tools = 'none'` は要約だけ
- **見え方:** winbar にそのタスクのアドバイザーの動き（`adv 3✓ 1!` = LGTM 3 回・指摘 1 回、`adv BLOCK`）。節目ごとに
  名前と指摘を表示するタイムライン項目。タスクのまとめに節目とその結果の一覧。`:CoagentUsage` にアドバイザーの
  リクエスト数とトークン（タスク・セッション）と節目の集計
- **作業担当が 'auto' のとき:** 1 回だけ警告します。`auto` はリクエストごとに軽いモデルを選ぶことがあり（精度が落ちる）、
  モデルが替わるたびにプロンプトキャッシュが効かなくなります。作業担当のモデルは固定してください
- **強いモデルを作業担当に:** `/strong <task>`（`:CoagentStrong`）は `roles.strong_model`（なければアドバイザーのモデル。
  effort は `advisor_effort`）で 1 タスクだけ実行して元に戻します。`roles.escalate_on_repeated_failure = true` なら
  REPEATED_FAILURE のあと、そのタスクの残りを強いモデルで仕上げます。作業担当がアドバイザーと同じモデルで動いている間は
  アドバイザーはレビューしません（自分の仕事を見ることになるため）。**作業担当のモデルを切り替えると、プロンプトキャッシュが
  1 回効きません**: 切り替え先のモデルにはこの会話のキャッシュがないので、最初のリクエストで履歴全体が新しい入力として
  課金されます（元のモデルに戻ったときも、その間にキャッシュが切れていれば同様）
- **予算:** アドバイザーのトークンもタスク・セッション・月の予算に数えます。予算が `limits.budget_warn_at`（0.8）に
  達したあとも節目のレビューは続けます（品質優先）が、`PROGRESS` だけは省きます
- 1 タスクあたりの上限: `max_run_reviews`（3）、`max_results_reviews`（3）、`max_failure_reviews`（2）、
  `max_edit_reviews`（12。同じファイルに続けて指摘するのは 2 回まで）

**レベルごとのトークンの目安**（1 回のレビュー = アドバイザーのシステムプロンプトと履歴（ほとんどキャッシュ）＋ 新しい要約
およそ 1〜4k トークン ＋ 短い回答 0.1〜0.5k トークン。確認用のツール呼び出し 1 回ごとに、結果が最大 ~1k トークンの
リクエストが 1 回増えます）。クレジットの見積もりは `usage.rates` のアドバイザーのモデルの価格を掛けてください。実際の
アドバイザーのトークンは `:CoagentUsage` で見られます。

| レベル | 1 タスクあたりのレビュー回数（目安） | 備考 |
|---|---|---|
| `light` | 0〜3（編集するタスクで PLAN と BEFORE_DONE、質問だけなら 0） | 要約のみ・ツールなしで最も安い |
| `standard` | 編集するタスク 2〜4、質問 1（ANSWER）、機械学習の 1 サイクル（設定の編集 ＋ 実行 ＋ 結果）でおよそ 4〜6 | レビューごとに最大 4 回のツール呼び出し |
| `strict` | standard ＋ 編集ごとに 1 ＋ 8 ステップごとに 1。計画フェーズのリクエストはアドバイザーのモデルの価格 | 重要な実行向け。standard の数倍 |

```lua
roles = {
  preset = 'advisor',
  advisor_model = '最も強いモデルのID',
  supervision = 'standard',            -- 'light' | 'standard' | 'strict'
  strong_model = nil,                  -- /strong とエスカレーション（nil = advisor_model）
  escalate_on_repeated_failure = false,
  advisor = {
    tools = 'read',                    -- 'none': 要約だけ
    max_tool_steps = 4,
    checkpoints = { PROGRESS = true }, -- 節目を個別に追加・削除
    critical_globs = { '**/*loss*', '**/*metric*', '**/eval*', '**/*dataset*', '**/*split*', '**/*config*', '**/*config*/**' },
    answer_min_chars = 400, progress_every_steps = 8,
  },
},
```

機械学習のプロジェクトでのおすすめの設定は [docs/ml-workflow.md](docs/ml-workflow.md) を参照してください。

## 推論の強さ（reasoning effort）

推論モデルの「考える量」を指定できます。既定は `nil`（送らない = サーバー既定）です。

```lua
opts = {
  reasoning_effort = 'medium',  -- 'minimal' | 'low' | 'medium' | 'high'
  roles = {
    explorer_effort = 'low',    -- 役割ごとに上書き（'off' = その役割には送らない）
    advisor_effort = 'high',
    -- builder_effort = nil,    -- nil = reasoning_effort を使う
  },
}
```

- セッション中だけ変えるには `/effort high`、役割を指定して `/effort low explorer`、送らないなら `/effort off`、
  設定値に戻すなら `/effort default`（`:CoagentEffort` も同じ。引数なしなら一覧から選択）。セッションと一緒に保存されます
- 優先順位: セッションの役割別 > セッション全体 > 設定の `roles.<role>_effort` > 設定の `reasoning_effort`
- winbar のモデル表示に `gpt-5 effort:high` のように表示し、`:CoagentUsage` に役割ごとの設定と、実際に送った effort の回数を表示します
- **effort を上げると推論トークンが増え、そのぶん費用・クォータを多く消費します**（応答も遅くなります）
- モデル `auto` では無視されます（サーバーがモデルを選ぶため送りません）
- 対応レベルはモデルごとに異なります。CopilotChat がモデル一覧（Copilot の `/models` API の
  `capabilities.supports.reasoning_effort`）からレベルを取得できる版では、そのモデルが対応する最も近いレベルに丸め、通知を出します
- 未対応のモデルが 400 エラーで拒否した場合は、effort なしで 1 回だけ再送し、このモデルには以後（Neovim を再起動するまで）送りません。
  401/403 では再送しません
- 送り方はリクエスト本文の `reasoning_effort`（Chat Completions）/ `reasoning.effort`（Responses API）だけです。
  認証・ヘッダー・接続先・クライアント識別は CopilotChat のまま変えません（詳細は [docs/compatibility.md](docs/compatibility.md)）

## コンテキスト長

- winbar に `ctx 12k/128k 9%` のように直近リクエストの使用量とモデルのコンテキスト上限を表示します
  （Auto モデルでは、サーバーが実際に割り当てたモデルの上限を使用）。`:CoagentUsage` に詳細
- **モデルが一度見た情報は失いません**。`limits.max_tool_output_bytes`（24 KB）を超えるツール出力は、先頭と末尾に
  `[full output: N bytes, M lines, saved: recall_output(id="...")]` を付けてモデルに渡し、全文は
  `stdpath('state')/coagent/outputs/<project>/<session>/` に保存します（秘密情報はマスク、0600）。エージェントは
  `recall_output` ツールで、その任意の範囲や、語句を含む行だけを読み直せます。コマンドの再実行やファイルの読み直しは不要です
- 上限の 70% を超えると古いツール出力から順に短くします（先頭とエラー行は残し、全文は同じように保存して、短くした文の中に
  参照を書きます）。短縮は 60% まで一気に行い、その境界を記録して次に超えるまで動かさないため、送信内容の先頭が毎回変わらず、
  プロバイダ側のプロンプトキャッシュが効きやすくなります（Copilot はトークン単位の課金）。圧縮が起きると winbar に
  `compacted`（狭い幅では `*`）が付きます
- 古い出力を短くしても足りないときは、古いやり取りを切り捨てずに、タスク中に自動で **1 回のリクエストで要約** します
  （`/compact summary` と同じ）。要約は新しいやり取りが十分にたまったときだけ行います（1 タスク最大 10 回）。要約に
  失敗したときだけ最も古いやり取りを外し、保存した出力の一覧をメモとして残します。`context.auto_summary = false` で
  以前の切り捨てに戻ります。`context.archive_outputs = false` で保存しません。`context.archive_days`（30）日使われていない
  セッションの保存出力は削除します
- `/compact` で上限を待たずに手動で圧縮できます（境界を直近 8 メッセージの手前まで進めて保存、リクエストなし）。
  `/compact summary` は古いやり取りを 1 回のリクエストで要約し、以降はその要約 1 通に置き換えて送ります。
  どちらも送信内容の先頭が変わるため、**次のリクエストだけは 1 回プロンプトキャッシュが効きません**。
  セッションの履歴自体は変更されません（送信時に省略・置換するだけ）。作業中は実行できません
- **要約で残るもの**（自動でも `/compact summary` でも同じ。Codex の compact と同じ考え方）:
  - そのまま送るもの: 最初のメッセージ（タスク）と直近 8 メッセージ。
  - あなたのそれ以降のメッセージは、要約と並べて**原文のまま**送ります（入力した文だけで、添付したファイルの中身は除く）。
    新しい順に `context.keep_user_tokens`（20k）と context の予算の 1/4 まで、1 通丸ごと残します。途中で切ったメッセージは送りません。
    丸ごと入りきらない 1 通とそれより古いメッセージは、全文を要約役に渡し、その指示を要約の中に書き込ませます。
    別のチャットで書いて何回かに分けて送った指示が、言い換えで失われることはありません。
  - 要約は次のリクエストへの引き継ぎで、節に分けて書きます: 目標と制約、進み具合、決めたことと失敗したやり方、ファイル、
    コマンドと結果（`recall_output` の id 付き）、現在の作業、次の一手。
  - 長さは対象の約 15%、最小 800 tokens、最大 `context.summary_max_tokens`（4000）です。要約は以後の毎リクエストで
    送り直すので、上限はそのままコストの上限になります。指示はあなたのメッセージが原文で運ぶので、要約は長くなくて済みます。
    上限の 1.5 倍を超えた返答は先頭と末尾を残します。
  - 要約を書くのは、その会話を書いたモデルです（lead があれば lead のモデル）。
- **節約のための要約。** `context.auto_compact_tokens`（既定は off）を設定すると、セッションがその tokens を超えたとき、
  タスクの最初のリクエストの前に要約します。上限に迫られるよりずっと前に小さくする設定です。要約 1 回とキャッシュの
  外れ 1 回がかかる代わりに、以後の毎リクエストが短くなるので、同じ作業が続くときに得をします。別の作業なら `/new` の方が安く済みます

## セッションの保存

- 場所: `stdpath('state')/coagent/sessions/<project>-<hash>/<id>.json`（ディレクトリ 0700、ファイル 0600）
- 内容: 会話（ユーザー指示・モデル応答・ツール結果）、タイムライン、変更ファイルの作業前/後の内容
- ツール結果は切り詰め・マスクして保存。`session.save_tool_output = false` でツール出力を保存しない、
  `session.persist = false` で保存しない
- 認証トークンは保存しません（認証は CopilotChat が管理）
- 実験ログも同じ場所の `stdpath('state')/coagent/experiments/<project>-<hash>.jsonl` に保存します（0600。「実験ログ」参照）
- プロジェクト台帳も同じ場所の `stdpath('state')/coagent/ledger/<project>-<hash>/` です（0700 / 0600。「プロジェクト台帳」参照）
- **新しいセッションにするタイミング**: リクエストのたびに会話全体を読み直す（キャッシュからなら約 1/10 の単価）ので、
  セッションが長いほど 1 歩が高くなります。タスクが終わったとき、会話が `session.suggest_new_tokens`（10 万）入力トークン
  以上になっていれば 1 行で知らせます: 次が別の作業なら `/new <指示>`（同じ設定の新しいセッション。決めたことや分かった
  ことはプロジェクト台帳が引き継ぐ）、同じ作業を続けるなら `/compact summary` で会話を小さくできます。1 回だけ表示し、
  1.5 倍になったらもう一度。ローカルでリクエストなし。`0` でオフ。指示を別の場所（ほかのチャット）で書くときは、新しい
  セッションがよいところで先頭に `/new` を付けておけば、セッションの作成と指示の実行が 1 回で済みます

## 制限事項

- CopilotChat のクライアントは同時に 1 リクエストのみ追跡します。CopilotChat の通常チャットで送信すると、
  エージェントの進行中リクエストは中断され「一時停止（interrupted）」になります（`:CoagentResume` で再開）
- tool calling 非対応のモデルでは動作しません（警告を表示）
- サンドボックスは書込みのみ制限します（読み取り・ネットワークは制限しない）
- 実際の GitHub Copilot への接続を伴う自動テストはありません（モック LLM と CopilotChat 実クライアント + 疑似 HTTP で検証）

## 開発

```bash
make test
```

```bash
make test-file F=tests/controller_spec.lua
```

```bash
make eval
```

`make eval` は `Baseline` と条件 `A`〜`E` の 6 条件 × 6 タスクを分離された一時ワークスペースで比較実行します（既定はネットワーク不要の `mock` モード。実 LLM 比較は `EVAL_MODE=live` で明示オプトイン）。

```bash
nvim -l scripts/screenshot.lua 80 24
```

`scripts/screenshot.lua` はデモを子 Neovim で動かし、UI プロトコル経由で実際の画面をテキストとして出力します。

- [docs/architecture.md](docs/architecture.md) — 構成・イベント・状態機械・安全性モデル
- [docs/runtime-orchestration.md](docs/runtime-orchestration.md) — Runtime 非依存の研究・開発オーケストレーション設計・公式アダプター・A〜H 評価・規約遵守記録
- [docs/extension-design.md](docs/extension-design.md) — Repository Intelligence / Minimal Harness / Self-managed Context 設計・評価ドキュメント
- [docs/manual.md](docs/manual.md) — 操作マニュアル
- [docs/ml-workflow.md](docs/ml-workflow.md) — 機械学習プロジェクトでの使い方（既存リポジトリへの適用 / データからの新規実装）
- [docs/compatibility.md](docs/compatibility.md) — CopilotChat.nvim との互換性
- [docs/adr/0001-architecture.md](docs/adr/0001-architecture.md) — 方式選定 ADR
- [docs/research/phase1-copilotchat-investigation.md](docs/research/phase1-copilotchat-investigation.md) — 技術調査
- [docs/progress.md](docs/progress.md) — フェーズごとの実装・検証記録

## License

[MIT](LICENSE)

## Acknowledgments

- 本プラグインは [CopilotChat.nvim](https://github.com/CopilotC-Nvim/CopilotChat.nvim) の認証・API 通信を利用しています。CopilotChat.nvim の開発者およびコントリビューターの皆様に感謝いたします。
- **Minimal Harness**（`harness.profile = "minimal"`）および **Self-managed Context**（`context.management = "agent" | "hybrid"`）の設計思想は [Microsoft FreeHand](https://github.com/microsoft/FreeHand)（MIT License、論文 *"Freehand: The Bitter Lesson Comes to Agent Harnesses"*, arXiv:2612.02442）から着想を得て、`coagent.nvim` のワークスペース保護・権限/承認モデル・不変履歴アーキテクチャに合わせて Lua で独自実装したものです。
