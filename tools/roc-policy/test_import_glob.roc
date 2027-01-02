app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
}

import src/ImportGlob

main! = |_| Ok({})

expect ImportGlob.validate("../**").is_ok()
expect ImportGlob.validate("**/../**").is_ok()
expect ImportGlob.validate("/**/*").is_ok()
expect ImportGlob.validate("**/*").is_ok()
expect ImportGlob.validate("./data/*.bin").is_ok()

expect ImportGlob.validate("").is_err()
expect ImportGlob.validate("a\\b").is_err()
expect ImportGlob.validate("a/[b]").is_err()
expect ImportGlob.validate("a/{b,c}").is_err()
expect ImportGlob.validate("a!b").is_err()
expect ImportGlob.validate("a/**b").is_err()
expect ImportGlob.validate("a//b").is_err()
expect ImportGlob.validate("a/").is_err()

expect ImportGlob.matches("../**", "../foo")
expect ImportGlob.matches("../**", "../dir/foo.bin")
expect !ImportGlob.matches("../**", "dir/foo.bin")

expect ImportGlob.matches("**/../**", "../foo.bin")
expect ImportGlob.matches("**/../**", "sub/../foo.bin")
expect !ImportGlob.matches("**/../**", "sub/foo.bin")

expect ImportGlob.matches("**/*", "data.bin")
expect ImportGlob.matches("**/*", "dir/data.bin")
expect ImportGlob.matches("**/*", "../data.bin")
expect ImportGlob.matches("/*", "/etc")
expect !ImportGlob.matches("/*", "etc")
expect ImportGlob.matches("/**", "/a/b/c")
expect !ImportGlob.matches("/**", "a/b/c")
expect ImportGlob.matches("assets/*.bin", "assets/é.bin")
expect ImportGlob.matches("assets/?.bin", "assets/é.bin")
expect !ImportGlob.matches("assets/?.bin", "assets/ab.bin")
