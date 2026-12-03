# Site credits and brand-use record

What the site uses that others own, under which terms, and how each was checked. The
`/credits/` page carries the notices; this file records why the site shows each name as it does.
Checked on 2026-12-03.

## Brand marks

The site shows one brand mark, GitHub's. Every other integration is named in text, since no
guideline found allows its logo on a marketing page.

| Name | What the owner allows | What the site does |
| --- | --- | --- |
| GitHub | brand.github.com/foundations/logo: "Use a permitted GitHub logo to inform others that your project integrates with GitHub"; the logo "should only appear in white, black, or in few cases grey or green"; "Do not modify the permitted GitHub logos, including changing the color". | The Invertocat (from `simple-icons`) beside the GitHub App badge, the pull request, the connected repo and, on phones, the repo `dipper pull` writes into, filled pure black on light and pure white on dark, `CanvasText` in forced colors. The credits page names GitHub's trademarks. |
| Node.js | OpenJS Foundation Trademark Policy: "A logo must not be displayed with color variations" and "Do not use a logo of the OpenJS Foundation on ... websites ... to promote your ... products or services without written permission". Fair use of the word mark needs a trademark notice. | Text only. The code card's file tab uses a Lucide file icon. The credits page says "Node.js is a trademark of the OpenJS Foundation." |
| OpenTelemetry | `simple-icons` lists the mark as CC BY 4.0, but its source, `cncf/artwork`, says "All artwork in this repo is made available under the Linux Foundation trademark usage guidelines", which bar its logos from marketing material without written permission and bar color variations. | Text only. The credits page names The Linux Foundation as owner. |
| Deno | The `simple-icons` SVG is MIT ("Copyright (c) 2018-2024 the Deno authors"). deno.com/brand gives no terms for third-party marketing use. | Text only, since the use could not be confirmed. |
| Bun | The press kit says "Please don't stretch, recolour or put a hat on the bun without asking." The site would recolor it. | Text only. |
| Swift | Apple allows the Swift logo "in course materials and technical publications related to teaching, training, or describing the Swift programming language". A product page is neither. | Text only. |
| Slack | Not checked; the site names Slack in text only. | Text only. |

## Code and fonts

| Work | License | Where the notice is |
| --- | --- | --- |
| Lucide icons (`lucide-static`) | ISC, "Copyright (c) 2026 Lucide Icons and Contributors"; the icons derived from Feather are MIT, "Copyright (c) 2013-present Cole Bemis". | The credits page prints `lucide-static/LICENSE` in full, read at build time. The shared `Icon` drops the per-icon `@license` comment, so the notice appears once. |
| Geist and Geist Mono (`@fontsource-variable/geist`, `geist-mono`) | SIL Open Font License 1.1, "Copyright 2024 The Geist Project Authors". | The credits page names the fonts, their authors and the license. |
| `simple-icons` data | CC0 1.0 for the package; each brand's own terms govern its mark (above). | Nothing needed for CC0. |

## Open questions for the founder

- The OpenJS policy asks for ® after the first use of a registered OpenJS mark on a web page.
  Whether "Node.js" is registered where dipper sells is a legal question; the site currently
  shows no ®.
- The web app credits Lucide nowhere yet; the same notice belongs in its about or settings screen.
