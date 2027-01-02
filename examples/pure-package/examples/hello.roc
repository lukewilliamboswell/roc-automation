app [main!] {
	example: "../package/main.roc",
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import pf.Stdout
import example.Greeting

# Print the package's greeting.
#
#     roc examples/hello.roc
main! : List(_) => Try({}, _)
main! = |_args| {
	Stdout.line!(Greeting.greeting)?
	Ok({})
}
