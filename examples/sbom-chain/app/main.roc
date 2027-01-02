app [main!] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import cli.Stdout

## A native executable; its SBOM is bound per target.
main! : List(_) => Try({}, _)
main! = |_args| Stdout.line!("Hello from a native binary with an SBOM")
