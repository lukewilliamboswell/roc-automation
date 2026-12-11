app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	font: "https://github.com/lukewilliamboswell/roc-font/releases/download/0.2.2/ANMZU7M32nj7s2pKZnbjHpzsJjJSMFNoYMdEFa6KYo8Z.tar.zst",
	mermaid: "https://github.com/lukewilliamboswell/roc-graph-layout/releases/download/0.4.0/mermaid-GGurUnvtW1WKWrLQd3LxYtugyMJqxktj8tqewZdByAzf.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/7.0.0/AQYo9jyEyvvZDqbburZzjF2v1H2Ei1PSsipXYeQypWyh.tar.zst",
	pdf: "https://github.com/lukewilliamboswell/roc-pdf/releases/download/0.4.0/4birRt4WMdgUvECy9sThGynNBvXbPFxRuEh3toQebwyP.tar.zst",
}
import cli.OsStr
import DiagramAdapter
import DiagramSvg
import VectorDrawing

main! : List(OsStr) => Try({}, _)
main! = |_args| Ok({})

## Both serializers consume the same opaque admitted picture without another parser pass.
expect {
	admitted = DiagramAdapter.admit({ source: "flowchart LR\nA --> B\n", path: "docs/index.adoc", ordinal: 1, cache: DiagramAdapter.empty_cache })?
	picture = DiagramAdapter.picture(admitted.diagram)
	svg = Str.from_utf8(DiagramSvg.document(picture))?
	actual =
		\\PDF commands: ${Str.inspect(VectorDrawing.drawing(picture).command_count() > 0)}
		\\SVG font notice: ${Str.inspect(svg.contains("<metadata id=\"roc-docs-font-license\">"))}
		\\SVG font data: ${Str.inspect(svg.contains("data:font/ttf;base64,"))}
	expected =
		\\PDF commands: True
		\\SVG font notice: True
		\\SVG font data: True
	actual == expected
}
