app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.11.0/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
}
import src/HostPath
import src/Options
import src/TestAccounting
main! = |_| Ok({})

expected = TestAccounting.inventory("A.roc", "expect True".to_utf8()) ?? { path: "", source: "", tests: [] }

locations = "PASS: /root/A.roc:1\nAll (1) tests passed in 1 ms."
expect TestAccounting.inventory("A.roc", "expect True".to_utf8()).is_ok()
expect TestAccounting.inventory("A.roc", "A := [].{\nexpect True\n}".to_utf8()).map_ok(|file| file.tests.len()) == Ok(1)
expect TestAccounting.inventory("A.roc", "f = |_| {\nexpect True\n1\n}".to_utf8()).map_ok(|file| file.tests.len()) == Ok(0)
expect TestAccounting.inventory("A.roc", "expect".to_utf8()).is_err()
expect TestAccounting.inventory("A.roc", "# expect False\ntext = \"expect False\"\nexpect True".to_utf8()).map_ok(|file| file.tests.len()) == Ok(1)
expect TestAccounting.inventory("A.roc", "expect {\nexpect True\nTrue\n}".to_utf8()).map_ok(|file| file.tests.len()) == Ok(1)
expect TestAccounting.inventory("A.roc", "expect { expect True\n True }".to_utf8()).is_err()
expect TestAccounting.inventory("A.roc", "A := [].{ expect True\n expect True }".to_utf8()).is_ok()
expect TestAccounting.inventory("A.roc", "# café\nexpect True".to_utf8()).map_ok(|file| file.tests.map(|test| (test.start, test.end))) == Ok([(8, 19)])
expect TestAccounting.summary_count("All (24) tests passed in 292.1 ms.\n") == Ok(24)
expect TestAccounting.summary_count("All (1) tests passed in 1 s.") == Ok(1)
expect TestAccounting.summary_count("All (3) tests passed in 1 ms. (cached)") == Ok(3)
expect TestAccounting.summary_count("All (18446744073709551615) tests passed in 1 ms.") == Ok(18446744073709551615)
expect ["", "All (1) tests passed in 1 ms.\nAll (1) tests passed in 1 ms.", "All (1) tests passed in nope ms.", "All (-1) tests passed in 1 ms.", "All (18446744073709551616) tests passed in 1 ms.", "All (1) tests passed in 1 ms.\n1 failed", "\u(001b)[32mAll (1) tests passed in 1 ms.", "All (1) tests passed in 1.2.3 ms.", "All (1) tests passed in 1 ms. extra"].all(|text| TestAccounting.summary_count(text).is_err())
expect TestAccounting.verify_locations(expected, "/root/A.roc", locations) == Ok([])
expect TestAccounting.verify_locations(expected, "/root/A.roc", "${locations} (cached)") == Ok([])
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: /root/B.roc:1\nPASS: /root/A.roc:1\nAll (2) tests passed in 1 ms.") == Ok([])
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: /root/A.roc:1\nPASS: /root/A.roc:1\nAll (2) tests passed in 1 ms.").map_ok(List.len) == Ok(1)
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: /root/B.roc:1\nAll (1) tests passed in 1 ms.").map_ok(List.len) == Ok(1)
expect TestAccounting.verify_locations(expected, "/root/A.roc", "All (0) tests passed in 1 ms.").map_ok(List.len) == Ok(1)
expect TestAccounting.verify_locations(expected, "/root/A.roc", "All (1) tests passed in 1 ms.").is_err()
expect TestAccounting.verify_locations(expected, "A.roc", locations).is_err()
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: /root/A.roc:nope\nAll (1) tests passed in 1 ms.").is_err()
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: /root/A.roc:0\nAll (1) tests passed in 1 ms.").is_err()
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: A.roc:1\nAll (1) tests passed in 1 ms.") == Ok([])
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: :1\nAll (1) tests passed in 1 ms.").is_err()
expect TestAccounting.verify_locations(expected, "/root/A.roc", "PASS: /root/A.roc:1").is_err()
expect TestAccounting.verify_locations({ ..expected, tests: [] }, "/root/A.roc", locations).is_err()
expect TestAccounting.verify_locations(expected, "/root/colon:A.roc", "PASS: /root/colon:A.roc:1\nAll (1) tests passed in 1 ms.") == Ok([])
expect TestAccounting.verify_locations(expected, "/root/errors.roc", "PASS: /root/errors.roc:1\nAll (1) tests passed in 1 ms.") == Ok([])
expect {
	inv = TestAccounting.inventory("A.roc", "helper = |_| {\nexpect True\nTrue\n}\nexpect helper({})".to_utf8())?
	TestAccounting.verify_locations(inv, "/root/A.roc", "PASS: /root/A.roc:2\nPASS: /root/A.roc:5\nPASS: /root/B.roc:1\nAll (3) tests passed in 1 ms. (cached)") == Ok([])
}
expect {
	inv = TestAccounting.inventory("A.roc", "# café\r\nexpect True".to_utf8())?
	TestAccounting.verify_locations(inv, "/root/A.roc", "PASS: /root/A.roc:2\nAll (1) tests passed in 1 ms.") == Ok([])
}

# HostPath normalization, Windows drive/verbatim paths, and CRLF compiler output
expect HostPath.portable("/tmp/work") == "/tmp/work"
expect HostPath.portable("\\\\?\\C:\\Users\\runner\\work") == "C:/Users/runner/work"
expect HostPath.portable("\\\\?\\UNC\\server\\share\\work") == "//server/share/work"
expect HostPath.portable("C:\\Users\\runner\\work") == "C:/Users/runner/work"
expect HostPath.unverbatim("\\\\?\\C:\\Users\\runner\\roc.exe") == "C:\\Users\\runner\\roc.exe"
expect HostPath.unverbatim("\\\\?\\UNC\\server\\share\\roc.exe") == "\\\\server\\share\\roc.exe"
expect HostPath.unverbatim("/usr/bin/roc") == "/usr/bin/roc"
expect HostPath.to_native("C:/Users/runner/A.roc") == "C:\\Users\\runner\\A.roc"
expect HostPath.to_native("//server/share/A.roc") == "\\\\server\\share\\A.roc"
expect HostPath.to_native("/root/A.roc") == "/root/A.roc"
expect ["/usr/bin/roc", "C:/roc/roc.exe", "C:\\roc\\roc.exe", "\\\\server\\share\\roc.exe"].all(HostPath.is_absolute)
expect ["", "roc", "./roc", "C:roc.exe", "examples/A.roc", "\\\\"].all(|p| !HostPath.is_absolute(p))
expect HostPath.child_name("/tmp/work", "/tmp/work/examples") == Ok("examples")
expect HostPath.child_name("/", "/tmp") == Ok("tmp")
expect HostPath.child_name("C:/Users/work", "C:/Users/work\\examples") == Ok("examples")
expect HostPath.child_name("C:/Users/work", "\\\\?\\C:\\Users\\work\\examples") == Ok("examples")
expect HostPath.child_name("C:/", "C:\\examples") == Ok("examples")
expect HostPath.child_name("/tmp/work", "/other/examples").is_err()
expect HostPath.child_name("/tmp/work", "/tmp/work/a\\b").is_err()
expect HostPath.matches_child("/tmp/work", "examples/main.roc", "/tmp/work/examples/main.roc")
expect HostPath.matches_child("C:/Users/work", "examples/main.roc", "\\\\?\\C:\\Users\\work\\examples\\main.roc")
expect HostPath.matches_child("C:/", "examples/main.roc", "\\\\?\\C:\\examples\\main.roc")
expect !HostPath.matches_child("C:/Users/work", "examples/cycle", "\\\\?\\C:\\Users\\work\\examples")
expect Options.parse(["run-tests", "--compiler", "C:\\tools\\roc.exe"]).is_ok()
expect Options.parse(["run-tests", "--compiler", "C:/tools/roc.exe"]).is_ok()
expect Options.parse(["run-tests", "--compiler", "C:roc.exe"]).is_err()
expect TestAccounting.verify_locations(expected, "C:\\root\\A.roc", "PASS: C:\\root\\A.roc:1\r\nAll (1) tests passed in 1 ms.\r\n") == Ok([])
expect TestAccounting.verify_locations(expected, "C:/root/A.roc", "PASS: \\\\?\\C:\\root\\A.roc:1\r\nAll (1) tests passed in 1 ms. (cached)\r\n") == Ok([])
expect TestAccounting.verify_locations(expected, "C:\\root\\A.roc", "PASS: c:/root/A.roc:1\nAll (1) tests passed in 1 ms.") == Ok([])
expect {
	inv = TestAccounting.inventory("examples/A.roc", "expect True".to_utf8())?
	TestAccounting.verify_locations(inv, "C:\\root\\examples\\A.roc", "PASS: examples\\A.roc:1\r\nAll (1) tests passed in 1 ms.\r\n") == Ok([])
}
expect TestAccounting.verify_locations(expected, "C:A.roc", "PASS: C:A.roc:1\nAll (1) tests passed in 1 ms.").is_err()
expect TestAccounting.summary_count("All (1) tests passed in 1 ms.\r\n1 failed\r\n").is_err()
