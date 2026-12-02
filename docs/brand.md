# dipper brand assets

The logo pairs the split ribbon icon with the lowercase dipper wordmark.
The mark shows a log line turning into fields. The canonical SVGs in
[`web/design/public/brand/`](../web/design/public/brand/) have transparent backgrounds and
store the lettering as vector outlines.

## Which asset to use

| Use | Light surface | Dark surface |
| --- | --- | --- |
| Default horizontal logo (login, header, marketing, docs) | [`logo.svg`](../web/design/public/brand/logo.svg) | [`logo-inverse.svg`](../web/design/public/brand/logo-inverse.svg) |
| Icon only (compact navigation, avatars, small spaces) | [`icon.svg`](../web/design/public/brand/icon.svg) | [`icon-inverse.svg`](../web/design/public/brand/icon-inverse.svg) |
| Centered, stacked logo | [`logo-stacked.svg`](../web/design/public/brand/logo-stacked.svg) | [`logo-stacked-inverse.svg`](../web/design/public/brand/logo-stacked-inverse.svg) |
| Browser favicon (adapts to color scheme) | [`favicon.svg`](../web/design/public/brand/favicon.svg) | Same file |

The primary mark is ink (`#1C1D20`); the inverse is white (`#FFFFFF`).
Choose the variant for the background behind the logo, regardless of the
application's overall theme. Preserve the SVG's aspect ratio, including when
setting an explicit width or height. Do not stretch, rotate, outline, recolor,
or add gradients to the mark.

## Web integration

The `design()` Vite plugin in `web/design/vite.ts` makes `web/design/public/`
the public directory of every build that uses the design system, so each build
serves these files under `/brand/`. Reference the canonical assets using
`/brand/` URLs, not filesystem paths:

```html
<link rel="icon" type="image/svg+xml" href="/brand/favicon.svg" />
<img src="/brand/logo.svg" alt="dipper" />
```

Use the inverse asset on dark backgrounds. For a decorative icon next to visible
dipper text, set an empty `alt` attribute so the name is not read twice.

Keep these SVGs as the source of truth across the web app, docs, and marketing.
Export raster sizes from them only for destinations that require raster images.
