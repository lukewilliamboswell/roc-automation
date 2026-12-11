import GitHub
import ReleasePackage

## A release with several prebuilt profiles has one canonical source platform
## for examples and API docs. Each other entrypoint supplies its own archive
## root and participates only in release artifacts and notes.
PlatformProfiles := [].{
	Profile : { source : Str, archive : Str, prefix : Str }
	Plan : { primary : Profile, additional : List(Profile) }
	PublishedRelease : { tag_name : Str, draft : Bool, published_at : Str, assets : List({ name : Str, url : Str }) }

	parse : Str -> Try(Plan, Str)
	parse = |text| {
		manifest : { schema_version : U64, profiles : List(Profile) }
		manifest = Json.parse(text).map_err(|_| "invalid platform profile manifest")?
		if manifest.schema_version != 1 {
			return Err("unsupported platform profile manifest schema")
		}
		entries = manifest.profiles
		for profile in entries {
			name = profile.source.drop_prefix("platform/").drop_suffix(".roc")
			if !profile.source.starts_with("platform/") or !profile.source.ends_with(".roc") or !ReleasePackage.valid_name(name) {
				return Err("invalid platform profile source ${profile.source}; expected a .roc file directly under platform/")
			}
			if !ReleasePackage.valid_name(profile.prefix) {
				return Err("invalid platform profile asset prefix ${profile.prefix}")
			}
			if profile.archive.is_empty() {
				return Err("platform profile ${profile.prefix} has no archive path")
			}
		}
		if !unique(entries.map(|profile| profile.source)) {
			return Err("platform profile sources must be distinct")
		}
		if !unique(entries.map(|profile| profile.prefix)) {
			return Err("platform profile asset prefixes must be distinct")
		}
		primary = entries.find_first(|profile| profile.source == ReleasePackage.platform_root).map_err(|_| "the platform profile manifest must include platform/main.roc")?
		Ok({ primary, additional: entries.keep_if(|profile| profile.source != primary.source) })
	}

	profiles : Plan -> List(Profile)
	profiles = |plan| plan.additional.prepend(plan.primary)

	## The release name is already on the prebuilt file.
	has_asset_name : Str, Str -> Bool
	has_asset_name = |name, file| {
		prefix = "${name}-"
		ReleasePackage.valid_bundle_file(file) and file.starts_with(prefix) and ReleasePackage.valid_bundle_file(file.drop_prefix(prefix))
	}

	## A GitHub repository may publish prerequisites under separately named
	## tags. Only numeric platform releases supply the previous Roc API.
	latest_release : List(PublishedRelease) -> Try(PublishedRelease, [NoRelease])
	latest_release = |releases| {
		published = releases.keep_if(|release| !release.draft and release.published_at != "" and ReleasePackage.publishable_version(release.tag_name))
		ordered = published.sort_with(|a, b| if (a.published_at == b.published_at) Same else if (GitHub.sort([a.published_at, b.published_at]) == [b.published_at, a.published_at]) Before else After)
		ordered.first().map_err(|_| NoRelease)
	}

	previous_url : Str, PublishedRelease -> Try(Str, Str)
	previous_url = |prefix, release|
		match release.assets.keep_if(|asset| has_asset_name(prefix, asset.name)) {
			[asset] => require_url(asset.url)
			[] => Err("release ${release.tag_name} has no ${prefix}- platform bundle")
			_ => Err("release ${release.tag_name} has several ${prefix}- platform bundles")
		}

	require_url : Str -> Try(Str, Str)
	require_url = |supplied| {
		url = supplied.trim()
		scheme = "https://"
		host = url.drop_prefix(scheme).split_on("/").first() ?? ""
		if url.starts_with(scheme) and host != "" and url.drop_prefix(scheme).contains("/") and url.ends_with(".tar.zst") and url.to_utf8().all(|byte| byte > 32 and byte != 127) {
			Ok(url)
		} else {
			Err("previous bundle URL must be a single HTTPS .tar.zst URL")
		}
	}

	## Only the selected source header becomes main.roc. All declared headers
	## are removed from the common set, and every other tracked .roc member
	## is required. Non-Roc members still belong to the platform producer.
	expected_members : Plan, List(Str) -> List(Str)
	expected_members = |plan, tracked| {
		roots = profiles(plan).map(|profile| profile.source)
		shared = tracked.keep_if(|path| path.starts_with("platform/") and path.ends_with(".roc") and !roots.contains(path))
		GitHub.sort(shared.map(|path| path.drop_prefix("platform/")).prepend("main.roc"))
	}

	## Return the root's exact spelling for tar's stdout extraction. Require
	## distinct, portable member names and the declared Roc inventory.
	root_member : { expected : List(Str), members : List(Str) } -> Try(Str, Str)
	root_member = |{ expected, members }| {
		normalized = members.map(|member| member.drop_prefix("./").drop_suffix("/"))
		for name in normalized {
			if !ReleasePackage.valid_examples_entry("bundle", "bundle/${name}") {
				return Err("unexpected archive member ${Str.inspect(name)}")
			}
		}
		if !unique(normalized) {
			return Err("duplicate platform archive members")
		}
		roc = GitHub.sort(members.keep_if(|member| member.ends_with(".roc")).map(|member| member.drop_prefix("./")))
		if roc != expected {
			missing = expected.keep_if(|name| !roc.contains(name))
			unexpected = roc.keep_if(|name| !expected.contains(name))
			return Err("platform module inventory differs: missing ${Str.inspect(missing)}, unexpected ${Str.inspect(unexpected)}")
		}
		members.find_first(|member| member.drop_prefix("./") == "main.roc").map_err(|_| "the archive holds no main.roc")
	}
}

unique : List(Str) -> Bool
unique = |names| Set.from_list(names).len() == names.len()

## Select the canonical root first and require the other ordered inputs.
expect {
	manifest = "{\"schema_version\":1,\"profiles\":[{\"source\":\"platform/main-wayland.roc\",\"archive\":\"wayland-A.tar.zst\",\"prefix\":\"wayland\"},{\"source\":\"platform/main.roc\",\"archive\":\"default-B.tar.zst\",\"prefix\":\"default\"}]}"
	plan = PlatformProfiles.parse(manifest)?
	{
		roots: PlatformProfiles.profiles(plan).map(|profile| profile.source),
		modules: PlatformProfiles.expected_members(plan, ["platform/main.roc", "platform/main-wayland.roc", "platform/Draw.roc", "platform/sub/State.roc", "platform/README.md"]),
	} == { roots: ["platform/main.roc", "platform/main-wayland.roc"], modules: ["Draw.roc", "main.roc", "sub/State.roc"] }
}

## Refuse a manifest without a canonical source.
expect PlatformProfiles.parse("{\"schema_version\":1,\"profiles\":[]}") == Err("the platform profile manifest must include platform/main.roc")

## Reject malformed manifest JSON before reading any archive.
expect PlatformProfiles.parse("{\"profiles\":false}") == Err("invalid platform profile manifest")

## Do not admit the opposite header or hide a missing shared module.
expect PlatformProfiles.root_member({
	expected: ["Draw.roc", "main.roc"],
	members: ["./main.roc", "main-wayland.roc", "targets/x64linux/libhost.a"],
}) == Err("platform module inventory differs: missing [\"Draw.roc\"], unexpected [\"main-wayland.roc\"]")

## Keep the single root's exact archive member name for extraction.
expect PlatformProfiles.root_member({ expected: ["main.roc"], members: ["./main.roc", "targets/x64linux/libhost.a"] }) == Ok("./main.roc")

## Refuse raw aliases for the same archive member.
expect PlatformProfiles.root_member({ expected: ["main.roc"], members: ["./main.roc", "main.roc"] }) == Err("duplicate platform archive members")
