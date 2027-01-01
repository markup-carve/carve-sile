# carve-sile

Experimental [Carve](https://markup-carve.github.io/carve/) input support for
[SILE](https://sile-typesetter.org/) and
[resilient.sile](https://github.com/Omikhleia/resilient.sile).

The inputter consumes the Carve 0.2 tree (AST contract 3.0) directly:

```text
.crv -> carve ast -> Carve tree -> native Lua renderer -> SILE -> PDF
```

No Pandoc conversion is involved.

## Requirements

- SILE 0.15.13 or later
- resilient.sile 4.2.0 or later
- `carve` on `PATH`

Install the published Carve CLI from npm:

```sh
npm install -g @markup-carve/carve@0.2.5
```

The inputter calls `carve ast` for the tree and `carve diagnostics` for include
warnings, so a 0.1 CLI does not work with it. A generated-content opener
(`::: toc`, `::: footnotes` and the rest) is not built here: this target has no
table-of-contents builder to hand it to, so it degrades to a div carrying its
kind.

A thematic break with the class `page-break` (`{.page-break}` on the line above
`***`) is a page break: it typesets as `\eject` and draws no rule.

## Install from this checkout

```sh
luarocks make carve-sile-dev-1.rockspec
```

## Try it

SILE needs the third-party inputter loaded before it performs format detection:

```sh
sile -u inputters.carve examples/smoke.crv
```

This creates `smoke.pdf`. To use a non-default converter executable:

```sh
sile -u 'inputters.carve[converter=/path/to/carve]' book.crv
```

Carve files may also be included from a Resilient master document after the
inputter has been loaded.

## Includes

`{{ path }}` directives in a `.crv` file expand before typesetting. A path
resolves against the file that writes it, and nothing outside the containment
root is read. By default the root is the directory of the file SILE is
processing; `include_root` sets another one, and it must be absolute:

```sh
sile -u 'inputters.carve[include_root=/srv/book]' /srv/book/chapters/one.crv
```

`includes=false` leaves directives literal. Source that SILE does not hand over
as an unchanged file has no directory, so its directives stay literal unless
`include_root` is set.

A directive that does not resolve stays in the output, and SILE prints a warning
naming it with the file path relative to the root and the engine's code
(`include-not-found`, `include-outside-root`, `include-cycle`).

When SILE runs with `--makedeps`, resolved include targets are added to its
dependency file. Missing targets remain warnings because SILE's dependency
writer accepts only files that already exist.

## Documents from others

A document runs no code and reads no files outside its own directory. Without
this, a `.crv` file could run Lua as SILE builds it. By default:

- Raw `sile` and `sile-lua` content prints as code instead of running.
- Code blocks print as code. Fences such as `markdown`, `djot` or `dot` are not
  handed to the SILE package of that name.
- `custom-style=` applies a style of that name, or one of the formatting
  commands `center`, `raggedleft`, `raggedright`, `em`, `strong`, `underline`,
  `strikethrough`, `textsubscript` and `textsuperscript`. Other names print the
  content unstyled, with a warning.
- Images load only from the document's directory and `include_root`, with
  symlinks resolved. `image_root` (absolute) adds one directory. A `.dot` image
  is not drawn, since drawing it starts Graphviz. A refused image prints its
  alt text, with a warning.

For your own documents, `trusted=true` turns all of this off:

```sh
sile -u 'inputters.carve[trusted=true]' book.crv
```

Link targets follow the URL policy of Carve's HTML output, also with
`trusted=true`: a target with a denied scheme, such as `javascript:`, `data:` or
`file:`, becomes empty, with a warning. The link keeps its text.

## Test

```sh
./test/renderer.sh
./test/smoke.sh
```

`test/renderer.sh` asserts on what the renderer puts into the SILE AST. It runs
its assertions inside SILE, so `SU.ast` is the real one, and it parses every
fixture with the `carve` CLI, so the AST under assertion is the engine's own
output. `test/smoke.sh` checks the tree whenever `carve` is installed -
including that the installed engine emits `figure_group` at all - and
additionally typesets `examples/smoke.crv` and `examples/composite-figure.crv`
when SILE is available.

For a reproducible end-to-end run of these using SILE's official container
image:

```sh
./test/container.sh
```

`test/pins.sh` checks the pin script's messages with a stand-in for `curl`. It
runs on the host and needs `python3`.

### Engine pin

The `Dockerfile` pins an exact release of `@markup-carve/carve` from npm.
Renovate tracks this version. To check the pin, run:

```sh
./scripts/check-engine-pin.sh
```

Every pull request and every push to `main` runs `local` mode to validate the
version.
The daily `.github/workflows/pin-drift.yml` workflow runs `drift` mode to
compare it with npm’s `latest` tag. A mismatch exits 3 and files or updates
one tracking issue while keeping the run green. Other failures turn the run
red. No argument runs both checks.

### Upstream source pins

The image also clones resilient.sile, two of its libraries and ten addons at a
40-hex revision each. Those are not version literals a registry can answer for,
so each one carries a ruling in `scripts/upstream-pins.tsv` saying what it
follows and why, and a second check enforces the ruling:

```sh
./scripts/check-upstream-pins.sh
```

Two policies exist. `release-tag` means the revision has to be the newest
semver tag of that repository, which is what resilient.sile and all twelve
libraries and addons use: they are installed with `luarocks make`, so a tagged
release is what upstream treats as consumable, and a commit landing on the
default branch past that tag is not staleness. `default-branch` means the
revision has to be the tip of the default branch; no source uses it today.

The modes split the same way: `local` (every pull request and push to
`main`) checks that every cloned source has a valid row and that the built
resilient.sile rockspec meets the floor at the pinned revision; `drift` (the
daily `pin-drift.yml` run) compares each pin with its upstream target.

The pinned revisions are read from the `Dockerfile` and the targets from the
GitHub API, so the two compared values never share a source. A repository the
`Dockerfile` clones but the policy file does not name is a failure, which keeps
a new source from entering the image unwatched. The check also confirms the
`resilient.sile` rockspec the image builds meets the floor and exists at the
revision actually cloned. When the GitHub API gives no usable answer, the check
fails and says that it could not verify the revision.

## Current scope

The renderer maps the Carve 0.2 tree directly to Resilient's SILE
commands. An unknown node type prints its fallback, or else its content as plain
text, with a warning that names the type; documented fallbacks warn when no
first-class Resilient command exists.

The renderer can only map what the engine emits, so what a construct becomes on
the page is still decided one layer down. A construct the published Carve engine
does not produce as its own node cannot be recovered here.

### Footnotes

A note is typeset once, at its first reference. Every later reference to it is
a superscript link that repeats the note's number. SILE knows that number only
from the run before, as with a table of contents: a document with such a
reference needs a second `sile` run. The first one prints "missing reference" in
its place and asks for the rerun.

A note in the text of a link is typeset directly after the link, as in the HTML
output.

A reference in an included file reads that file's own definitions first, then
those of the file that includes it.

### Cross-references and snippets

`</#id>` shows the text of the heading it points at, or the label and number
of a captioned block, such as `Table 2`. Inside a snippet it does the same,
except that a target inside a footnote prints as its source. Snippet copies drop
the ids inside the snippet, which would otherwise repeat with every use.

The text that snippet copies add to a document is limited to 1,000,000 bytes or
eight times the source, whichever is more, and so is the text of
cross-references. Beyond that a snippet use prints as its source and a
cross-reference shows its id.

### Composite figures render as one numbered unit

A bare `::: figure` container is one figure of ordered panels under a single
caption. The engine hands it over as a `figure_group` node: the panels are the
captioned children (an image paragraph, a table, a code block) in source
order, any other child is stray group content kept in place, and the caption
after the closing fence belongs to the whole group.

Input, `examples/composite-figure.crv` in short:

````
{#fig-mixed .columns-2}
::: figure
|= Kind |= N |
| a | 1 |
^ (a) A table panel

```js
const x = 1
```
^ (b) A listing panel
:::
^ Figure #: Two panels, one figure
````

The renderer maps the group to one `markdown:internal:captioned-figure`.
Resilient numbers every captioned figure and table it typesets, so left alone
a two-panel group would consume three numbers and file three list entries; the
panels therefore carry `unnumbered` and `notoc`, two classes Resilient's
captioned commands already read. What comes out:

- the group is the numbered element - its caption, which the engine already
  resolved to `Figure 1: Two panels, one figure`, closes the figure, and the
  list of figures gains exactly one entry per group;
- each panel keeps its own caption, unnumbered and out of the lists, through
  `markdown:internal:captioned-figure` for figure panels and
  `markdown:internal:captioned-table` for table panels;
- stray group content typesets in place between the panels - a layout hint
  decides arrangement, never content;
- a captioned figure nested deeper than a direct child (inside a `::: note`,
  say) is not a panel and keeps its own number, which is the engine's rule
  too.

### What a composite figure is still not

Two halves of the paged-output contract sit below this repository, in
Resilient:

- **Not a float.** Resilient's captioned elements are not floats - its book
  class says so of itself - so the group typesets in the text flow where it
  was written and a page break may still fall inside it. That is the
  contract's degradation floor: a vertical stack of panels with their captions
  in source order, group caption last.
- **Not columns.** No layer below acts on a `columns-N` class, so panels stack
  vertically whatever the hint says. The class survives on the emitted
  options, where a future Resilient float or column mechanism would find it.

One caveat is shared with every captioned element here rather than specific to
groups: Resilient prefixes captions with its own `Figure N.` label from its
own counter, while Carve resolves the `#` placeholder from its figure
sequence. The two counters agree only in a document where every caption
carries a placeholder, and deduplicating the label is a decision about which
layer owns figure numbers, deliberately not taken in a composite-figure
change.
