# A consumer that pins a supplier's release file by its published SHA-256, so
# the supplier's SBOM beside that file can be imported bound to it, and that
# fetches a fixed compiler whose publisher ships no SBOM.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.16.0/AaHvGQD7YiPWwCoFP2yodtMvyXCX7paXPngb6gCFCtG3.tar.zst" }

import pf.Recipes

config = [
	Name("sbom-chain-example"),
	Systems(["x86_64-linux", "aarch64-linux", "aarch64-darwin"]),
	SourceFile("blueprint-core", "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.16.0/roc-blueprint-core-NJWktqwG9Pgw7veFQxdwLfTSNdikCuE3DMVCLKGtjH1.tar.zst", "12da157a7ffce34f69388fcffa231a38b53afd5206c0a50fdddec01598ed62c4"),
	Environment("fixed-tools", [Programs([Fetch("roc-stable", Recipes.roc_release("0.1.0"))])]),
	Environment("package", [Expect(["roc"])]),
	Task("check-package", [Use("package"), Run(["roc", "check", "package/main.roc"])]),
	Task("build-app", [Use("fixed-tools"), Run(["roc-stable", "build", "app/main.roc", "--output=dist/hello"])]),
]
