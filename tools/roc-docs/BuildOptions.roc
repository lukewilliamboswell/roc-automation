import weaver.Cli
import weaver.Opt
import weaver.SubCmd

## Native repository-publication options. All filesystem authority is explicit.
## Parsed with `lukewilliamboswell/weaver`.
BuildOptions :: [].{
	Options : { mode : [Build, Prepare], markdown : Bool, workspace : Str, docs_directory : Str, entrypoint : Str, output_directory : Str, pdf_filename : Str, docs_version : Str, pdf_image_dpi : U64, title : Str, author : Str, language : Str, api_entrypoint : Str, roc_command : Str, site_url : Str, repository_url : Str }
	usage : Str
	usage = "roc-docs build|prepare --workspace DIRECTORY [--docs-directory docs] [--entrypoint index.adoc] [--output-directory .docs-out] [--pdf-filename manual.pdf] [--docs-version VERSION] [--pdf-image-dpi 72..300] [--title TITLE] [--author AUTHOR] [--language TAG] [--api-entrypoint FILE] [--roc-command EXECUTABLE] [--site-url HTTPS_URL] [--repository-url HTTPS_URL] [--markdown true|false]"

	parse : List(Str) -> Try(Options, Str)
	parse = |args| {
		parsed = match Cli.parse_or_display_message(build_cli_parser, args, |arg| Utf8(arg)) {
			Ok(value) => value
			Err(Help(text)) => return Err(text)
			Err(Version(text)) => return Err(text)
			Err(InvalidUsage(text)) => return Err(text)
		}
		markdown = match parsed.markdown {
			"true" => True
			"false" => False
			_ => return Err("markdown must be true or false")
		}
		options : Options
		options = {
			mode: parsed.mode,
			markdown,
			workspace: parsed.workspace,
			docs_directory: parsed.docs_directory,
			entrypoint: parsed.entrypoint,
			output_directory: parsed.output_directory,
			pdf_filename: parsed.pdf_filename,
			docs_version: parsed.docs_version,
			pdf_image_dpi: parsed.pdf_image_dpi,
			title: parsed.title,
			author: parsed.author,
			language: parsed.language,
			api_entrypoint: parsed.api_entrypoint,
			roc_command: parsed.roc_command,
			site_url: parsed.site_url,
			repository_url: parsed.repository_url,
		}
		if options.site_url != "" and !https_url(options.site_url) {
			return Err("site-url must be an absolute HTTPS publication directory without query or fragment")
		}
		if options.repository_url != "" and !https_url(options.repository_url) {
			return Err("repository-url must be an absolute HTTPS URL without query or fragment")
		}
		if options.workspace.is_empty() or !safe_text(options.workspace) {
			return Err("workspace must be a non-empty path")
		}
		for path in [options.docs_directory, options.output_directory, options.entrypoint, options.pdf_filename] {
			if !safe_path(path) {
				return Err("unsafe relative path: ${path}")
			}
		}
		if options.entrypoint.contains("/") or !(options.entrypoint.ends_with(".adoc") or options.entrypoint.ends_with(".md")) {
			return Err("entrypoint must be a top-level .adoc or .md file")
		}
		if options.pdf_filename.contains("/") or !options.pdf_filename.ends_with(".pdf") {
			return Err("pdf-filename must be a .pdf filename")
		}
		if overlaps(options.docs_directory, options.output_directory) {
			return Err("output-directory must not overlap documentation sources")
		}
		if options.api_entrypoint != "" and (!safe_path(options.api_entrypoint) or overlaps(options.api_entrypoint, options.output_directory)) {
			return Err("unsafe API entrypoint or overlapping output")
		}
		if options.pdf_image_dpi < 72 or options.pdf_image_dpi > 300 {
			return Err("pdf-image-dpi must be from 72 to 300")
		}
		for text in [options.docs_version, options.title, options.author, options.language, options.roc_command] {
			if !safe_text(text) {
				return Err("metadata and commands must be single lines")
			}
		}
		if options.language != "" and !options.language.to_utf8().all(|b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '-') {
			return Err("language must be a language tag")
		}
		if options.mode == Prepare and options.markdown {
			return Err("Markdown publication requires build")
		}
		if options.mode == Prepare and options.api_entrypoint != "" {
			return Err("API generation requires build")
		}
		Ok(options)
	}

	## An absolute HTTPS URL with a host, no credentials, query or fragment,
	## and nothing that needs escaping.
	https_url : Str -> Bool
	https_url = |url| url.starts_with("https://") and (url.drop_prefix("https://").split_on("/").first() ?? "") != "" and !url.contains("@") and safe_text(url) and !url.contains("#") and !url.contains("?") and !url.contains(" ") and !url.contains("\\") and !url.contains("\"") and !url.contains("<") and !url.contains(">")
	safe_text = |text| text.to_utf8().all(|b| b >= 32 and b != 127)
	safe_path = |path| !path.is_empty() and safe_text(path) and !path.starts_with("/") and !path.contains("\\") and !path.contains(":") and path.split_on("/").all(|part| part != "" and part != "." and part != ".." and part != ".git")
	overlaps = |a, b| a == b or a.starts_with("${b}/") or b.starts_with("${a}/")
}

RawOptions : {
	mode : [Build, Prepare],
	markdown : Str,
	workspace : Str,
	docs_directory : Str,
	entrypoint : Str,
	output_directory : Str,
	pdf_filename : Str,
	docs_version : Str,
	pdf_image_dpi : U64,
	title : Str,
	author : Str,
	language : Str,
	api_entrypoint : Str,
	roc_command : Str,
	site_url : Str,
	repository_url : Str,
}

build_cli_parser : Cli.CliParser(RawOptions)
build_cli_parser =
	Cli.assert_valid(
		Cli.finish(
			SubCmd.required([
				mode_subcommand(Build, "build", "Build HTML, PDF, and optional Markdown publication.", ".docs-out", "true"),
				mode_subcommand(Prepare, "prepare", "Prepare intermediate Markdown, assets, and manifest.", ".docs-prepared", "false"),
			]),
			{
				name: "roc-docs",
				version: "",
				authors: [],
				description: "Native Roc documentation renderer and publisher.",
				text_style: Plain,
			},
		),
	)

mode_subcommand : [Build, Prepare], Str, Str, Str, Str -> SubCmd.SubcommandParserConfig(RawOptions)
mode_subcommand = |mode, name, description, default_output, default_markdown|
	SubCmd.finish(
		{
			workspace: Opt.str({ short: "", long: "workspace", help: "Workspace root directory.", default: Value(".") }),
			docs_directory: Opt.str({ short: "", long: "docs-directory", help: "Documentation source directory.", default: Value("docs") }),
			entrypoint: Opt.str({ short: "", long: "entrypoint", help: "Top-level .adoc or .md entrypoint.", default: Value("index.adoc") }),
			output_directory: Opt.str({ short: "", long: "output-directory", help: "Output directory relative to workspace.", default: Value(default_output) }),
			pdf_filename: Opt.str({ short: "", long: "pdf-filename", help: "PDF filename.", default: Value("manual.pdf") }),
			docs_version: Opt.str({ short: "", long: "docs-version", help: "Documentation version.", default: Value("unreleased") }),
			pdf_image_dpi: Opt.u64({ short: "", long: "pdf-image-dpi", help: "Target DPI for PDF images (72..300).", default: Value(144) }),
			title: Opt.str({ short: "", long: "title", help: "Document title override.", default: Value("") }),
			author: Opt.str({ short: "", long: "author", help: "Document author override.", default: Value("") }),
			language: Opt.str({ short: "", long: "language", help: "BCP-47 language tag override.", default: Value("") }),
			api_entrypoint: Opt.str({ short: "", long: "api-entrypoint", help: "Optional Roc API docs entrypoint.", default: Value("") }),
			roc_command: Opt.str({ short: "", long: "roc-command", help: "Roc executable for API docs.", default: Value("roc") }),
			site_url: Opt.str({ short: "", long: "site-url", help: "Published HTTPS site URL.", default: Value("") }),
			repository_url: Opt.str({ short: "", long: "repository-url", help: "Source repository HTTPS URL.", default: Value("") }),
			markdown: Opt.str({ short: "", long: "markdown", help: "Whether to publish static Markdown (true|false).", default: Value(default_markdown) }),
		}.Cli,
		{
			name,
			description,
			mapper: |parsed| {
				mode,
				markdown: parsed.markdown,
				workspace: parsed.workspace,
				docs_directory: parsed.docs_directory,
				entrypoint: parsed.entrypoint,
				output_directory: parsed.output_directory,
				pdf_filename: parsed.pdf_filename,
				docs_version: parsed.docs_version,
				pdf_image_dpi: parsed.pdf_image_dpi,
				title: parsed.title,
				author: parsed.author,
				language: parsed.language,
				api_entrypoint: parsed.api_entrypoint,
				roc_command: parsed.roc_command,
				site_url: parsed.site_url,
				repository_url: parsed.repository_url,
			},
		},
	)
