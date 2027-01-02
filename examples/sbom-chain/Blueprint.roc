# A consumer that pins a supplier's release file by its published SHA-256, so
# the supplier's SBOM beside that file can be imported bound to it, and that
# fetches a fixed compiler whose publisher ships no SBOM.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/65W3jUctLRNGLqDkPbreLaCeKnngToAmsStFzRngzbYv.tar.zst" }

import pf.Recipes

config = [
	Name("sbom-chain-example"),
	Systems(["x86_64-linux", "aarch64-linux", "aarch64-darwin"]),
	SourceFile("blueprint-core", "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/roc-blueprint-core-8tJqAEoYCePvYq6XnK4wXQAwoBKvFUkbVfx9no6KxTLQ.tar.zst", "f9117cccb02154c0aa754636fc54055fa17aa5e40d97671d5469dd7804736e8c"),
	Environment("fixed-tools", [Programs([Fetch("roc-stable", Recipes.roc_release("0.1.0"))])]),
	Environment("package", [Expect(["roc"])]),
	Task("check-package", [Use("package"), Run(["roc", "check", "package/main.roc"])]),
	Task("build-app", [Use("fixed-tools"), Run(["roc-stable", "build", "app/main.roc", "--output=dist/hello"])]),
]
