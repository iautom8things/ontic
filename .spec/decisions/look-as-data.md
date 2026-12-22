---
id: ontic.decision.look_as_data
status: accepted
date: 2026-12-04
affects:
  - ontic.look
  - ontic.web.shell
  - ontic.tools
---

# The look is audited token versions delivered through one style element; writes pass grammar, bounds, contrast and hue checks

## Context

The owner added this Must Have after the drill, as the condition on "ready to ship this": they ask an agent to change the look, and the agent changes the token. The target is that a look change asked in chat shows on every open page within 5 seconds, with no deploy. The tripwire is a deploy needed to change a color or spacing, which means the tokens requirement failed.

Architecture 03 §12 stored tokens and immutable look versions in Postgres through the ledger, cached them in persistent_term, and rendered one style element per LiveView from an assign. Agents write text that lands in a style element, so validation is a safety rule against injection, not polish. 03 also had a contrast gate, an ask box, and a `look.propose` tool for every agent but the chief.

The red team cut and fixed parts. 04c B1 removed `look.propose`. 04c D6 deferred the contrast gate, and 05 and its stage A2 followed with grammar and bounds only. 04b T7 found that the seed failed its own validator (`calc()` spacing, `%` radii, `none` shadows). 04a T25 found escaping and recovery bugs in the style element. 04e H8 asked for a lint that refuses literal colors and bracket values.

06, decided 2026-12-04, wins over 05 for the look. It adds contrast and hue checks to `look.set_tokens` (stage B2, size S), makes the tool grantable per agent, and defines Undo against later versions.

## Decision

- The look is 160 typed `--o-` tokens. Each token's type comes from code by group and name. The seed is j-ontic's tokens.json in priv/look/, and a judges' polish pass changes data, not the plan.
- `look_tokens` and immutable `look_versions` live in Postgres. Only `Ontic.Look.set/4` writes them, in one ledger transaction with `expected_version`, so a stale writer gets an error instead of clobbering another.
- Every value passes its type's grammar: hex, `rgb()`, `rgba()` or `oklch()` colors; lengths in px, rem, em or ch; numbers; durations; `cubic-bezier()`; font stacks; shadows, `none` included; silhouettes from the closed set of twelve; `calc(var(--o-spacing) * N)`; `%` radii. `;`, braces, `<`, `url(`, `@` and backslashes are refused anywhere in a value. Dimension and number tokens have a min and a max.
- `look.set_tokens` also refuses a change that drops text below 4.5:1 against the backgrounds it sits on, color-mix pairs included, or that puts two agent hues closer than OKLab dE 0.08, or an agent hue closer than 0.06 to any kind tint. The refusal names the failing pair.
- `Ontic.Look.undo(n, expected_version)` reverts only the tokens that still hold vN's values. If a later version vM changed one, it refuses with "vM changed these tokens after this. Undo vM first, or Restore vN-1." A replaced change card reads "Replaced by vM" with Undo off. Restore to vN writes a new version, and Restore to v1 from any version yields the seed.
- `Ontic.Look.CSS.compile/1` writes the light set, the dark set under `prefers-color-scheme`, and the dark set again under `data-theme=dark`. `Ontic.Look.Cache` holds the result in persistent_term, and the ledger listener refreshes it. Every LiveView renders one `<style id="ontic-look">` with `raw(@look.css)` and updates it on the `look` broadcast. The root layout renders `ontic-look-boot` for first paint. The theme choice is a cookie, and the server writes `data-theme`.
- app.css maps Tailwind v4 colors, radii, type and `--spacing` onto `--o-` tokens through `@theme inline`, with `--color-*: initial`. `ontic.lint.literals` refuses hex, `rgb()`, `rgba()` and `oklch()` literals and Tailwind bracket values in lib and assets/css outside priv/look and the safe-scope file, with a short allowlist of literal lengths.
- Recovery: `?look=default` renders the seed for that page load and writes nothing, and the More sheet links to it. Undo, Restore, decision controls and risk marks render on a seed-only `--o-safe-*` scope compiled at build time.
- Grants: `look.tokens` reads the look for any agent. `look.set_tokens` ("Change the look") is on for the chief of staff and grantable per agent. Tools are a field only the owner changes, so an agent asking for the grant waits as a hold. There is no `look.propose`, ask box, hand editor or contrast readout. The Look page's ask link opens the chief's thread.
- `POST /ops/look` on the agent endpoint calls `Look.set` as `{:system, :ops}`.

## Consequences

- A color or spacing change needs no build and no deploy. The 5-second target runs from the token commit to the render on every open page. Ask-to-commit is model latency, which X records and does not gate (05 reading 6).
- An agent cannot inject CSS or HTML through a token, and no look change can hide its own Undo.
- A change cannot make text unreadable or two agents' icons hard to tell apart. The refusal names the pair, so the agent can try a nearby value. This reverses 04c D6 and the global contract's "no contrast gate".
- The seed must pass the contrast and hue checks too. The on-stuck pair that A2 noted at 4.23:1 in light needs a passing seed value.
- Undo can refuse. The owner then undoes the later version first or restores.
- Components can reach only tokens, because literal colors fail `mix precommit`.
- Look tests run `async: false`, because the cache and the broadcast are global.
