# Vendored assets

Checked in rather than fetched at build time, so the app builds offline and a
given commit always renders identically.

| Asset | Version | Licence |
| --- | --- | --- |
| [KaTeX](https://katex.org) — `katex.min.{js,css}`, 20 WOFF2 faces | 0.18.4 | MIT (`katex/LICENSE`) |
| [highlight.js](https://highlightjs.org) — common-languages build, GitHub themes | 11.12.0 | BSD-3-Clause (`highlight/LICENSE`) |

Only WOFF2 is kept; WebKit needs no other format, and the OFL/MIT terms permit
embedding these fonts in the self-contained export (§10) — unlike the system
typefaces, which is why §10 treats body fonts and maths fonts differently.
