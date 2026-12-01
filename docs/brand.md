# Bind brand assets

The approved Bind identity is concept 01: two interlocking shapes with a shared
negative-space channel. Use the existing SVGs rather than redrawing the mark or
choosing a different wordmark.

All canonical assets live in [`web/public/brand/`](../web/public/brand/). They
have transparent backgrounds and contain only vector paths. The wordmark is
lowercase `bind`, outlined from [Manrope](https://github.com/googlefonts/manrope)
at weight 750 with custom tracking. No font file or runtime font dependency is
needed. This is the wordmark font, not a requirement for the app's UI typography.

## Which asset to use

| Use | Light surface | Dark surface |
| --- | --- | --- |
| Default horizontal logo (login, header, marketing, docs) | [`logo.svg`](../web/public/brand/logo.svg) | [`logo-inverse.svg`](../web/public/brand/logo-inverse.svg) |
| Icon only (compact navigation, avatars, small spaces) | [`icon.svg`](../web/public/brand/icon.svg) | [`icon-inverse.svg`](../web/public/brand/icon-inverse.svg) |
| Centered, stacked logo | [`logo-stacked.svg`](../web/public/brand/logo-stacked.svg) | [`logo-stacked-inverse.svg`](../web/public/brand/logo-stacked-inverse.svg) |
| Browser favicon (adapts to color scheme) | [`favicon.svg`](../web/public/brand/favicon.svg) | Same file |

The primary mark is ink (`#1C1D20`); the inverse is white (`#FFFFFF`).
Choose the variant for the background behind the logo, regardless of the
application's overall theme. Preserve the SVG's aspect ratio, including when
setting an explicit width or height. Do not stretch, rotate, outline, recolor,
or add gradients to the mark.

## Web integration

Vite serves the public directory at the site's root. Reference the canonical
assets using `/brand/` URLs, not filesystem paths:

```html
<link rel="icon" type="image/svg+xml" href="/brand/favicon.svg" />
<img src="/brand/logo.svg" alt="Bind" />
```

Use the inverse asset on dark backgrounds. For a decorative icon next to visible
Bind text, set an empty `alt` attribute so the name is not read twice.

Keep these SVGs as the source of truth across the web app, docs, and marketing.
Export raster sizes from them only for destinations that require raster images.
