# Vendored assets

Checked in rather than fetched at build time, so the app builds offline and a
given commit always renders identically.

Every file below is byte-identical to the named upstream release. To re-verify
a drop, fetch the source URL and compare the SHA-256 — `shasum -a 256 <file>`
from this directory reproduces the digests exactly.

## KaTeX 0.18.4 — MIT (`katex/LICENSE`)

Source: <https://registry.npmjs.org/katex/-/katex-0.18.4.tgz>, taken from
`package/dist/` — `katex.min.js`, `katex.min.css` and `fonts/*.woff2`. The
build itself reports `version: "0.18.4"`.

| File | SHA-256 |
| --- | --- |
| `katex/katex.min.js` | `2ec5916941ef4383e0314eaabcc712301b06001d9fb68e08d751d2bae5a27a1a` |
| `katex/katex.min.css` | `180c2d77d434d7da51d6625c50a964d4fd6fdbdb9bc8796a0a016c30c49931fb` |
| `katex/LICENSE` | `766ccc1f306c885aa45542a9846bbd0a505b27a0374f146778171c2254ce18e3` |

The 20 WOFF2 faces, all under `katex/fonts/`:

| File | SHA-256 |
| --- | --- |
| `KaTeX_AMS-Regular.woff2` | `0cdd387c9590a1a9f9794560022dbb59654a7d86f187aa0c81495ad42d3a7308` |
| `KaTeX_Caligraphic-Bold.woff2` | `de7701e42cf1f4cf0b766c03fb27977207eee2f4fd5d76fa82188406da43ea4c` |
| `KaTeX_Caligraphic-Regular.woff2` | `5d53e70ad607c2352162dec9e0923fb54ecdafaccbf604cd8dcf7d00facb989b` |
| `KaTeX_Fraktur-Bold.woff2` | `74444efd593c005e3f4573b44524704c0af0a937fe911cca9e94068d0d140d3f` |
| `KaTeX_Fraktur-Regular.woff2` | `51814d270d06ff0255dba0799994fa4d8c84d11f09951d47595f4abb1f3602dc` |
| `KaTeX_Main-Bold.woff2` | `0f60d1b897938ec918c8ce073092411baf9438f6739465693ff18b0f9d20b021` |
| `KaTeX_Main-BoldItalic.woff2` | `99cd42a3c072d918f2f44984a807cf7aa16e13545fd0875fc07c6c65f99e715b` |
| `KaTeX_Main-Italic.woff2` | `97479ca6cce906abc961ecac96faa5f9ca2e61b8e7670d475826bcdee9a7c267` |
| `KaTeX_Main-Regular.woff2` | `c2342cd8b869e01752a9321dc17213fc40d4d04c79688c1d43f2cf316abd7866` |
| `KaTeX_Math-BoldItalic.woff2` | `dc47344dbb6cb5b655c8460d561f4df5f501b90c804ad3c6cec65fe322351ab1` |
| `KaTeX_Math-Italic.woff2` | `7af58c5ec8f132a2ddde9027c6d7814decce4d3b822a11192a42a20e2e973264` |
| `KaTeX_SansSerif-Bold.woff2` | `e99ae51144bf1232efcc1bfe5add36262c6866b0faab24fa75740e1b98577a62` |
| `KaTeX_SansSerif-Italic.woff2` | `00b26ac825e2095056396e0553b8ac26d3f8ad158c3826e28b4c45b385c4714a` |
| `KaTeX_SansSerif-Regular.woff2` | `68e8c73ef42afd3ccec58bf0fba302cce448938e7fc020a5e31f8a952eee1342` |
| `KaTeX_Script-Regular.woff2` | `036d4e95149b69ff9bcc0cd55771efeb25ffa3947293e69acd78d5ac328c684b` |
| `KaTeX_Size1-Regular.woff2` | `6b47c40166b6dbe21a5dfca7718413f2147fd2399be1ba605d8ad39cedf25dfe` |
| `KaTeX_Size2-Regular.woff2` | `d04c54219f9eaec6d4d4fd42dfb28785975a4794d6b2fc71e566b9cd6db842dd` |
| `KaTeX_Size3-Regular.woff2` | `73d591271b1604960cb10bb90fee021670af7297017e0e98480b332d11f51995` |
| `KaTeX_Size4-Regular.woff2` | `a4af7d414440a1c1790825cfb700cf9cf43b0f2c4b04f0ebc523011ad9853ec0` |
| `KaTeX_Typewriter-Regular.woff2` | `71d517d67827787cfabdf186914cc3358eda539e37931941f2b2fd4a21f68c0b` |

**Only WOFF2 is kept**, because WebKit needs no other format — but
`katex.min.css` still declares `.woff` and `.ttf` sources for all twenty faces,
which resolve to nothing here. Harmless in the preview — WebKit takes the first
format it supports — and harmless in §10's export as long as the inliner keys
off the WOFF2 URL; an inliner that walked every `src` entry would go looking for
forty files that are not there.

The fonts are MIT under KaTeX's own licence — the same terms as the code — so
§10 may embed them in a self-contained export. Apple's system typefaces may
not be redistributed, which is why §10 treats body fonts and maths fonts
differently.

## highlight.js 11.12.0 — BSD-3-Clause (`highlight/LICENSE`)

Source:
<https://registry.npmjs.org/@highlightjs/cdn-assets/-/cdn-assets-11.12.0.tgz> —
`package/highlight.min.js` is the common-languages build; the themes come from
`package/styles/`, with `github.css` checked in under the clearer name
`github-light.css`.

| File | SHA-256 |
| --- | --- |
| `highlight/highlight.min.js` | `8ab71eb09c51f501e5e25157d9cff100e46cc29bcbfc744d0b746d451fca7f53` |
| `highlight/github-light.css` (upstream `github.css`) | `3a9a5def8b9c311e5ae43abde85c63133185eed4f0d9f67fea4b00a8308cf066` |
| `highlight/github-dark.css` (upstream `github-dark.css`) | `9f208d022102b1d0c7aebfecd8e42ca7997d5de636649d2b31ea63093d809019` |
| `highlight/LICENSE` | `6c081431591d9df696c82dc598fe1423765b8a299b200ed00b281afd0f64c490` |

Both themes carry their own `pre code.hljs { padding: 1em }` and
`.hljs { background: … }`, which out-specify `preview/base.css`'s `pre code`
rule. `base.css` neutralises them explicitly rather than the theme being
edited, so the drop stays byte-identical to upstream.
