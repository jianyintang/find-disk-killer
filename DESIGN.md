# Instrument Interface Visual System

This document exists to reproduce the interface's visual character: material, color, edge treatment, depth, typography, icon rendering, and motion feel. It does not prescribe information architecture, page structure, content hierarchy, responsive layout, or product behavior.

Every normative recipe in this document targets `effect.full`. Light, Dark, active-window, and inactive-window references all retain the full material, elevation, and motion budget unless an operating-system accessibility setting requires a substitution. Product-defined reduced-effect modes are implementation policy, not part of this visual system.

## Visual Intent

The interface should feel like a precise, quiet native macOS instrument. Its character comes from restrained chroma, stable optical edges, shallow physical depth, crisp type, and motion that settles without spectacle.

- Let tonal contrast and material depth carry the hierarchy.
- Keep neutral color dominant and reserve chroma for visual meaning.
- Treat glass as a material response, not as a decorative card style.
- Preserve the same perceived depth in light, dark, inactive, and accessibility appearances.
- Use motion to express contact, continuity, and settling.

## Sources of Truth

This system separates design intent from rendered evidence:

1. Token tables and recipes are the normative design contract.
2. A native reference view rendered by the same SwiftUI and AppKit primitives as the application is the visual acceptance reference.
3. Native `@2x` captures record that reference for review and regression comparison.
4. SVG plates are non-normative diagrams. They explain layer order and state relationships but cannot validate material, type rasterization, SF Symbols, shadow falloff, or active-window behavior.

If tokens, shared components, and a native reference capture disagree, the system is inconsistent. Resolve the disagreement in the token or component source and regenerate the native capture; never retouch a reference image to conceal it.

## Token Architecture

Tokens have three layers:

1. **Reference tokens** hold raw values, such as `color.blue.500` or `space.250`.
2. **Semantic tokens** describe visual purpose, such as `color.accent.primary`.
3. **Component tokens** combine semantic tokens into a reproducible treatment, such as `surface.glass.border.inner.width`.

Token names use lowercase dot-separated segments in the form `category.role.variant.state`. Every segment is lowercase; camel case is invalid. Global tokens never contain a screen, feature, data source, or business concept. All dimensions are logical points (`pt`), colors are sRGB, opacity ranges from `0` to `1`, and durations are seconds.

## Reference Tokens

### Neutral Color

| Token | Light | Dark | Purpose |
| --- | --- | --- | --- |
| `color.neutral.canvas` | `#ECF0F2` | `#090B0D` | Base window canvas |
| `color.neutral.canvas.raised` | `#F6F8F9` | `#0F1315` | Opaque raised surface |
| `color.neutral.chrome.tint` | `#DBE2E6` at `0.58` | `#13171A` at `0.70` | Optional window-chrome tint |
| `color.neutral.white` | `#FFFFFF` | `#FFFFFF` | Edge light and material tint |
| `color.neutral.black` | `#000000` | `#000000` | Contact shadow and depth tint |

Native semantic colors remain dynamic:

| Token | macOS source |
| --- | --- |
| `color.text.primary` | `Color.primary` |
| `color.text.secondary` | `Color.secondary` |
| `color.text.tertiary` | `Color(nsColor: .tertiaryLabelColor)` |
| `color.separator` | `Color(nsColor: .separatorColor)` |
| `color.control.background` | `Color(nsColor: .controlBackgroundColor)` |
| `color.accent.system` | `Color.accentColor` |
| `color.action.destructive` | `Color.red` |
| `color.focus` | `Color(nsColor: .keyboardFocusIndicatorColor)` |

### Chromatic Color

Chromatic values remain constant between light and dark appearances. Surrounding neutrals, fill opacity, and inactive-window treatment provide adaptation.

| Token | sRGB | SwiftUI RGB | Character |
| --- | --- | --- | --- |
| `color.blue.500` | `#4D759E` | `(0.30, 0.46, 0.62)` | Precise primary focus |
| `color.cyan.500` | `#4799A6` | `(0.28, 0.60, 0.65)` | Cool direction |
| `color.amber.500` | `#BF782E` | `(0.75, 0.47, 0.18)` | Warm direction or caution |
| `color.graphite.500` | `#85919E` | `(0.52, 0.57, 0.62)` | Neutral comparison |
| `color.green.500` | `#4F9E78` | `(0.31, 0.62, 0.47)` | Constructive action |
| `color.green.600` | `#4F9C59` | `(0.31, 0.61, 0.35)` | Positive state |
| `color.violet.500` | `#8761A3` | `(0.53, 0.38, 0.64)` | Secondary emphasis |
| `color.indigo.500` | `#7361A6` | `(0.45, 0.38, 0.65)` | Secondary direction |
| `color.red.600` | `#BF3D38` | `(0.75, 0.24, 0.22)` | Critical state |
| `color.teal.500` | `#479687` | `(0.28, 0.59, 0.53)` | Constructive secondary action |

Semantic aliases:

| Token | Reference |
| --- | --- |
| `color.surface.canvas` | `color.neutral.canvas` |
| `color.surface.raised` | `color.neutral.canvas.raised` |
| `color.accent.primary` | `color.blue.500` |
| `color.accent.secondary` | `color.violet.500` |
| `color.direction.a` | `color.cyan.500` |
| `color.direction.b` | `color.amber.500` |
| `color.status.positive` | `color.green.600` |
| `color.status.caution` | `color.amber.500` |
| `color.status.critical` | `color.red.600` |

`color.accent.system` is consumed by native controls. Set the window or application tint to `color.accent.primary` when native selection should align with the fixed palette; do not replace native internal drawing with a hard-coded fill. Fixed data marks continue to use `color.accent.primary` directly.

Neutral colors cover approximately 85-92% of a rendered surface. Use one dominant accent and at most one supporting accent in the same visual group. Avoid rainbow palettes and colored gradients. Neutral gradients exist only to communicate material thickness.

### Spacing and Shape

Spacing tokens define internal rhythm and optical construction, not page layout.

| Token | Value | Use |
| --- | ---: | --- |
| `space.050` | `2 pt` | Tight type separation |
| `space.100` | `4 pt` | Compact inline separation |
| `space.150` | `6 pt` | Control content gap |
| `space.200` | `8 pt` | Standard inline gap |
| `space.250` | `10 pt` | Icon-to-label gap |
| `space.300` | `12 pt` | Compact surface inset |
| `space.400` | `16 pt` | Standard surface inset |
| `space.450` | `18 pt` | Generous surface inset |

| Token | Value | Use |
| --- | ---: | --- |
| `radius.small` | `5 pt` | Small tags and callouts |
| `radius.control.compact` | `6 pt` | Compact action, segmented wrapper, and icon control |
| `radius.control.regular` | `7 pt` | Regular and large action control |
| `radius.icon` | `7 pt` | Standalone icon base |
| `radius.panel` | `8 pt` | Material surfaces |
| `stroke.hairline` | `0.6 pt` | Optical edge |
| `stroke.surface` | `0.75 pt` | Standard outline |
| `stroke.surface.contrast.increased` | `1 pt` | Increased-contrast outline |
| `stroke.focus` | `2 pt` | Keyboard focus ring |

All rounded rectangles use continuous corners. Choose a named radius; do not scale a radius with its component.

### Typography

Typography uses native system families, zero letter spacing, and platform-default line metrics.

| Token | Family | Size | Weight | Character |
| --- | --- | ---: | --- | --- |
| `type.display` | SF Pro Display | `26 pt` | Semibold | Highest visual emphasis |
| `type.title` | SF Pro Display | `20 pt` | Semibold | Primary title |
| `type.section` | SF Pro Display | `17 pt` | Medium | Compact heading |
| `type.body` | SF Pro Text | `13 pt` | Regular | Primary reading text |
| `type.label` | SF Pro Text | `12 pt` | Medium | Labels and compact annotations |
| `type.caption` | SF Pro Text | `11 pt` | Regular | Supporting text |
| `type.micro` | SF Pro Text | `10 pt` | Regular | Dense helper text |
| `type.value.large` | SF Pro Display | `48 pt` | Light | Singular numeric emphasis |
| `type.value.medium` | SF Pro Display | `36 pt` | Regular | Compact numeric emphasis |
| `type.unit` | SF Pro Text | `12 pt` | Regular | Subordinate unit |
| `type.data` | SF Mono | `12 pt` | Regular | Paths, times, identifiers, and tabular values |

Use `monospacedDigit()` for numeric text that changes in place. A value and its unit share the first text baseline. SF Pro Display is reserved for emphasis; dense surfaces use SF Pro Text or SF Mono.

### Opacity

| Token | Value | Use |
| --- | ---: | --- |
| `opacity.fill.subtle` | `0.10` | Quiet accent fill |
| `opacity.fill.standard` | `0.12` | Selected fill |
| `opacity.border.standard` | `0.13` | Surface outline |
| `opacity.border.contrast.increased` | `0.40` | Increased-contrast outline |
| `opacity.window.inactive.accent` | `0.72` | Accent in an inactive window |
| `opacity.window.inactive.shadow` | `0.70` | Elevation in an inactive window |
| `opacity.disabled.control` | `0.46` | Disabled text control |
| `opacity.disabled.icon` | `0.42` | Disabled icon control |
| `opacity.unavailable` | `0.30` | Unavailable content |

### Motion

| Token | Duration | Curve | Use |
| --- | ---: | --- | --- |
| `motion.press` | `0.10 s` | `curve.ease.out` | Contact compression |
| `motion.hover` | `0.12 s` | `curve.ease.out` | Hover response |
| `motion.state` | `0.20 s` | `curve.ease.in.out` | Selection and focus change |
| `motion.enter` | `0.28 s` | `curve.ease.out` | Material entering or expanding |
| `motion.sample` | `0.36 s` | `curve.ease.in.out` | Continuous value transition |
| `motion.settle` | `0.40 s` | `curve.ease.in.out` | Small geometry transformation |
| `motion.chart.histogram` | `0.50 s` | `curve.ease.in.out` | Histogram height transition |
| `motion.chart.meter` | `0.48 s` | `curve.ease.in.out` | Segmented-meter transition |
| `motion.chart.donut` | `0.55 s` | `curve.ease.in.out` | Donut arc transition |

| Token | Cubic-bezier control points |
| --- | --- |
| `curve.ease.out` | `(0.16, 1.00, 0.30, 1.00)` |
| `curve.ease.in` | `(0.70, 0.00, 0.84, 0.00)` |
| `curve.ease.in.out` | `(0.65, 0.00, 0.35, 1.00)` |

`motion.spring.settle` uses mass `1`, stiffness `260`, damping `32.25`, and initial velocity `0`. The damping is approximately critical, `c = 2 * sqrt(k * m)`, producing a prompt settle without decorative overshoot.

Reduce Motion resolves all duration tokens to `0 s`, replaces the spring with an immediate state change, and preserves the final visual state.

## Window and Material Environment

Native material rendering depends on the window beneath it. Configure the window before evaluating any surface token.

| Token | Material enabled | Material disabled or Reduced Transparency |
| --- | --- | --- |
| `window.alpha` | `1` | `1` |
| `window.opaque` | `false` | `true` |
| `window.background` | Clear | `NSColor.windowBackgroundColor` |
| `window.content.full.size` | `true` | `true` |
| `window.title.visibility` | Hidden | Hidden |
| `window.titlebar.transparent` | `true` | `true` |
| `window.toolbar.style` | `NSWindow.ToolbarStyle.unifiedCompact` | `NSWindow.ToolbarStyle.unifiedCompact` |

The canvas extends beneath the titlebar and toolbar. Neither region receives an independent floating surface. The base immediately beneath every `ultraThinMaterial` layer is `color.surface.canvas`; never place material directly over a fully clear content hierarchy.

Canvas material uses SwiftUI `ultraThinMaterial` within the window. A glass surface uses `ultraThinMaterial` over the already-rendered canvas, so the two layers produce different depth despite sharing the same system material. Let system material follow the window's active state; do not force an always-active `NSVisualEffectView` state.

`effect.full` is the only normative visual-effect environment. It uses a transparent window with a clear background, canvas and surface materials enabled, both elevation layers enabled, and the declared motion durations. Design reviews, token comparisons, and canonical captures always begin in this mode.

Accessibility overrides take precedence over `effect.full`. Reduced Transparency forces the documented opaque window and surface fallbacks. Reduce Motion resolves motion to the final state immediately. These substitutions preserve visual hierarchy but do not define an alternate design mode. Any product-controlled performance fallback belongs in implementation documentation and must not be used to approve design fidelity.

## Surface Recipes

### Canvas

| Token | Light | Dark |
| --- | --- | --- |
| `canvas.background` | `color.surface.canvas` | `color.surface.canvas` |
| `canvas.material.opacity` | `0.34` | `0.46` |
| `canvas.gradient.start` | White `0.34` | White `0.028` |
| `canvas.gradient.middle` | Clear | Clear |
| `canvas.gradient.end` | Black `0.035` | Black `0.16` |
| `canvas.gradient.axis` | Top-leading to bottom-trailing | Top-leading to bottom-trailing |

Layer order is base color, `ultraThinMaterial`, then neutral gradient. Reduced Transparency removes the material and gradient but retains the base color.

### Glass

| Token | Value |
| --- | --- |
| `surface.glass.radius` | `radius.panel` |
| `surface.glass.inset` | `space.450` |
| `surface.glass.material` | `ultraThinMaterial` |
| `surface.glass.fallback` | `color.surface.raised` |
| `surface.glass.border.width` | `stroke.surface` |
| `surface.glass.border.color` | `color.text.primary` at `opacity.border.standard` |
| `surface.glass.border.inner.width` | `0.5 pt` |
| `surface.glass.border.inner.inset` | `1.25 pt` |

Layer recipe, back to front:

1. Fill a continuous rounded rectangle with `surface.glass.material`.
2. Tint it white `0.22` in light appearance or black `0.16` in dark appearance.
3. Add a top-leading gradient: light `[white 0.30, clear, black 0.025]`; dark `[white 0.045, clear, black 0.10]`.
4. Draw the standard outline.
5. Draw the optical edge with `stroke.hairline`: light `[white 0.72, white 0.025, black 0.10]`; dark `[white 0.20, white 0.025, black 0.34]`.
6. Inset `1.25 pt` and draw a `0.5 pt` white highlight at `0.20` light or `0.035` dark.
7. Apply both elevation layers:

| Token | Light | Dark |
| --- | --- | --- |
| `elevation.glass.contact` | Black `0.10`, blur `7 pt`, y `3 pt` | Black `0.38`, blur `9 pt`, y `3 pt` |
| `elevation.glass.highlight` | White `0.30`, blur `1 pt`, y `-0.5 pt` | White `0.025`, blur `1 pt`, y `-0.5 pt` |

### Non-Glass Surfaces

| Surface | Fill | Border and edge | Elevation |
| --- | --- | --- | --- |
| `surface.flat` | Clear | Separator at `0.55`, `stroke.hairline` where separation is needed | None |
| `surface.opaque.raised` | `color.surface.raised` | Primary `0.10`, `stroke.surface`; top white edge `0.12` light or `0.04` dark | Light: black `0.06`, blur `4 pt`, y `1 pt`; dark: black `0.22`, blur `5 pt`, y `2 pt` |
| `surface.opaque.recessed` | Light: black `0.035`; dark: white `0.025`, over canvas | Inner top edge: black `0.08` light or black `0.34` dark; lower white edge `0.18` light or `0.04` dark | Inset only; no outer shadow |
| `surface.overlay.temporary` | `thickMaterial` with raised tint `0.18` | Primary `0.16`, `stroke.surface`; inner white `0.10`, `0.5 pt` | Light: black `0.16`, blur `12 pt`, y `5 pt`; dark: black `0.48`, blur `14 pt`, y `6 pt` |
| `surface.selection` | Active accent `0.12` | Active accent `0.28`, `stroke.surface` | None |

Use a non-glass surface whenever translucency does not communicate a distinct physical plane. Do not nest glass merely to increase contrast.

During live resize, every glass or temporary material resolves to its opaque equivalent and loses gradients and elevation. Geometry and borders remain unchanged.

## Control State Recipe

Native and custom controls are separate material families. Do not redraw a native control from the custom action-button recipe or treat one generic rectangle as representative of both.

### Native Segmented Control

The segment shape, pressed state, selection indicator, type metrics, and inactive-window response come from a native macOS `Picker` with `.segmented` style. The system owns these internal pixels; tokens define only the wrapper and tint.

| Token | Value |
| --- | --- |
| `control.segmented.renderer` | Native `Picker` with `.pickerStyle(.segmented)` |
| `control.segmented.tint` | `color.text.secondary` at `0.72` |
| `control.segmented.wrapper.padding` | `2 pt` |
| `control.segmented.wrapper.radius` | `radius.control.compact` |
| `control.segmented.wrapper.fill` | `color.control.background` at `0.48` |
| `control.segmented.wrapper.border` | `color.text.primary` at `0.12`, `0.6 pt` |

Do not place custom hover, pressed, or selected fills over the native segments. Validate those states in a real active and inactive window on each supported macOS appearance.

### Custom Action Button

| Size | Minimum height | Horizontal inset | Font | Radius |
| --- | ---: | ---: | --- | --- |
| `control.action.compact` | `30 pt` | `10 pt` | Native caption, Semibold | `radius.control.compact` |
| `control.action.regular` | `34 pt` | `13 pt` | Native callout, Semibold | `radius.control.regular` |
| `control.action.large` | `38 pt` | `16 pt` | Native body, Semibold | `radius.control.regular` |

All action-button sizes use a `0.5 pt` top white highlight: opacity `0.07` for neutral and `0.16` for accent-filled or destructive variants.

| State | Neutral fill | Accent fill | Destructive fill | Border | Elevation |
| --- | --- | --- | --- | --- | --- |
| `rest` | `color.control.background` at `0.92` | `color.accent.system` at `0.86` | `color.action.destructive` at `1` | Neutral: separator `0.90`, `0.75 pt`; filled: white `0.18`, `0.5 pt`; destructive: white `0.20`, `0.5 pt` | Neutral: none; filled: active color `0.20`, blur `2 pt`, y `1 pt` |
| `hover` | Primary `0.09` | `color.accent.system` at `0.92` | `color.action.destructive` at `0.90` | Rest border | Rest elevation |
| `pressed` | Primary `0.13` | `color.accent.system` at `0.78` | `color.action.destructive` at `0.78` | Rest border | None |

Neutral buttons use `color.text.primary`; filled and destructive buttons use white. State transformations are applied after the variant recipe:

| State | Foreground | Fill | Border | Elevation | Transform | Motion |
| --- | --- | --- | --- | --- | --- | --- |
| `rest` | Variant foreground | Variant fill | Variant border | Variant elevation | Scale `1` | None |
| `hover` | Unchanged | Variant hover fill | Unchanged | Unchanged | Scale `1` | `motion.hover` |
| `pressed` | Unchanged | Variant pressed fill | Unchanged | Remove outer shadow | Scale `0.985` | `motion.press` |
| `focus` | State foreground | State fill | Add `color.focus`, `stroke.focus`, outside the content edge | State elevation | Scale `1` | `motion.state` |
| `disabled` | State foreground | State fill | State border | Remove outer shadow | Scale `1`; whole control opacity `0.46` | None |
| `unavailable` | `color.text.tertiary` | Clear | Separator `0.20`, `0.6 pt` | None | Scale `1`; whole control opacity `0.30` | None |

Hover is cleared when the pointer leaves or the window becomes inactive. Pressed never combines with hover elevation. Focus does not alter layout dimensions. Disabled means the control is visible but currently noninteractive; unavailable is visually quieter and has no material response.

## Icon Recipe

Use SF Symbols with monochrome rendering by default. Hierarchical rendering is allowed only when the secondary layer communicates the same semantic role. Multicolor rendering is not part of this visual system.

| Token | Value |
| --- | --- |
| `icon.weight` | Medium |
| `icon.size.micro` | `11 pt` |
| `icon.size.control` | `13 pt` |
| `icon.size.emphasis` | `22 pt` |
| `icon.foreground` | `color.text.primary` |
| `icon.foreground.secondary` | `color.text.secondary` |
| `icon.control.frame.compact` | `26 pt` square |
| `icon.control.frame.regular` | `30 pt` square |
| `icon.control.frame.large` | `32 pt` square |
| `icon.control.radius` | `radius.control.compact` |
| `icon.control.fill.rest` | `color.control.background` at `0.78` |
| `icon.control.fill.hover` | Primary `0.10` |
| `icon.control.fill.pressed` | Primary `0.14` |
| `icon.control.border` | `color.separator` at `0.72`, `0.5 pt` |
| `icon.control.highlight` | Top white edge at `0.08`, `0.5 pt` |
| `icon.control.disabled` | Whole control opacity `opacity.disabled.icon` |

| State | Fill | Border | Opacity | Transform | Motion |
| --- | --- | --- | ---: | --- | --- |
| `rest` | `icon.control.fill.rest` | `icon.control.border` | `1` | Scale `1` | None |
| `hover` | `icon.control.fill.hover` | `icon.control.border` | `1` | Scale `1` | `motion.hover` |
| `pressed` | `icon.control.fill.pressed` | `icon.control.border` | `1` | Scale `0.96` | `motion.press` |
| `focus` | State fill | Add `color.focus`, `stroke.focus`, outside the content edge | `1` | Scale `1` | `motion.state` |
| `disabled` | `icon.control.fill.rest` | `icon.control.border` | `0.42` | Scale `1` | None |
| `unavailable` | Clear | None | `0.30` | Scale `1` | None |

A standalone emphasis icon may use a base filled with its semantic color at `0.10`, `radius.icon`, and a `0.5 pt` border of the same color at `0.18`. It has no contact shadow. Icon geometry remains centered on the optical, not merely mathematical, bounds of the symbol.

Only real SF Symbols are valid in a visual reference. Hand-drawn circles, chevrons, or line approximations do not demonstrate symbol weight, optical bounds, or native antialiasing.

## Chart Visual Language

Charts are precision instruments rendered inside the same `effect.full` material environment as every other surface. Their depth comes from the containing glass plane, a quiet plot tint, translucent area fills, and a temporary tooltip plane. Data marks themselves remain optically flat: never add glow, bloom, bevel, or drop shadow to a line, point, bar, segment, threshold, or arc.

Chart tokens describe marks and plot treatment only. They do not prescribe chart placement, surrounding content, domain labels, time ranges, data density, or the number of charts in an interface.

### Chart Color Selection

Use color semantically before assigning it by series order. `color.status.critical` is reserved for a critical threshold or the portion beyond it; `color.status.positive` is reserved for an explicitly positive state. Neither color enters the ordinary categorical sequence.

| Token | Reference | Use |
| --- | --- | --- |
| `chart.color.series.01` | `color.blue.500` | Single series and first categorical series |
| `chart.color.series.02` | `color.cyan.500` | Second categorical series |
| `chart.color.series.03` | `color.amber.500` | Third categorical series |
| `chart.color.series.04` | `color.graphite.500` | Fourth categorical series or neutral comparison |
| `chart.color.series.05` | `color.green.500` | Fifth categorical series |
| `chart.color.series.06` | `color.violet.500` | Sixth categorical series |
| `chart.color.series.07` | `color.indigo.500` | Seventh categorical series |
| `chart.color.series.08` | `color.teal.500` | Eighth categorical series |
| `chart.color.direction.a` | `color.direction.a` | First member of an opposed directional pair |
| `chart.color.direction.b` | `color.direction.b` | Second member of an opposed directional pair |
| `chart.color.threshold` | `color.status.critical` | Critical rule and over-threshold region only |

For one series, use `chart.color.series.01`. For an opposed pair, use `chart.color.direction.a` and `chart.color.direction.b`; do not use that pairing for unrelated categories. For ordinary multi-series comparison, assign colors in numeric token order and keep the assignment stable across every rendering of the same series identity. Prefer direct labels for more than four simultaneous series. Color is never the sole differentiator: pair it with a solid/dashed line, mark shape, direct label, or signed position whenever series can overlap or color perception is uncertain.

Categorical series keep their chromatic values across Light and Dark appearances. The device throughput pair uses the adaptive values below. Inactive windows multiply the rendered chromatic opacity by `opacity.window.inactive.accent`. Increased Contrast strengthens neutral boundaries, not saturation.

### Native device throughput

| Role | Light sRGB | Dark sRGB | Line |
| --- | --- | --- | --- |
| Device read | 0.22, 0.40, 0.76 | 0.60, 0.73, 0.89 | 4 pt dash, 3 pt gap |
| Device write | 0.00, 0.45, 0.38 | 0.32, 0.83, 0.64 | Solid |

The amber rule marks the configured reference. Red marks the portion of a write trace above that reference. The sustained activity message uses the monitor's duration check. A selected sample belongs to the device timeline. The writer link carries its own application aggregation time.

The primary plot and storage composition use 16 pt continuous corners and a single shadow on the static background. Secondary summaries use 12 pt corners. Rows share a plane with separators. Hover feedback takes 120 ms and disclosure takes 180 ms. Suppress decorative movement during live resize, complete window occlusion, inactive cached pages, low effects and Reduce Motion. Keep keyboard focus visible. Show the selected chart point, table row or small range underline in place of a full-panel outline. The sample range selector moves its thumb over 170 ms. Keep the previous graph mounted until a single projection with new axes, data, and peak is ready. Restrict the 160 ms range transition to the plotted traces. The network miniature always shows the last minute. Its detail follows the selected range.

Storage composition uses a ring and an adjacent legend. Each colored arc represents the source's share of the measured total. Unattributed bytes occupy the neutral remainder. Keep the center and the neutral arc inactive. Give each source an accessible button in the legend so small arcs have a full-size target. In a narrow window, stack the volume summary below the ring and use a single legend column when two cannot fit.

### Plot and Mark Tokens

| Token | Value | Use |
| --- | --- | --- |
| `chart.plot.fill.standard` | `color.text.secondary` at `0.035` | Default plot-area tint |
| `chart.plot.fill.precision` | `color.text.primary` at `0.012` | Nearly clear plot for dense or precise marks |
| `chart.grid.color` | `color.text.secondary` at `0.10` | Major grid line |
| `chart.grid.width` | `0.5 pt` | Major grid line |
| `chart.axis.color` | `color.text.secondary` at `0.26` | Baseline or opposed-bar center axis |
| `chart.axis.width` | `0.75 pt` | Baseline or opposed-bar center axis |
| `chart.line.width` | `1.7 pt` | Standard line series |
| `chart.line.width.emphasis` | `2 pt` | Secondary trace requiring a dashed distinction |
| `chart.line.dash.comparison` | `[6 pt, 4 pt]` | Overlapping comparison or second trace |
| `chart.area.opacity.primary` | `0.12` | First or single-series area |
| `chart.area.opacity.secondary` | `0.10` | Second area in the same plot |
| `chart.area.opacity.single` | `0.11` | Quiet single-area alternative |
| `chart.point.diameter` | `6 pt` | Selected point only |
| `chart.selection.rule.color` | `color.text.secondary` at `0.70` | Historical selection rule |
| `chart.selection.rule.color.quiet` | `color.text.secondary` at `0.55` | Dense or streaming selection rule |
| `chart.selection.rule.width` | `0.75 pt` | Selection rule |
| `chart.threshold.color` | `chart.color.threshold` at `0.72` | Critical rule |
| `chart.threshold.color.quiet` | `chart.color.threshold` at `0.58` | Critical rule behind dense marks |
| `chart.threshold.width` | `0.8 pt` | Critical rule |
| `chart.threshold.dash` | `[5 pt, 4 pt]` | Critical rule |
| `chart.threshold.area.opacity` | `0.10` | Region beyond a critical threshold |

Use axis and grid marks only when they improve comparison. Avoid enclosing a plot in an additional border when its containing surface and plot tint already establish the plane. Axis labels use `type.micro` or native caption metrics with `color.text.secondary`; changing numeric labels use monospaced digits.

### Line and Area Charts

- A live or streaming line uses `chart.line.width`, linear interpolation, and `motion.sample`. Preserve continuity by translating or interpolating existing marks instead of cross-fading the entire plot.
- A historical trend uses `chart.line.width` with monotone interpolation. Break the path at unavailable intervals; never interpolate across missing samples.
- A line may use an area fill only when cumulative magnitude is visually relevant. Use `chart.area.opacity.primary` for the primary series and `chart.area.opacity.secondary` for the second. Do not stack translucent fills merely for decoration.
- When two traces overlap and color alone is insufficient, keep the first line solid and use `chart.line.width.emphasis` with `chart.line.dash.comparison` for the second. Dash rhythm is a semantic differentiator and must remain stable during animation.
- Resting points are omitted. Show a `chart.point.diameter` point only for a selected sample, endpoint requiring direct annotation, or discrete sample whose existence is itself meaningful.

### Bars and Compact Quantitative Marks

| Token | Value | Use |
| --- | --- | --- |
| `chart.bar.radius` | `1.5 pt` | Micro histogram bar |
| `chart.bar.gap` | `3 pt` | Micro histogram gap |
| `chart.bar.width.minimum` | `2 pt` | Micro histogram minimum width |
| `chart.bar.height.minimum` | `3 pt` | Visible nonzero histogram sample |
| `chart.bar.opacity.active` | `0.70` | Standard histogram bar |
| `chart.bar.opacity.missing` | `0.14` | Missing-sample placeholder using `color.text.secondary` |
| `chart.bar.opposed.radius` | `1.2 pt` | Bidirectional bar end |
| `chart.bar.opposed.opacity.a` | `0.68` | First side of a bidirectional pair |
| `chart.bar.opposed.opacity.b` | `0.72` | Second side of a bidirectional pair |

A micro histogram uses one series color and a constant baseline. Animate height with `motion.chart.histogram`; do not animate bars from arbitrary positions. A missing sample uses the neutral missing token and remains distinguishable from a known zero. Bidirectional bars share a single center axis, project opposed values to opposite sides of it, and use `chart.color.direction.a` / `chart.color.direction.b`; the signed position and color both communicate direction.

### Segmented Meter and Donut

| Token | Value | Use |
| --- | --- | --- |
| `chart.meter.segment.count` | `10` | Canonical calibration meter |
| `chart.meter.segment.gap` | `1.25 pt` | Gap between segments |
| `chart.meter.segment.opacity.active` | `0.74` | Active segment |
| `chart.meter.segment.opacity.inactive` | `0.15` | Inactive segment |
| `chart.meter.segment.opacity.caution` | `0.84` | Caution segment using `color.status.caution` |
| `chart.meter.border` | `color.text.primary` at `0.05`, `0.5 pt` | Meter optical boundary |
| `chart.donut.track` | `color.text.secondary` at `0.18` | Donut track |
| `chart.donut.stroke.width` | `8 pt` | Track and value arc |
| `chart.donut.value.opacity` | `0.78` | Value arc |
| `chart.donut.cap` | Butt | Arc cap |
| `chart.donut.start.angle` | `-90 deg` | Twelve-o'clock origin |

A segmented meter communicates quantized progression, not a continuous distribution. Activate segments from a stable origin and animate with `motion.chart.meter`; use caution color only after a real semantic threshold is crossed. A donut represents one normalized part-to-whole value. Animate its trimmed arc with `motion.chart.donut`, keep the track visible, and place any center value in monospaced digits. Do not use multiple concentric rings as decoration.

### Threshold, Selection, and Tooltip

A critical threshold is a dashed `chart.threshold` rule. If the chart encodes an over-threshold interval, tint only that region with `chart.threshold.area.opacity`; do not recolor the entire plot. Thresholds require a text or symbol label and never rely on red alone.

Selection is a vertical rule plus selected points in each visible series. A pointer hover uses `motion.hover`; keyboard and persistent selection use `motion.state`. Selection must not change plot bounds, line width, or surrounding geometry.

| Token | Value |
| --- | --- |
| `chart.tooltip.material` | `regularMaterial`; `thickMaterial` when more separation is required |
| `chart.tooltip.radius` | `radius.control.compact` |
| `chart.tooltip.inset` | `10 pt` |
| `chart.tooltip.border` | `color.text.primary` at `0.10`, `1 pt`; dense variant uses `color.separator`, `0.5 pt` |
| `chart.tooltip.shadow.light` | Black `0.12`, blur `8 pt`, y `3 pt` |
| `chart.tooltip.shadow.dark` | Black `0.16`, blur `8 pt`, y `3 pt` |
| `chart.tooltip.swatch.diameter` | `6 pt` |
| `chart.tooltip.gap` | `7 pt` |

Tooltip labels use `type.caption`; values use medium weight with monospaced digits. The tooltip is the only chart-local element with a drop shadow. Keep it inside the visible plot or flip its anchor around the selection rule so it never occludes the selected point or clips against the containing surface.

### Chart Appearance and Accessibility

Chart geometry, series identity, and color assignment remain identical across appearances. Light and Dark change only dynamic text, neutral plot tint, grid, axes, tooltip material, and the surrounding `effect.full` material response. Increased Contrast multiplies grid and axis opacity by `1.5`, caps the result at `1`, and raises `chart.selection.rule.width` and `chart.threshold.width` to `1 pt`; it does not increase chroma. Reduced Transparency replaces only material surfaces as documented in the appearance matrix. Reduce Motion preserves the final chart geometry and removes interpolation.

Every chart needs a non-color representation of its series and a textual accessibility summary. Interactive charts expose the selected domain value and every visible series value through the accessibility layer. Missing, unavailable, and zero are distinct states; their spoken and visual representations must remain distinct.

## Appearance Matrix

Later columns override earlier base recipes. Geometry never changes between appearances.

| Element | Light | Dark | Increased Contrast | Reduced Transparency | Inactive Window |
| --- | --- | --- | --- | --- | --- |
| Canvas | Light canvas, material `0.34`, light gradient | Dark canvas, material `0.46`, dark gradient | Keep material; separator and edge opacities multiply by `1.5`, capped at `1` | Opaque canvas only; no material or gradient | System material follows inactive state; base color unchanged |
| Glass | Light glass recipe and light elevation | Dark glass recipe and dark elevation | Outline `0.40` at `1 pt`; inner highlight opacity doubles, capped at `0.40` | Replace material and tint with `surface.opaque.raised`; retain radius and standard outline; remove optical gradient | Accent content opacity `0.72`; shadow opacity multiplied by `0.70`; system material follows inactive state |
| Opaque surface | Light opaque recipe | Dark opaque recipe | Outline `0.30` at `1 pt` | Unchanged | Shadow opacity multiplied by `0.70` |
| Recessed surface | Light inset recipe | Dark inset recipe | Inner top edge opacity multiplied by `1.5` | Unchanged | Unchanged |
| Temporary overlay | Light overlay recipe | Dark overlay recipe | Outline `0.40` at `1 pt` | Replace `thickMaterial` with `color.surface.raised`; retain overlay shadow | Dismiss hover; shadow opacity multiplied by `0.70` |
| Control | Light native semantic colors | Dark native semantic colors | Border `1 pt`; focus ring `3 pt`; fill delta doubles | Use opaque native control background; no material tint | Clear hover and pressed; hide focus ring unless key-window focus remains |
| Accent | Base chromatic value | Base chromatic value | Base value; never increase saturation | Base value | Multiply rendered accent opacity by `0.72` |
| Icon base | Light icon recipe | Dark icon recipe | Border opacity `1`; focus ring `3 pt` | Opaque native control background | Clear hover; multiply accent foreground opacity by `0.72` |
| Chart | Fixed series colors over light neutral plot tokens | Same fixed series colors over dark neutral plot tokens | Grid and axis opacity multiply by `1.5`; selection and threshold rules become `1 pt` | Marks unchanged; tooltip and containing surface use opaque fallbacks | Multiply chromatic mark opacity by `0.72`; dismiss hover tooltip |

Each appearance must be evaluated as a complete native rendering environment. A dark rectangle placed on a light canvas is not evidence of Dark appearance; an opacity-reduced rectangle in an active window is not evidence of an inactive window.

## Pixel Geometry and Rasterization

Point values are evaluated by the native renderer at the target display scale. At `@2x`, `0.5 pt` maps to one device pixel, while `0.6 pt` and `0.75 pt` intentionally use antialiasing across fractional device pixels.

- Use `strokeBorder` for inset optical edges so the shape's outer geometry remains stable.
- Do not round token values to whole pixels in source code.
- Do not judge hairlines, type weight, or shadow blur from a browser-scaled SVG.
- Review raster captures at exactly `100%` or display an `@2x` PNG at half its natural pixel dimensions.
- Embed the sRGB IEC61966-2.1 profile in reference PNGs. Do not convert reference assets through an untagged color pipeline.
- Use native SF Pro and SF Symbols rendering. Font fallback and hand-drawn symbol substitutes invalidate type and icon comparison.

## Motion and Mathematical Behavior

- Limit local feedback translation to `4-12 pt`. Do not use large travel to create importance.
- Animate opacity and position together for material entry. Do not scale-pop resting surfaces.
- Preserve persistent object identity across a state change.
- Interpolate numeric presentation as `v(t) = v0 + (v1 - v0) * E(t)`, where `E(t)` is the chosen curve. Monospaced digits prevent interpolation from changing width.
- Interpolate normalized proportions before projecting them into pixels. Clamp rendered geometry rather than source values.
- Avoid continuous pulsing, glowing, or motion without a state transition.

## Native Reference Capture Protocol

A visual reference is valid only when it is produced by a native calibration view inside the application target.

### Rendering Source

- Compose the calibration view from the production canvas, glass surface, opaque surface, segmented control, action-button style, icon-button style, chart primitives, native text, and SF Symbols.
- Attach it to a real on-screen `NSWindow` configured by the production window configurator. Off-screen SwiftUI image rendering is insufficient for system materials.
- Use neutral calibration content such as `Aa 0123`, lines, swatches, chart marks, and SF Symbols. Do not include a navigation model, page mockup, product label, or application data.
- Place low-contrast neutral and chromatic bands behind glass so blur, tint, and edge transmission can be inspected.
- Include the same line/area, dual-line, threshold, selection, tooltip, histogram, bidirectional-bar, segmented-meter, and donut geometry in Light and Dark captures. Use fixed calibration samples so mark geometry is directly comparable; they are test fixtures, not simulated application state.

### Capture Matrix

Capture the same calibration geometry in each environment:

| Capture | Window | Appearance | Accessibility |
| --- | --- | --- | --- |
| `light.active` | Key and active | Light | Default |
| `light.inactive` | Visible and non-key | Light | Default |
| `dark.active` | Key and active | Dark | Default |
| `dark.inactive` | Visible and non-key | Dark | Default |
| `light.contrast.increased` | Key and active | Light | Increased Contrast |
| `dark.contrast.increased` | Key and active | Dark | Increased Contrast |
| `light.transparency.reduced` | Key and active | Light | Reduced Transparency |
| `dark.transparency.reduced` | Key and active | Dark | Reduced Transparency |

Hover, pressed, focus, selected, disabled, and unavailable controls are captured separately without changing surrounding geometry. Motion is validated with a native screen recording at the display refresh rate; a still image cannot validate timing or spring behavior.

### Capture Metadata

Every reference set records:

- exact macOS product version and build;
- minimum or current supported OS role;
- application commit and design-token revision;
- display scale, expected to be `@2x` for the canonical set;
- embedded color profile, expected to be sRGB IEC61966-2.1;
- Light or Dark appearance, key-window state, Increased Contrast, Reduced Transparency, and Reduce Motion state;
- confirmation that the capture used `effect.full`, plus whether a live resize or accessibility override was active.

Capture on both the minimum supported macOS release and the current supported macOS release because system material and native controls may differ. Compare captures from the same OS family before treating a pixel difference as a regression.

### Acceptance Order

1. Confirm window and accessibility metadata.
2. Compare geometry and component state against the token tables.
3. Compare material, vibrancy, SF Symbols, type rasterization, optical edges, and shadow falloff against the matching native capture at `100%`.
4. Check active/inactive and accessibility substitutions as complete environments.
5. Regenerate captures from code after an intentional token change; never edit the PNG manually.

## Schematic Plates (Non-Normative)

The following SVGs illustrate layer vocabulary only. They are not visual baselines and must not be used for pixel, material, typography, icon, or color approval:

- [Light material layer diagram](docs/assets/design/material-reference-light.svg)
- [Dark material layer diagram](docs/assets/design/material-reference-dark.svg)
- [Control state relationship diagram](docs/assets/design/control-state-reference.svg)
- [Chart visual language diagram](docs/assets/design/chart-visual-language.svg)

The SVGs use approximated fills, blur filters, fallback fonts, and hand-drawn glyphs. Browser scaling further changes fractional strokes. Their labels and relative ordering are useful; their rendered appearance is not authoritative.

## Accessibility

- Pair every color distinction with text, shape, position, or symbol.
- Give icon-only controls an accessible name and hover tooltip.
- Keep keyboard focus indicators visible and geometrically stable.
- Reduced Transparency and Reduce Motion preserve the final visual hierarchy.
- Long text never overlaps adjacent content; this is a rendering requirement, not a page-layout prescription.

## Token Governance

A token changes only when the visual language changes. A local exception does not mutate a global token.

- Keep reference values in one namespace and expose semantic aliases to components.
- Use component tokens for shared material recipes instead of repeating modifier chains.
- Keep raw colors, radii, strokes, shadows, opacities, and motion durations out of consuming views.
- Add a reference token only when no existing value expresses the intended visual relationship.
- Add a semantic token when an existing value needs a stable visual purpose.
- Add a component token when two or more properties must remain optically coupled.
- Document every appearance substitution beside its base token.
