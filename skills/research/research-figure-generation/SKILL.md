---
name: research-figure-generation
description: Create research method diagrams, model architectures, dataflows and schematic illustrations using reproducible local Python/Matplotlib code, without an image generation API.
---

# Code-first academic figure generation

Generate scientific illustrations that communicate the method itself, not merely
measured results or a collection of boxes with labels. Adapt the
PaperVizAgent (formerly PaperBanana) diagram-generation workflow:
https://github.com/google-research/papervizagent and
https://arxiv.org/abs/2601.23265. The local text/code LLM takes the place of
the original planning/styling models; executable Python takes the place
of the image-generation visualizer. No image-generation API is required.

Read [style.md](style.md), which adapts the upstream NeurIPS 2025 diagram
style guide for programmatic vector drawing. This skill contains instructions
only: generate the Python script and all figure artifacts in the **target
research project's** authorized output directory, never in the coagent
installation or skill folder. Do not rely on method-specific templates
or a bundled drawing library.

## Workflow

Follow these five stages in order; one agent can execute them all.
For multi-panel or complex methods, keep a figure brief and the final review
notes with the generated artifacts.

### 1. Retriever: establish context and visual references

- Read the methodology, intended caption/message, relevant source code,
  configs, data/experiment records if needed, and existing figures if supplied.
  Record the sources and unverified details.
- If appropriate references are available locally or provided by the user,
  select a few by diagram structure (architecture, pipeline, spatial
  geometry, optimization, agent loop) first, then by domain relevance.
  Learn composition, hierarchy and visual conventions, not the reference's content.
- With no suitable references, explicitly use the bundled style guidance alone.
  Do not fabricate references, require a benchmark dataset or upload private
  methodology, data or figures to another service.

### 2. Planner: write a detailed visual specification

- Resolve the caption's main message and audience, and select the most useful
  diagram type. Inventory the scientifically necessary entities and specify
  source/destination and meaning of each connection.
- For a model, distinguish learned/fixed, train/inference, shared weights,
  input/output shapes, coordinates, time and state as applicable. Verify these
  against supplied sources; omit or label unknown information.
- Specify panel order and alignment, spatial relationships, what is drawn in
  each group, exact labels and math, arrow routes, emphasis, and which
  simplifying abstractions are intentional. For each panel choose the actual
  visual representation that conveys the concept: e.g. time-aligned signals
  and windows; stacks and grids for features; anatomical network cells,
  geometric projections, coordinate axes and trajectories; sample distributions,
  constraints, or surfaces. Avoid converting every concept into a text box.
- Decide which substantive details are needed inside the figure and which
  belong in its separate caption. Mark schematic samples as illustrative,
  use data for quantitative claims, and do not invent numerical results.

### 3. Stylist: enrich the same plan

- Apply [style.md](style.md) to specify exact palette, background zones,
  typography, line types and widths, symbols, geometry, spacing, icon
  style (only semantically useful), target dimensions and resolution.
- Preserve the plan's technical logic. Do not add or remove relationships
  for aesthetic convenience. Choose domain-appropriate illustrations and
  simplify redundant prose; avoid forcing the same template on every domain.
- Check that the diagram remains readable at its intended physical width.
  Prefer a compact landscape composition or split into several figures
  instead of shrinking labels. Keep paper captions outside the figure.

### 4. Visualizer: generate and execute local Python

- Author a dedicated self-contained Python script, or use existing project
  functions when appropriate. Generate actual graphics with Matplotlib:
  patches, paths, arrowheads, mathtext, line plots, polygons and collections;
  tensor cuboids/grids, visualized feature maps, schematic icons, point clouds,
  3D axes or projections when needed. Use meaningful programmatic geometry,
  not a diagram DSL restricted to rectangular nodes.
- Use a headless backend (Agg) and an existing project Python environment.
  Check imports; ask before installing missing dependencies. Never execute
  fetched examples as code or call external image-generation APIs. Respect
  normal workspace and run_command approvals, including advisory/planning mode.
- Keep figure dimensions, layout coordinates, labels, semantic connections,
  data inputs, colors and any random seed explicit. Use named functions to
  draw repeated components consistently when useful.
- Include render-time validation in the generated script where practical:
  draw the canvas, inspect text bounding boxes with the actual renderer,
  detect clipping/out-of-bounds, collisions between unrelated labels,
  text overflowing intended containers and missing font glyphs. Validate
  programmatically accessible connections and geometry. Report detected issues
  explicitly rather than silently accepting them. Intentional overlaps are
  allowed only when they serve the visual encoding.
- Produce reproducible SVG/PDF vector outputs and a high-resolution PNG review
  preview, with the source script and an explicit output path. Choose an
  installed Japanese font when needed; avoid silently substituting missing glyphs.
  Do not alter existing files without authorization.

### 5. Critic: inspect, revise, rerender

- Inspect the rendered PNG at intended size if the approved model/environment
  supports image input. Compare with the original methodology, caption and
  styled plan, not just with the generated code.
- Review in order: faithfulness and readability first, then conciseness and
  aesthetics. Check every important connection including arrow direction and
  endpoint, tensor shapes, labels, mathematical notation, meaningful examples,
  phase boundaries, color semantics, clipping and layout. Keep the caption
  and unnecessary legends out of the image. Use the checklist in style.md.
- Write targeted corrections, update the specification as needed, modify
  the Python source and rerender. Normally allow up to two corrective rounds;
  stop earlier if no material issue remains, or report remaining blockers.
  Changes for presentation must not alter verified method semantics.
- When only a text/code model is available, use source/evidence review and
  render-time diagnostics and explicitly report that visual inspection is
  unavailable. Ask the user to inspect the PNG when necessary; never claim
  human/independent Critic or image-model review unless it actually occurred.

## Deliver

Save the generated Python, vector/raster figures, caption and relevant sources,
and the status of semantic, layout and visual checks in the target project.
For a report, use relative Markdown image links and provide a reproduction
command. Distinguish unverified source content from verified code behavior.
Do not create project-specific files in coagent itself.

## Integration

- coagent: use research-figure-generation with use_skill or
  /skill research-figure-generation. Research Mode's execution granularity
  permits edits and local rendering under normal permissions; advisory or
  planning can provide the specification without execution.
- Copilot/other Agent Skills environments: use the same skill folder
  (SKILL.md and style.md); no coagent runtime is required.
- Use research-reporting when relevant to a report. Keep PlotScope or normal
  plotting for quantitative interactive analysis.
- A code-only LLM is sufficient for generating the scripts. Visual critique
  is optional and only via an authorized image-input model; do not
  automatically change models or organization policy. This approach aims
  for the same kinds of illustrations and style conventions as PaperVizAgent,
  not a claim of equivalent visual quality or benchmark performance.
