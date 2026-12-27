# Research Figure Generation — Python による研究説明図

実験結果のグラフ化（PlotScope など）に加え、手法・処理フロー・モデル構造・
学習方法・幾何的関係を説明する図を作成する汎用 Research Skill です。
coagent 本体には Skill とスタイルガイドのみを同梱します。
作図用 Python、説明 Markdown、図の出力は依頼時に**対象の研究プロジェクト**へ
生成するものであり、coagent のリポジトリには追加しません。
専用 Python ライブラリ・画像生成 API・外部モデルへの切り替えは不要です。

## 設計

[PaperVizAgent](https://github.com/google-research/papervizagent)（旧 PaperBanana、
[論文](https://arxiv.org/abs/2601.23265)）の5段階の設計と、
公式の [NeurIPS 2025 図スタイルガイド](https://github.com/google-research/papervizagent/blob/main/style_guides/neurips2025_diagram_style_guide.md)
を参考に、プログラム描画向けに適応しました。
元論文は手法説明図に画像生成モデルを、統計プロットには Python コード生成を利用します。
本 Skill では手法説明図にもコード生成方式を適用します。

| 段階 | coagent/Copilot での処理 |
|---|---|
| Retriever | 実装・説明・設定・キャプションを調査。利用可能な参考図から図の構造を中心に参考例を選ぶ |
| Planner | 図の目的、各要素の意味と接続、形状、時系列、学習・推論区間などを詳細に設計する |
| Stylist | [スタイルガイド](../skills/research/research-figure-generation/style.md) に従って配色・レイアウト・図形・文字・矢印を調整する。技術的意味は変えない |
| Visualizer | 対象プロジェクト内に Python/Matplotlib コードを作って実行し、PNG・SVG・PDF を得る |
| Critic | 根拠との整合、可読性、簡潔さ、美観を検査し、コードを修正して再描画する |

これらは Skill の手順であり、5体の独立エージェントや専用描画ツールを新設する
実装ではありません。既存の LLM とファイル編集・実行・画像確認機能を使います。
参考図がない場合はスタイルガイドで代用します。

### 図の表現

フローチャートだけに限定せず、対象に適した視覚要素を Python コードで自由に描画します。

- モデル構造：特徴マップやテンソルの積層、ネットワーク層、分岐・結合、詳細ブロックの拡大図
- 時系列処理：信号・時間軸・処理窓・状態・因果的制約
- 3D・幾何：座標軸、カメラの視錐台、点群、軌跡、座標変換
- 最適化・学習：制約領域、目的関数、グラフ構造、共有重み・勾配や学習専用パス
- システム・エージェント：データやツールの図示、フィードバックループ

学術図のスタイルを目指しますが、PaperVizAgent の画像生成モデルと同じ外観や
ベンチマーク品質を保証するものではありません。コード生成のため、複雑な
イラストでは具体的な描画指定と改善が必要です。

## 使い方

### coagent

図を作りたい研究リポジトリで、以下を実行します。

```text
/research on
/research mode execution
/skill research-figure-generation 現在の手法の処理フローとモデル構造を説明する図を作成して。実装と設定を確認し、Figure brief、Python、PNG/SVG/PDF、説明Markdownを対象リポジトリの figures/ に保存して。画像生成APIは使わず、実際の描画と検査・修正まで行って。
```

Research Mode 有効時の自然文でも図解・模式図・モデル構造などの依頼には Skill が候補になります。
通常の coagent で使用する場合は、Skill フォルダをユーザー Skill 探索先
（skills.paths）または対象リポジトリの .github/skills/ に配置できます。
アドバイザリ／プランモードでは描画実行を強制せず、既存の権限を尊重します。

### GitHub Copilot (VS Code)

利用規定に従い、対象リポジトリの .github/skills/ に以下のフォルダを配置します。

```text
.github/skills/
└── research-figure-generation/
    ├── SKILL.md
    └── style.md
```

Skill が使えない環境でも、これらの指示を添付して通常のコード生成を依頼できます。
対象プロジェクトの Python/Matplotlib 環境を使い、依存関係が不足する場合は
組織で認められた方法で導入します。画像生成モデルや外部画像生成サービス、
新規 API 鍵は不要です。通常の Copilot のモデル通信・権限は組織設定に従います。
画像入力による Critic は認可された場合のみ行います。

## 確認と成果物

生成する Python に、可能な限り実際の描画後のテキスト境界・欠落グリフ・
はみ出し・衝突の検査を含めるよう指示しています。
機械的検査のみでは図の意味や見栄えは保証できないため、
画像入力が許可されていれば PNG を確認し、必要に応じて修正・再描画します。
画像入力できない場合、目視確認未実施を明記して人間に確認を委ねます。

対象プロジェクトの指定出力先に、図の Python コード、PNG/SVG/PDF、
図の説明と再実行方法を保存します。生成するコード・図の内容は案件ごとに異なります。
仮の入力、波形、点群などは実測結果と混同しないよう明記します。

coagent 内で追加したファイル：
- [SKILL.md](../skills/research/research-figure-generation/SKILL.md)
- [style.md](../skills/research/research-figure-generation/style.md)
- この利用ガイドおよび既存 Research Skill 検出・推薦の統合更新。
