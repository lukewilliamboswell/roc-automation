app [main!] {
	example: "../../package/main.roc",
	names: "../../data/package/main.roc",
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import pf.Stdout
import example.Greeting
import names.Names
import Format

# A directory example: an application with a sibling module beside it, which
# depends on both packages this repository releases.
#
#     cd examples/greet && roc main.roc
main! : List(_) => Try({}, _)
main! = |_args| {
	for name in Names.everyone {
		Stdout.line!(Format.line({ greeting: Greeting.greeting, name }))?
	}
	Ok({})
}
