# Academic diagram style: Python adaptation of PaperVizAgent

This is a concise, original coding-oriented adaptation of the public
[PaperVizAgent NeurIPS 2025 diagram style guide](https://github.com/google-research/papervizagent/blob/main/style_guides/neurips2025_diagram_style_guide.md)
and the Planner/Stylist/Critic workflow described in
[PaperBanana](https://arxiv.org/abs/2601.23265). The original guide is distributed
with the upstream Apache-2.0 repository. Use these design principles locally
without fetching remote files at generation time.

## Composition and visual hierarchy

- Organize a wide scientific composition along the method's logical
  progression; group coherent stages with subtle background zones and
  preserve whitespace. Use vertical or radial layouts when they better
  represent the relationships. Keep the reading order unambiguous.
- Separate overall system context from detailed module internals: use a
  linked callout or enlarged inset for a component worth explaining.
  Align comparable branches and show what differs, e.g. training and inference.
- Labels should name components or computations, not repeat caption prose.
  Keep paper figure numbering and full captions outside the image.
- At the intended published dimensions, keep body labels about 9–11 pt or
  larger. Rearrange or split a dense figure rather than making labels tiny.

## Colors and shapes

Use a restrained role-based palette. The following hex values are local
defaults, not a mandatory template; adapt them consistently to the subject.

| Role | Fill | Edge |
|---|---|---|
| Fixed/observed | #EAF2F8 | #789FBF |
| Trainable | #FCE2D2 | #C77D52 |
| Emphasized output | #FFF1C4 | #B98A27 |
| Training context | #F4EDF9 | #B29AC9 |
| Neutral | #F1F4F5 | #AAB5BF |
| Valid / violation | #E5F3EA / #FBE5E3 | #378269 / #C4544C |

- Very light cream, ice blue, mint or lavender zones group stages.
  Alternatively use white zones with subtle dashed colored borders.
  Medium saturation distinguishes functional elements; reserve stronger
  saturation for decisive outputs, errors or ground truth.
- Use gently rounded process blocks, distinct rectangular data grids,
  thin planes or isometric stacks for tensors, cylinders only for
  persistent storage or buffers. Make dimensionality and stacking meaningful.
  Draw actual schematic examples such as feature maps, windows, geometric
  primitives, network nodes or curves; don't replace every concept with a box.
- Use thin borders rather than heavy outlines. Solid outlines identify
  physical/computational components; dashed outlines can identify logical
  scopes or optional groups. Avoid saturated backgrounds or gratuitous effects.

## Connections, text and symbols

- Use precise elbow/orthogonal connectors for network/dataflow architectures.
  Use curved paths for conceptual feedback and system-level interactions
  when more legible. Anchor to the correct source and destination ports.
- Distinguish normal forward computation (solid) from gradient, auxiliary,
  loss-only or optional paths (often dashed). Define ambiguous conventions;
  color should not be the only distinction. Use arrowheads to encode direction.
  Route around unrelated nodes and labels instead of obscuring them.
- Place operations such as addition, concatenation, sampling, integration or
  transforms directly at the corresponding junction or connection. Use exact
  math and clearly label any nonstandard operator.
- Use sans-serif for module labels, a weight hierarchy for headers/details,
  and italic serif math variables through MathText or LaTeX where available.
  Ensure glyph coverage for chosen languages.
- Meaningful small icons (document, prompt, sensor, memory, trainable/frozen
  state) can aid recognition; draw simple vector symbols or use authorized
  assets. Avoid decorative icons, emoji-dependent rendering or mixing
  arbitrary 2D/3D perspectives. Never invent data or symbols that imply
  an unverified property; redundant legends can be omitted.

## Domain-specific visual approach

| Diagram type | Visual vocabulary |
|---|---|
| Neural architecture | Aligned tensor grids/stacks, channel/sequence shapes, module zoom-in, split/merge, precise connectors |
| Temporal/sequential method | Time-aligned traces and windows, state cells, causal reach, frame or step selection |
| Geometry/CV/3D | Orthographic or consistent isometric views, rays, frustums, coordinate axes, point clouds, transformations, depth/feature maps |
| Optimization/theory | Objective curves, manifolds, constraint regions, graphs, mathematically labeled arrows and minimal highlights |
| Agent/system/workflow | Narrative panels, meaningful document/prompt/tool icons, rounded process groups, feedback paths |
| Training pipeline | Data samples, dataset splits, shared model routes, objective/gradient paths distinct from inference |

Use the visual vocabulary appropriate to the method, not one layout for every
figure. The examples guide how to represent information, not what to add.

## Critic checklist

1. **Faithfulness:** Compare with verified code/description and caption.
   Check labels, tensor shapes, units, timing, shared weights, transforms,
   arrow endpoints/directions, phase boundaries and mathematical examples.
   Label illustrative data and unknowns explicitly.
2. **Readability:** Inspect the preview at intended width. No unintentional
   clipping, collisions, crowded regions, illegible symbols or ambiguous branches.
3. **Conciseness:** Remove redundant text/legends and nonessential components;
   move supplementary detail into its caption or inset when appropriate.
4. **Aesthetics:** Review balanced spacing, consistency, visual grouping,
   typography, colors and meaningful use of graphical primitives.
5. **Reproducibility:** Use explicit dimensions, an offline Python source
   and SVG/PDF plus ~240–300 dpi PNG. Layout diagnostics and actual visual
   review are distinct checks; report limitations of each.

Fix the source and rerender instead of modifying exported images by hand.
For diagrams in Japanese, explicitly choose an installed Japanese font.
SVG paths preserve glyph appearance, while editable vector text requires
compatible fonts in the recipient's environment.
