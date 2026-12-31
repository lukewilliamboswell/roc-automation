app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/7.0.0/AQYo9jyEyvvZDqbburZzjF2v1H2Ei1PSsipXYeQypWyh.tar.zst",
}

import src/EmbeddedProfiles
import src/ConstantData
import src/PolicyPlan
import src/Sha256

main! = |_| Ok({})

expect EmbeddedProfiles.list == [
	{ name: "roc-package", version: 1, description: "Public documentation for package sources and spelling for Roc and prose files" },
	{ name: "roc-package", version: 2, description: "Public docs, spelling, debug/placeholder/tautology/discarded-effect errors, and hygiene warnings for Roc packages" },
]
expect EmbeddedProfiles.get("roc-package", 0).is_err()
expect EmbeddedProfiles.get("roc-package", 3).is_err()
expect EmbeddedProfiles.get("unknown", 1).is_err()
expect EmbeddedProfiles.get("Roc-Package", 1).is_err()
expect {
	source = EmbeddedProfiles.get("roc-package", 1)?
	value = ConstantData.evaluate(source, "profile")?
	match ConstantData.unwrap(value).kind {
		Record(_) => True
		_ => False
	}
}
expect {
	source = EmbeddedProfiles.get("roc-package", 2)?
	plan = PolicyPlan.decode("config = { schema_version: 2, roots: [\"package\"], profiles: [{ name: \"base\", builtin: \"roc-package\", version: 2 }] }", "config")?
	descriptor = plan.profiles.first()?
	finalized = PolicyPlan.finalize(plan, [{ profile: descriptor, source }])?
	finalized.rules.len() == 12
}
# Immutable profile identity includes exact embedded bytes. Compute independently
# using Python hashlib when deliberately adding a new version.
expect Sha256.hex(EmbeddedProfiles.get("roc-package", 1)?.to_utf8()) == "8e3a8ce65a914c0f882b1000d0dcaae8a645dac0242fc3432a4b3a86229308b3"
expect Sha256.hex(EmbeddedProfiles.get("roc-package", 2)?.to_utf8()) == "793f1a8dc1f36fb3c348b4fe128ddb00640c51fea4e74bf93b5e2a90713db359"
