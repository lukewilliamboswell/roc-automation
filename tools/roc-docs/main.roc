app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	crc32: "https://github.com/niclas-ahden/roc-crc32/releases/download/2.0.1/GVgp4MNmCBjdtJg8j2gBdsrdsKKyx4huzRz7ZtbRaYvJ.tar.zst",
	deflate: "https://github.com/lukewilliamboswell/roc-deflate/releases/download/0.4.0-rc4/FoGWbhCP9K1Qk7HA9wcSxHYTpiwTHmCpfNUZx7rAGSSk.tar.zst",
	font: "https://github.com/lukewilliamboswell/roc-font/releases/download/0.2.2/ANMZU7M32nj7s2pKZnbjHpzsJjJSMFNoYMdEFa6KYo8Z.tar.zst",
	mermaid: "https://github.com/lukewilliamboswell/roc-graph-layout/releases/download/0.4.0/mermaid-GGurUnvtW1WKWrLQd3LxYtugyMJqxktj8tqewZdByAzf.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/7.0.0/AQYo9jyEyvvZDqbburZzjF2v1H2Ei1PSsipXYeQypWyh.tar.zst",
	pdf: "https://github.com/lukewilliamboswell/roc-pdf/releases/download/0.4.0/4birRt4WMdgUvECy9sThGynNBvXbPFxRuEh3toQebwyP.tar.zst",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.11.0/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
}

import cli.OsStr
import cli.Path
import cli.Stdout
import cli.Stderr
import weaver.Cli
import weaver.Opt
import weaver.Param
import Renderer
import WebAssets
import BuildFiles
import Png
import RepositoryBuild
import ImageAssets
import DiagramAdapter
import DiagramSvg
import MarkdownExport
import parser.Markdown
import pdf.Layout
import "vendor/roc-deflate-LICENSE" as deflate_license : Str
import "vendor/NOTICE.adoc" as deflate_notice : Str
import font.Font

main! : List(OsStr) => Try({}, _)
main! = |arguments| {
	args = arguments.map(OsStr.display)
	match args.first() {
		Ok("build") | Ok("prepare") => return RepositoryBuild.run!(args).map_err(|message| BuildRejected(message))
		_ => {}
	}
	if args == ["--licenses"] {
		Stdout.line!("Renderer adapted from roc-ansi. Copyright © 2023 Luke Boswell and subsequent authors. Licensed under the Universal Permissive License (UPL), Version 1.0.")?
		Stdout.line!(Font.sans_licence)?
		Stdout.line!(Font.serif_licence)?
		Stdout.line!(Font.mono_licence)?
		Stdout.line!(deflate_notice)?
		return Stdout.line!(deflate_license)
	}
	if args == ["--help"] {
		Stdout.line!("roc-docs build|prepare --workspace ROOT --docs-directory docs --entrypoint index.adoc --output-directory OUTPUT [metadata/options]")?
		Stdout.line!("roc-docs render INPUT.md NEW_OUTPUT_DIRECTORY [--title TEXT] [--author TEXT] [--version TEXT] [--language TAG] [--pdf-filename NAME.pdf] [--html-only|--pdf-only] [--pdf-image-dpi 72..300] [--image HREF PNG_PATH]... [--asset HREF PNG_PATH RGB_PATH WIDTH HEIGHT]...")?
		return Ok({})
	}
	options = match parse(args) {
		Ok(value) => value
		Err(message) => {
			Stderr.line!(message)?
			return Err(Exit(2))
		}
	}
	output = Path.utf8(options.output)
	stage = Path.utf8("${options.output}.roc-docs-stage")
	if Path.exists!(output)? or Path.exists!(stage)? {
		return Err(OutputExists(options.output))
	}
	if Path.size_in_bytes!(Path.utf8(options.input))? > 16777216 {
		return Err(InputTooLarge)
	}
	source = Path.read_utf8!(Path.utf8(options.input))?
	var $assets = []
	var $total = 0
	for spec in options.assets {
		if WebAssets.list.any(|file| file.path == spec.href) {
			return Err(InvalidAssetPath(spec.href))
		}
		if Path.size_in_bytes!(Path.utf8(spec.png))? > 33554432 {
			return Err(ImageTooLarge(spec.href))
		}
		png = Path.read_bytes!(Path.utf8(spec.png))?
		original = if spec.native {
			Png.decode(png).map_err(|message| InvalidPngSource(spec.href, message))?
		} else {
			if Path.size_in_bytes!(Path.utf8(spec.rgb))? > 100663296 {
				return Err(ImageTooLarge(spec.href))
			}
			pixels = Path.read_bytes!(Path.utf8(spec.rgb))?
			if pixels.len() != spec.width * spec.height * 3 {
				return Err(InvalidRgbLength(spec.href))
			}
			if png.take_first(8) != [137, 80, 78, 71, 13, 10, 26, 10] or png.len() < 24 or png.sublist({ start: 12, len: 4 }) != [73, 72, 68, 82] or png_dimension(png, 16) != spec.width or png_dimension(png, 20) != spec.height {
				return Err(InvalidPng(spec.href))
			}
			{ width: spec.width, height: spec.height, pixels }
		}
		pixels = original.pixels
		$total = $total + png.len() + pixels.len()
		if $total > 134217728 {
			return Err(AssetsTooLarge)
		}
		width = original.width * 750
		height = original.height * 750
		width_fit = if (width > 471000) 471000 else width
		height_fit = height * width_fit // width
		rendered_height = if (height_fit > 620000) 620000 else height_fit
		rendered_width = width_fit * rendered_height // height_fit
		raster = ImageAssets.fit(pixels, original.width, original.height, if (rendered_width * options.pdf_image_dpi < 72000) 1 else rendered_width * options.pdf_image_dpi // 72000, if (rendered_height * options.pdf_image_dpi < 72000) 1 else rendered_height * options.pdf_image_dpi // 72000)?
		$assets = $assets.append({ href: spec.href, name: spec.href, data: Raster({ dimensions: { width: raster.width.to_u32_wrap(), height: raster.height.to_u32_wrap() }, png, pixels: raster.pixels, size: { width: Layout.Unit.millipoints(rendered_width.to_i64_wrap()), height: Layout.Unit.millipoints(rendered_height.to_i64_wrap()) } }) })
	}
	adapted = DiagramAdapter.markdown({ blocks: Markdown.parse_str(source, {}), path: options.input, ordinal: 0, cache: DiagramAdapter.empty_cache, depth: 0 }).map_err(|e| DiagramRejected(DiagramAdapter.message(e)))?
	for diagram in DiagramAdapter.diagrams(adapted.cache) {
		href = DiagramAdapter.href(diagram)
		picture = DiagramAdapter.picture(diagram)
		if $assets.any(|a| a.href == href) {
			return Err(InvalidAssetPath(href))
		}
		svg = DiagramSvg.document(picture)
		$total = $total + svg.len()
		if $total > 134217728 {
			return Err(AssetsTooLarge)
		}
		$assets = $assets.append({ href, name: href, data: Vector({ picture, svg }) })
	}
	prepared_source = if (adapted.ordinal == 0) source else MarkdownExport.serialize(adapted.blocks).map_err(|e| DiagramRejected(e))?
	rendered = Renderer.render(prepared_source, options.metadata, $assets, options.mode)?
	Path.create_all!(stage)?
	result = write!(stage, options, rendered, $assets)
	match result {
		Err(error) => {
			Path.delete_all!(stage)?
			return Err(error)
		}
		Ok(_) => {}
	}
	if Path.exists!(output)? {
		Path.delete_all!(stage)?
		return Err(OutputExists(options.output))
	}
	Path.rename!(stage, output)?
	Stdout.line!("Rendered ${options.input}: pages=${rendered.pages.to_str()} pdf_bytes=${rendered.pdf.len().to_str()}")
}

write! = |stage, options, rendered, assets| {
	if options.mode != PdfOnly {
		for file in WebAssets.list {
			BuildFiles.write_bytes!(stage, file.path, file.bytes).map_err(|message| WebAssetRejected(message))?
		}
	}
	if options.mode != PdfOnly {
		Path.write_utf8!(Path.join(stage, "index.html"), rendered.html)?
	}
	if options.mode != HtmlOnly {
		Path.write_bytes!(Path.join(stage, options.metadata.pdf_filename), rendered.pdf)?
	}
	for asset in assets {
		destination = Path.join(stage, asset.name)
		Path.create_all!(Path.join(stage, Str.join_with(asset.name.split_on("/").drop_last(1), "/")))?
		bytes = match asset.data {
			Raster(r) => r.png
			Vector(v) => v.svg
		}
		Path.write_bytes!(destination, bytes)?
	}
	Ok({})
}

RenderCliArgs : {
	input : Str,
	output : Str,
	title : Str,
	author : Str,
	version : Str,
	language : Str,
	pdf_filename : Str,
	pdf_image_dpi : U64,
	html_only : Bool,
	pdf_only : Bool,
}

render_cli_parser : Cli.CliParser(RenderCliArgs)
render_cli_parser =
	Cli.assert_valid(
		Cli.finish(
			{
				title: Opt.str({ short: "", long: "title", help: "Document title.", default: Value("Manual") }),
				author: Opt.str({ short: "", long: "author", help: "Document author.", default: Value("") }),
				version: Opt.str({ short: "", long: "docs-version", help: "Document version.", default: Value("unreleased") }),
				language: Opt.str({ short: "", long: "language", help: "BCP-47 language tag.", default: Value("en") }),
				pdf_filename: Opt.str({ short: "", long: "pdf-filename", help: "Output PDF filename.", default: Value("manual.pdf") }),
				pdf_image_dpi: Opt.u64({ short: "", long: "pdf-image-dpi", help: "Target DPI for PDF images (72..300).", default: Value(144) }),
				html_only: Opt.flag({ short: "", long: "html-only", help: "Render HTML only." }),
				pdf_only: Opt.flag({ short: "", long: "pdf-only", help: "Render PDF only." }),
				input: Param.str({ name: "input", help: "Input Markdown file.", default: NoDefault }),
				output: Param.str({ name: "output", help: "New output directory.", default: NoDefault }),
			}.Cli,
			{
				name: "roc-docs",
				version: "",
				authors: [],
				description: "Render one Markdown file with explicit image assets.",
				text_style: Plain,
			},
		),
	)

parse = |args| {
	render_args = match args {
		["render", .. as rest] => rest
		_ => return Err("usage: roc-docs render INPUT.md NEW_OUTPUT_DIRECTORY [options]; see --help")
	}
	# Multi-arity --image (2 args) and --asset (5 args) tuples are extracted
	# first; Weaver parses all positional arguments, flags, and options.
	# Map render's --version metadata flag to --docs-version so Weaver's
	# reserved --version flag is not overridden.
	var $assets = []
	var $weaver_args = []
	var $rest = render_args
	while !$rest.is_empty() {
		match $rest {
			["--image", href, png, .. as tail] => {
				if !Renderer.safe_path(href) or href == "index.html" or href.ends_with(".pdf") or $assets.any(|asset| asset.href == href) {
					return Err("invalid or duplicate asset path: ${href}")
				}
				$assets = $assets.append({ href, png, rgb: "", width: 0, height: 0, native: True })
				if $assets.len() > 256 {
					return Err("too many assets")
				}
				$rest = tail
			}
			["--image", ..] => return Err("incomplete --image option; see --help")
			["--asset", href, png, rgb, width_text, height_text, .. as tail] => {
				if !Renderer.safe_path(href) or href == "index.html" or href.ends_with(".pdf") or $assets.any(|asset| asset.href == href) {
					return Err("invalid or duplicate asset path: ${href}")
				}
				width = U64.from_str(width_text).map_err(|_| "invalid image width")?
				height = U64.from_str(height_text).map_err(|_| "invalid image height")?
				if width == 0 or height == 0 or width > 8192 or height > 8192 or width * height > 33554432 {
					return Err("image dimensions exceed limits")
				}
				$assets = $assets.append({ href, png, rgb, width, height, native: False })
				if $assets.len() > 256 {
					return Err("too many assets")
				}
				$rest = tail
			}
			["--asset", ..] => return Err("incomplete --asset option; see --help")
			["--version", .. as tail] => {
				$weaver_args = $weaver_args.append("--docs-version")
				$rest = tail
			}
			[item, .. as tail] => {
				mapped = if item.starts_with("--version=") {
					"--docs-version=${item.drop_prefix("--version=")}"
				} else {
					item
				}
				$weaver_args = $weaver_args.append(mapped)
				$rest = tail
			}
			[] => {}
		}
	}
	parsed = match Cli.parse_or_display_message(render_cli_parser, $weaver_args, |arg| Utf8(arg)) {
		Ok(value) => value
		Err(Help(text)) => return Err(text)
		Err(Version(text)) => return Err(text)
		Err(InvalidUsage(text)) => return Err(text)
	}
	if parsed.html_only and parsed.pdf_only {
		return Err("choose one output mode")
	}
	mode = if (parsed.html_only) HtmlOnly else if (parsed.pdf_only) PdfOnly else Both
	if parsed.pdf_image_dpi < 72 or parsed.pdf_image_dpi > 300 {
		return Err("pdf-image-dpi must be from 72 to 300")
	}
	metadata = { title: parsed.title, author: parsed.author, version: parsed.version, language: parsed.language, pdf_filename: parsed.pdf_filename, repository_url: "" }
	if metadata.title.is_empty() or metadata.language.is_empty() or !metadata.language.to_utf8().all(|b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '-') {
		return Err("title and language must be valid")
	}
	if !Renderer.safe_path(metadata.pdf_filename) or metadata.pdf_filename.contains("/") or !metadata.pdf_filename.ends_with(".pdf") {
		return Err("pdf-filename must be a .pdf basename")
	}
	if $assets.any(|asset| asset.href == metadata.pdf_filename) {
		return Err("asset conflicts with PDF filename")
	}
	Ok({ input: parsed.input, output: parsed.output, metadata, mode, pdf_image_dpi: parsed.pdf_image_dpi, assets: $assets })
}

png_dimension = |bytes, offset| {
	part = bytes.sublist({ start: offset, len: 4 })
	match part {
		[a, b, c, d] => a.to_u64() * 16777216 + b.to_u64() * 65536 + c.to_u64() * 256 + d.to_u64()
		_ => 0
	}
}
