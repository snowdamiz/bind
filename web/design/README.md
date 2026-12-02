# dipper design system

`web/design/` holds the tokens, base styles, components and brand files of every dipper web surface. Those are the app in `web/src`, served at `app.<domain>`, and the marketing site in `web/site`, served at `<domain>`. A change to a file here reaches both on their next build.

## Import it through three entries

`web/package.json` declares the entries in `"imports"`. Code outside `design/` imports nothing else from it.

| Entry | Who imports it | What it gives |
| --- | --- | --- |
| `#design/global.css` | Each document entry, once (`src/main.tsx`, `site/src/layouts/page.astro`) | The layer order, the tokens on `:root`, the base styles in `base`, and `:focus-visible`, `.sr-only` and `.skip-link` in `utilities` |
| `#design` | Any `.tsx` file in either surface | `Button`, `buttonClass`, `CenteredCard`, `Icon`, `Logo`, `Notice`, `Spinner`, `TextField`, and three recipes for elements of your own: `displayClass(size)`, the condensed heading face at one of the display steps in `tokens.css`, `raisedClass`, the card surface, and `insetClass`, a card of window ground set into a raised surface. It imports `global.css` first. |
| `#design/vite` | Each build config (`vite.config.ts`, `site/astro.config.ts`) | `design()`, the plugin that sets the CSS build and serves `design/public/` at `/` |

```tsx
import { buttonClass, CenteredCard, Notice } from "#design";

<a class={buttonClass({ variant: "primary", size: "lg" })} href="/login">Sign in</a>
<Notice tone="info" title="Private beta">Open to a small group of teams.</Notice>
```

```ts
// vite.config.ts
plugins: [solid(), design(), useFixture && fixtureApi()],
// site/astro.config.ts
vite: { plugins: [design()] },
```

On the site, `.astro` files import only `#design/global.css` and arrange sections and islands. Use components from `.tsx` files, which `tsc` checks. `astro check` does not support TypeScript 7.

## Rules the tests enforce

- `global.css` declares `@layer base, components, utilities` once. `base.css` sits in `base`, each `ui/*.module.css` opens with `@layer components {`, and `utilities.css` sits in `utilities`. Surface CSS stays unlayered, so it wins over all three in any bundle order. `boundary.test.ts` fails on a component stylesheet outside the layer. `e2e/design-parity.spec.ts` checks that both builds ship the three layer blocks in that order, byte for byte.
- The focus ring is an `outline` (`--focus-outline`, `--focus-offset`), and elevation is a `box-shadow`. A surface's shadow cannot hide the ring. A surface rule that sets `outline` on a focusable element can. `stopsWithoutFocusIndicator` in `e2e/helpers.ts` walks the tab order of the app and of the site, and fails on a stop without an outline, a stop another element covers, such as a sticky header over the skip link, a stop whose outline a scrolling or clipping ancestor cuts off, a stop under a mask, and a visible control the walk never reaches.
- `design()` builds CSS with Lightning CSS for `es2023` (Chrome 110, Safari 16.4) in every Vite environment. It lowers every `light-dark()` and `oklch()` the same way on every surface, so a nested `color-scheme: dark` section does not work in production. `boundary.test.ts` fails on a `color-scheme` declaration outside `base.css` and `tokens.css`. `vite.test.ts` checks an environment that a framework pins to `esnext`, as Astro pins its client environment. `e2e/design-parity.spec.ts` checks that both builds ship the same token rules.
- `tokens.css` sets every color as a `light-dark()` pair in oklch. `contrast.test.ts` reads it and fails when a text color drops below WCAG AA (4.5:1) on a ground it is set on, or the focus ring below 3:1, in either scheme. A surface that must look different, such as the inverse band, a field well or a nav row, gets its own named pair, because the production build resolves tokens at `:root`.
- `global.css` imports the two self-hosted OFL faces, Instrument Sans (both axes, so display type uses its narrow width) and JetBrains Mono, from `@fontsource-variable`. `design()` inlines no asset, so every woff2 ships as a file that `default-src 'self'` allows.
- Brand SVGs live in `public/brand/` and every build serves them at `/brand/`. Use them as [docs/brand.md](../../docs/brand.md) describes. Put only files that every surface serves in `public/`. Neither surface has root files of its own yet, such as its own `robots.txt`. `design()` stops a build whose root holds its own `public/`, because Vite would serve `design/public/` in its place, and `vite.test.ts` checks that.
- Breakpoints use half-open range syntax, `(width < 48rem)` below a step and `(width >= 64rem)` at or above it, so no width matches both sides of a step. `boundary.test.ts` fails on `min-width`, `max-width`, `<=` or `>` in a media or container query.
- Code outside `design/` imports it only through the three entries. `design/` imports nothing outside itself, and the site imports no app code. `boundary.test.ts` fails on a relative import that breaks one of these rules, on an undeclared `#design/...` path, and on an `.astro` file that imports any `#design` entry other than `#design/global.css`.

## Rebase a branch cut before the move

`tools/migrate.mjs` moved seven components, `base.css`, `tokens.css` and the brand SVGs here from `src/ui`, `src/styles` and `public/brand`, wrapped each of those component stylesheets in its layer, and pointed the app's imports of them at `#design`. It names every file it moves, so a file added to `src/ui`, `src/styles` or `public` since the move stays where it is. If rebasing a branch cut before the move brings back one of those files in its old place or an old import line, run `node design/tools/migrate.mjs` from `web/`. A second run changes nothing, and a branch cut after the move has no use for it. `tools/migrate.test.ts` runs it on such a branch in a scratch repository.
