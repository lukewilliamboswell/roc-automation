app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	font: "https://github.com/lukewilliamboswell/roc-font/releases/download/0.2.2/ANMZU7M32nj7s2pKZnbjHpzsJjJSMFNoYMdEFa6KYo8Z.tar.zst",
	mermaid: "https://github.com/lukewilliamboswell/roc-graph-layout/releases/download/0.4.0/mermaid-GGurUnvtW1WKWrLQd3LxYtugyMJqxktj8tqewZdByAzf.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/7.0.0/AQYo9jyEyvvZDqbburZzjF2v1H2Ei1PSsipXYeQypWyh.tar.zst",
	pdf: "https://github.com/lukewilliamboswell/roc-pdf/releases/download/0.4.0/4birRt4WMdgUvECy9sThGynNBvXbPFxRuEh3toQebwyP.tar.zst",
}
import Preparation
import "tests/fixtures/heading-ids/index.adoc" as heading_source : Str
import "tests/fixtures/heading-ids/chapter.adoc" as heading_chapter : Str
import "tests/fixtures/heading-ids/expected.ids" as heading_expected : Str
import "tests/fixtures/heading-attributes/index.adoc" as attribute_source : Str
import "tests/fixtures/heading-attributes/chapter.adoc" as attribute_chapter : Str
import "tests/fixtures/heading-attributes/expected.ids" as attribute_expected : Str
main! = |_| Ok({})

options = { entrypoint: "index.adoc", version: "3", pdf_filename: "manual.pdf", site_url: "" }
expect Preparation.prepare([{ path: "index.adoc", source: "= Manual\n\nHello.\n" }], options).is_ok()

source = |s| [{ path: "index.adoc", source: s }]

manual = |s| Preparation.prepare(source(s), options).map_ok(|r| r.manual)
expect manual("= Manual\n\nHello *bold* and `code`.\n") == Ok("# Manual {#manual}\n\nHello **bold** and `code`.\n\n")
expect manual("= Manual\n\n[source,roc]\n----\n  x = 1  \n----\n").map_ok(|s| s.contains("```roc\n  x = 1  \n```")) == Ok(True)
expect manual("= Manual\n\nifdef::backend-html5[]\nOnly HTML.\nendif::[]\n").map_ok(|s| !s.contains("Only HTML")) == Ok(True)
expect Preparation.prepare(source("= Manual\n\nifdef::backend-html5[]\nOnly HTML.\nendif::[]\n"), options).map_ok(|r| r.pages.any(|p| p.source.contains("Only HTML"))) == Ok(True)
expect Preparation.prepare([{ path: "index.adoc", source: "= Manual\n\ninclude::part.adoc[leveloffset=+1]\n" }, { path: "part.adoc", source: "[#chosen]\n= Child\n\nText.\n" }], options).map_ok(|r| r.manual.contains("## Child {#chosen}")) == Ok(True)
expect Preparation.prepare(source("= Manual\n\ninclude::missing.adoc[]\n"), options).is_err()
expect Preparation.prepare(source("= Manual\n\ninclude::index.adoc[]\n"), options).is_err()
expect Preparation.prepare([{ path: "../bad.adoc", source: "= Bad" }], options).is_err()
expect manual("= Manual\n\n[#one]\n== First\n\n[#one]\n== Second\n").is_err()

## Mermaid source is admitted during ordinary AsciiDoc preparation.
expect manual("= Manual\n\n[mermaid]\n....\nflowchart LR\n A --> B\n....\n").is_ok()
expect manual("= Manual\n\n[cols=\"1,2\",options=\"header\"]\n|===\n| A | B\n| x | y\n|===\n").map_ok(|s| s.contains("| A | B |\n| --- | --- |\n| x | y |")) == Ok(True)
expect manual("= Manual\n\nTerm:: Definition\n").map_ok(|s| s.contains("- **Term**: Definition")) == Ok(True)
expect manual("= Manual\n\n* One\n* Two\n").map_ok(|s| s.contains("- One\n- Two")) == Ok(True)
expect manual("= Manual\n\n[quote]\n____\nText.\n____\n").map_ok(|s| s.contains("Text.")) == Ok(True)
expect manual("= Manual\n\n<<missing>>\n").is_err()
expect manual("= Manual\n\n== Child\n\n<<child>>\n").map_ok(|s| s.contains("[Child](#child)")) == Ok(True)
expect Preparation.prepare([{ path: "index.md", source: "# Native\n\nExact.\n" }], { ..options, entrypoint: "index.md" }).map_ok(|r| r.manual) == Ok("# Native\n\nExact.\n")
expect manual("= Manual\n\n[pass]\n++++\n<script>bad()</script>\n++++\n").is_err()

expect manual("= Manual\n\n`*` matches and `**/*.roc` includes files.\n").map_ok(|s| s.contains("`*` matches and `**/*.roc` includes files.")) == Ok(True)
expect Preparation.prepare([{ path: "index.adoc", source: "= Manual\n\ninclude::part.adoc[leveloffset=+1]\n" }, { path: "part.adoc", source: "[#chosen]\n= Child\n\nText.\n" }], options).map_ok(|r| r.pages.find_first(|p| p.route == "part.html").map_ok(|p| p.source.contains("# Child {#chosen}"))) == Ok(Ok(True))
expect Preparation.prepare([{ path: "index.md", source: "# Native\n\n![Pixel](images/a.png)\n" }], { ..options, entrypoint: "index.md" }).map_ok(|r| r.images) == Ok(["images/a.png"])
expect manual("= Manual\n\n[cols=\"1,2\"]\n|===\n| A | B\n|===\n").is_err()

expect manual("= Manual\r\n").is_err()
expect manual("= Manual\n\n[source,roc]\n----\nx = 1 \n----\n\n[source,roc]\n----\nx = 1  \n----\n").is_err()
expect manual("= Manual\n\n[source,asciidoc]\n------\n[source,roc]\n----\n  code = 1\n----\n------\n").map_ok(|s| s.contains("```asciidoc\n[source,roc]\n----\n  code = 1\n----\n```")) == Ok(True)

# Public AsciiDoc AST does not carry source paths: ambiguous included titles
# must reject rather than silently route links using the previous chapter.
expect Preparation.prepare(
	[
		{ path: "index.adoc", source: "= Manual\n\ninclude::a.adoc[leveloffset=+1]\n\ninclude::b.adoc[leveloffset=+1]\n" },
		{ path: "a.adoc", source: "= Shared title\n\nFirst.\n" },
		{ path: "b.adoc", source: "= Shared title\n\nSecond.\n" },
	],
	options,
).is_err()

expect manual("= Manual\n\n[cols=\"1,2\",options=\"header\"]\n|===\n| A | B\n| long\ncontinued | value\n|===\n").map_ok(|s| s.contains("| long continued | value |")) == Ok(True)
expect Preparation.prepare(source("= Manual\n\nlink:api/index.html[API]\n"), { ..options, site_url: "https://example.com/project/" }).map_ok(|r| r.manual.contains("https://example.com/project/api/index.html")) == Ok(True)

expect manual("= Manual\n\n[cols=\",,\",options=\"header\"]\n|===\n| A | B | C\n| x | y | z\n|===\n").map_ok(|s| s.contains("| A | B | C |")) == Ok(True)

expect manual("= Manual\n\nLiteral `+{docs-version}+`; expanded `{docs-version}`.\n").map_ok(|s| s.contains("Literal `{docs-version}`; expanded `3`.")) == Ok(True)

diagram_body = "flowchart LR\n  First --> Last\n"

diagram_prepared = Preparation.prepare(source("= Manual\n\n.A [useful] diagram\n[mermaid]\n....\n${diagram_body}....\n"), options)

diagram_text = diagram_prepared.map_ok(|r| r.manual)

## Figure captions escape punctuation while retaining the source-addressed image.
expect diagram_text.map_ok(|s| s.contains("![A \\[useful\\] diagram](images/diagram-${Crypto.SHA256.hash(diagram_body.to_utf8()).to_hex()}.svg)")) == Ok(True)

## Website preparation retains the same caption and diagram identity.
expect diagram_prepared.map_ok(|r| r.pages.any(|p| p.source.contains("![A \\[useful\\] diagram](images/diagram-${Crypto.SHA256.hash(diagram_body.to_utf8()).to_hex()}.svg)"))) == Ok(True)

## Markdown preparation counts UTF-8 bytes including the manual copy.
expect match Preparation.prepare([{ path: "index.md", source: "# é\n" }], { ..options, entrypoint: "index.md" }) {
	Ok(prepared) => Preparation.bounded(prepared, 9).is_err() and Preparation.bounded(prepared, 10).is_ok()
	Err(_) => False
}

## AsciiDoc counts its separate HTML presentation within the same budget.
expect match Preparation.prepare(source("= Manual\n"), options) {
	Ok(prepared) => Preparation.bounded(prepared, prepared.manual.to_utf8().len() * 2).is_err()
	Err(_) => False
}

## Independent expected IDs preserve published native punctuation and chapter routes.
expect Preparation.prepare([{ path: "index.adoc", source: heading_source }, { path: "chapter.adoc", source: heading_chapter }], options).map_ok(|r| Str.join_with(r.manual.split_on("\n").keep_if(|line| line.starts_with("#")).map(|line| (line.split_on("{#").get(1) ?? "").drop_suffix("}")), "\n").concat("\n")) == Ok(heading_expected)

## Authored bindings use full-string separators, including empty values.
expect Preparation.prepare([{ path: "index.adoc", source: attribute_source }, { path: "chapter.adoc", source: attribute_chapter }], options).map_ok(|r| Str.join_with(r.manual.split_on("\n").keep_if(|line| line.starts_with("#")).map(|line| (line.split_on("{#").get(1) ?? "").drop_suffix("}")), "\n").concat("\n")) == Ok(attribute_expected)
expect manual("= Title only\n:idprefix: x\n:idseparator: __\n").map_ok(|s| s.contains("{#xtitle__only}")) == Ok(True)
expect Preparation.prepare([{ path: "index.adoc", source: "= Parent title\n:idprefix: _\n:idseparator: _\n\ninclude::child.adoc[leveloffset=+1]\n" }, { path: "child.adoc", source: "= Child title\n:idprefix: c\n:idseparator: __\n\n== Hello world\n" }], options).map_ok(|r| r.manual.contains("# Parent title {#_parent_title}") and r.manual.contains("## Child title {#_child_title}") and r.manual.contains("### Hello world {#chello__world}")) == Ok(True)

## Match the parser's terminal-line normalization without changing raw bytes.
expect manual("= Manual\n\n[source,roc]\n----\nx = 1\n\n----\n").map_ok(|s| s.contains("```roc\nx = 1\n\n```")) == Ok(True)
expect manual("= Manual\n\n[source,roc]\n----\nx = 1\n \t\n----\n").map_ok(|s| s.contains("```roc\nx = 1\n \t\n```")) == Ok(True)
expect manual("= Manual\n\n[source,roc]\n----\nx = 1\n----\n\n[source,roc]\n----\nx = 1\n\n----\n").is_err()
expect manual("= Manual\n\n[source,roc]\n----\nx = 1\n\n----\n\n[source,roc]\n----\nx = 1\n\n----\n").is_ok()
expect manual("= Manual\n\n[source,roc]\n----\nx = 1\n\ny = 2\n\n----\n").map_ok(|s| s.contains("x = 1\n\ny = 2\n\n")) == Ok(True)

## Heading text is an inline context even when it resembles a Markdown list.
expect Preparation.prepare(source("= Manual\n\n== 1. Decide what you support\n\nText.\n"), options).map_ok(
	|r| r.pages.any(
		|page| match page.html {
			Prepared(html) => html.body.contains("1. Decide what you support") and !html.body.contains("<ol>")
			MarkdownSource => False
		},
	),
) == Ok(True)

expect Preparation.prepare(source("= Manual\n\n[source,roc]\n----\nx = 1\n\n----\n"), options).map_ok(
	|r| r.pages.any(
		|page| match page.html {
			Prepared(html) => html.body.contains("\n\n</code>")
			MarkdownSource => False
		},
	),
) == Ok(True)
