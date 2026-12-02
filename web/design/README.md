# dipper design system

`web/design/` holds the tokens, base styles, components and brand files of every dipper web surface. Today that is the app in `web/src`, served at `app.<domain>`. A change to a file here reaches every surface on its next build.

## Import it through three entries

`web/package.json` declares the entries in `"imports"`. Code outside `design/` imports nothing else from it.

| Entry | Who imports it | What it gives |
| --- | --- | --- |
| `#design/global.css` | Each document entry, once (`src/main.tsx`) | The layer order, the tokens on `:root`, the base styles in `base`, and `:focus-visible`, `.sr-only` and `.skip-link` in `utilities` |
| `#design` | Any `.tsx` file | `Button`, `buttonClass`, `CenteredCard`, `Icon`, `Logo`, `Notice`, `Spinner`, `TextField`. It imports `global.css` first. |
| `#design/vite` | Each Vite config (`vite.config.ts`) | `design()`, the plugin that sets the CSS build and serves `design/public/` at `/` |

```tsx
import { buttonClass, CenteredCard, Notice } from "#design";

<a class={buttonClass({ variant: "primary", size: "lg" })} href="/login">Sign in</a>
<Notice tone="info" title="Private beta">Open to a small group of teams.</Notice>
```

```ts
// vite.config.ts
plugins: [solid(), design(), useFixture && fixtureApi()],
```

## Rules the tests enforce

- `global.css` declares `@layer base, components, utilities` once. `base.css` sits in `base`, each `ui/*.module.css` opens with `@layer components {`, and `utilities.css` sits in `utilities`. Surface CSS stays unlayered, so it wins over all three in any bundle order. `boundary.test.ts` fails on a component stylesheet outside the layer.
- The focus ring is an `outline` (`--focus-outline`, `--focus-offset`), and elevation is a `box-shadow`. A surface's shadow cannot hide the ring. A surface rule that sets `outline` on a focusable element can, and `e2e/focus.spec.ts` fails on any tab stop without an outline.
- `design()` builds CSS with Lightning CSS for `es2023` (Chrome 110, Safari 16.4) in every Vite environment. It lowers every `light-dark()` and `oklch()` the same way on every surface, so a nested `color-scheme: dark` section does not work in production. `vite.test.ts` checks an environment that a framework pins to `esnext`.
- Brand SVGs live in `public/brand/` and every build serves them at `/brand/`. Use them as [docs/brand.md](../../docs/brand.md) describes. Put only files that every surface serves in `public/`.
- Code outside `design/` imports it only through the three entries. `design/` imports nothing outside itself. `boundary.test.ts` fails on a relative import that crosses either way and on an undeclared `#design/...` path.

## Rebase a branch cut before the move

`tools/migrate.mjs` moved seven components, `base.css`, `tokens.css` and the brand SVGs here from `src/ui`, `src/styles` and `public/brand`, wrapped each of those component stylesheets in its layer, and pointed the app's imports of them at `#design`. It names every file it moves, so a file added to `src/ui`, `src/styles` or `public` since the move stays where it is. If rebasing a branch cut before the move brings back one of those files in its old place or an old import line, run `node design/tools/migrate.mjs` from `web/`. A second run changes nothing, and a branch cut after the move has no use for it. `tools/migrate.test.ts` runs it on such a branch in a scratch repository.
