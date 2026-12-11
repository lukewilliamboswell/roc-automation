import Html
import Destination
import parser.Markdown
import SyntaxHighlight
import CodeHighlight
import pdf.Color
import pdf.Theme
import pdf.Document
import pdf.Font
import pdf.Image
import pdf.Layout
import pdf.Pdf
import pdf.Scene
import DiagramAdapter
import VectorDrawing
import font.Font as BundledFont

## Pure reusable Markdown-to-HTML/PDF rendering with embedded licensed fonts.
Renderer :: [].{

	Metadata : { title : Str, author : Str, version : Str, language : Str, pdf_filename : Str, repository_url : Str }
	Asset : { href : Str, name : Str, data : [Raster({ dimensions : Image.Dimensions, pixels : List(U8), png : List(U8), size : Layout.Size }), Vector({ picture : DiagramAdapter.Picture, svg : List(U8) })] }
	safe_path = |path| safe_text(path) and !path.is_empty() and !path.starts_with("/") and !path.contains("\\") and path.split_on("/").all(|part| part != "" and part != "." and part != "..")
	safe_text = |text| text.to_utf8().all(|byte| byte >= 32 and byte != 127)
	safe_link = |href| safe_text(href) and (href.starts_with("https://") or href.starts_with("http://") or href.starts_with("mailto:") or href.starts_with("#") or (safe_path(href) and !href.contains(":")))
	image_asset = |assets, href| match assets.find_first(|asset| asset.href == href) {
		Ok(asset) => Ok(asset)
		Err(_) => Err(UnsupportedImage(href))
	}

	## Render both formats before the caller writes any output. Runtime assets are
	## explicit raster or admitted vector data.
	render = |source, metadata, assets, mode| {
		blocks = normalize(Markdown.parse_str(source, {}))?
		html = if (mode == PdfOnly) "" else html_document(blocks, metadata, assets)?
		if mode == HtmlOnly {
			return Ok({ html, pdf: [], pages: 0 })
		}
		fonts = register_fonts()?
		options = renderer_options(fonts)
		body = chapter_blocks(blocks, options, assets, metadata)?
		contents = if (body.is_empty()) front_matter(blocks, metadata) else front_matter(blocks, metadata).append(Pdf.page_break).concat(body)
		document = Pdf.document({ contents, language: metadata.language, title: metadata.title, outline: outline(blocks), page_templates: Templates(page_templates(metadata)) })
		prepared = Pdf.prepare_with_report(document, options).map_err(|error| PdfRejected(error))?
		bytes = Pdf.to_bytes_prepared(prepared.prepared).map_err(|error| PdfRejected(error))?
		Ok({ html, pdf: bytes, pages: prepared.report.facts.pages.len() })
	}

	heading = |content| {
		text = plain(content)
		parts = text.split_on(" {#")
		match parts {
			[label, suffix] if suffix.ends_with("}") => { label, id: suffix.drop_suffix("}") }
			_ => { label: text, id: slug(text) }
		}
	}

	clean_heading = |content| {
		h = heading(content)
		match content.last() {
			Ok(Text(text)) => content.drop_last(1).append(Text(text.drop_suffix(" {#${h.id}}")))
			_ => content
		}
	}

	## IDs are stable and unique; duplicate implicit labels gain numeric suffixes.
	## Explicit duplicates reject rather than silently redirect links.
	normalize = |blocks| {
		normalized = normalize_walk(blocks, [], 0, 0)?
		Ok(normalized.blocks)
	}

	normalize_walk : List(Markdown), List(Str), U64, U64 -> Try({ blocks : List(Markdown), used : List(Str), count : U64 }, _)
	normalize_walk = |blocks, used, depth, count| {
		if depth > 64 or count + blocks.len() > 100000 {
			return Err(DocumentTooComplex)
		}
		var $used = used
		var $count = count + blocks.len()
		var $result = []
		for block in blocks {
			next = match block {
				Heading({ level, content }) => {
					validate_inlines(content, 0)?
					h = heading(content)
					explicit = plain(content).ends_with("}") and plain(content).contains(" {#")
					if h.id.is_empty() or !h.id.to_utf8().all(|b| b >= 128 or (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '-' or b == '_' or b == '.' or b == ':') {
						return Err(InvalidHeadingId(h.id))
					}
					if explicit and $used.contains(h.id) {
						return Err(DuplicateHeadingId(h.id))
					}
					var $id = h.id
					var $suffix = 2.U64
					while $used.contains($id) {
						$id = "${h.id}-${$suffix.to_str()}"
						$suffix = $suffix + 1
					}
					$used = $used.append($id)
					Heading({ level, content: clean_heading(content).append(Text(" {#${$id}}")) })
				}
				Paragraph(content) => {
					validate_inlines(content, 0)?
					block
				}
				Blockquote(children) => {
					nested = normalize_walk(children, $used, depth + 1, $count)?
					$used = nested.used
					$count = nested.count
					Blockquote(nested.blocks)
				}
				ListBlock({ kind, loose, items }) => {
					var $items = []
					for item in items {
						nested = normalize_walk(item.blocks, $used, depth + 1, $count)?
						$used = nested.used
						$count = nested.count
						$items = $items.append({ ..item, blocks: nested.blocks })
					}
					ListBlock({ kind, loose, items: $items })
				}
				Table({ header, rows, .. }) => {
					for row in [header].concat(rows) {
						for cell in row {
							validate_inlines(cell, 0)?
						}
					}
					block
				}
				_ => block
			}
			$result = $result.append(next)
		}
		Ok({ blocks: $result, used: $used, count: $count })
	}

	validate_inlines : List(Markdown.Inline), U64 -> Try({}, [DocumentTooComplex])
	validate_inlines = |inlines, depth| {
		if depth > 64 {
			return Err(DocumentTooComplex)
		}
		for inline in inlines {
			match inline {
				Strong(children) | Emphasis(children) | Strikethrough(children) => {
					validate_inlines(children, depth + 1)?
				}
				Link({ label, .. }) => {
					validate_inlines(label, depth + 1)?
				}
				Image({ alt, .. }) => {
					validate_inlines(alt, depth + 1)?
				}
				_ => {}
			}
		}
		Ok({})
	}

	register_fonts = || {
		latin : List(Font.Script)
		latin = ["Latn"]
		add = |registry, bytes| registry.register({ bytes, registration: { provision: BuiltIn, scripts: latin }, limits: Font.ValidationLimits.default }).map_err(|error| FontRejected(error))
		regular = add(Font.Registry.empty, BundledFont.sans_bytes)?
		bold = add(regular.registry, BundledFont.sans_bold_bytes)?
		italic = add(bold.registry, BundledFont.sans_italic_bytes)?
		bold_italic = add(italic.registry, BundledFont.sans_bold_italic_bytes)?
		heading_font = add(bold_italic.registry, BundledFont.serif_bold_bytes)?
		mono = add(heading_font.registry, BundledFont.mono_bytes)?
		Ok({ regular: regular.face, bold: bold.face, italic: italic.face, heading: heading_font.face, bold_italic: bold_italic.face, mono: mono.face, registry: mono.registry })
	}

	rgb = |red, green, blue| Color.srgb8({ red, green, blue })

	renderer_options = |fonts| {
		sans_family : Font.FamilyFaces
		sans_family = {
			regular: fonts.regular,
			bold: Available(fonts.bold),
			italic: Available(fonts.italic),
			bold_italic: Available(fonts.bold_italic),
		}
		# Keep inline code upright Fira Code even inside emphasis or strong prose.
		mono_upright : Font.FamilyFaces
		mono_upright = {
			regular: fonts.mono,
			bold: Available(fonts.mono),
			italic: Available(fonts.mono),
			bold_italic: Available(fonts.mono),
		}
		options : Pdf.Options
		options = {
			fonts: Registered(fonts.registry),
			page_size: A4,
			theme: {
				face: fonts.regular,
				family: Registered(sans_family),
				font_selection: StyleFaces,
				source_code: Face(fonts.mono),
				body: { color: rgb(38, 45, 39), size: 10.5, leading: 15.5 },
				furniture: Own({ face: Face(fonts.regular), color: rgb(97, 106, 93), size: 8.5, leading: 11 }),
				bullet_indent: 16,
				paragraph_spacing: 4,
				page_margin: { top: 42, right: 62, bottom: 40, left: 62 },
				title: { face: Face(fonts.heading), color: rgb(23, 34, 27), size: 28, leading: 36 },
				headings: {
					all: { face: Face(fonts.heading), color: rgb(56, 72, 60), size: 11, leading: 15.5 },
					h1: Own({ face: Face(fonts.heading), color: rgb(23, 34, 27), size: 19, leading: 25 }),
					h2: Own({ face: Face(fonts.heading), color: rgb(35, 53, 41), size: 14.5, leading: 20 }),
					h3: Own({ face: Face(fonts.heading), color: rgb(46, 61, 49), size: 12, leading: 17 }),
				},
				inline: {
					code: { font: Family(Registered(mono_upright)), scale: Percent(84), color: Themed(rgb(35, 68, 52)) },
					strong: { font: Inherited },
					emphasis: { font: Inherited },
					strong_emphasis: { font: Inherited },
					quote: { font: Face(fonts.bold_italic) },
				},
				link: { color: Themed(rgb(31, 92, 67)), underline: Underline({ offset: 1.2, thickness: 0.45 }) },
				table: {
					cell_padding: 6.5,
					row_gap: 7,
					header_fill: Fill(rgb(234, 236, 220)),
					header_color: Themed(rgb(23, 34, 27)),
					body_fills: { odd: NoFill, even: Fill(rgb(250, 248, 241)) },
					rule: Rule({ color: rgb(123, 146, 127), width: 0.75 }),
					body_rule: Rule({ color: rgb(222, 216, 198), width: 0.35 }),
					frame: Rule({ color: rgb(194, 189, 169), width: 0.45 }),
				},
			},
		}
		options
	}

	header_rule = || Scene.Drawing.empty.rectangle({ bounds: { origin: { x: 0, y: 0 }, size: { width: 471, height: 0.45 } }, color: rgb(218, 212, 194) })

	footer_rule = || Scene.Drawing.empty.rectangle({ bounds: { origin: { x: 0, y: 19.55 }, size: { width: 471, height: 0.45 } }, color: rgb(218, 212, 194) })

	page_templates = |metadata| {
		header = Pdf.region({ height: 20, slot_inset: 6, backdrop: Backdrop(header_rule()), start: [Pdf.furniture_text([Pdf.text(metadata.title)])], end: if (metadata.version.is_empty()) [] else [Pdf.furniture_text([Pdf.text(metadata.version)])] })
		footer = chapter_footer(metadata)
		{ first: Pdf.first_page_template({ footer, gap: 12 }), continuation: Pdf.page_template({ header, footer, gap: 12 }) }
	}

	# Chapter boundaries follow the shallowest heading below an optional book
	# title. Scopes keep navigation, global pagination and structure in one PDF.
	chapter_blocks = |blocks, options, assets, metadata| {
		book = match blocks.first() {
			Ok(Heading({ level: One, content })) => heading(content).label == metadata.title
			_ => False
		}
		body = if (book) blocks.drop_first(1) else blocks
		levels = body.keep_oks(
			|block| match block {
				Heading({ level, .. }) => Ok(level_number(level))
				_ => Err(NotHeading)
			},
		)
		chapter_level = levels.fold(7.U8, |minimum, level| if (level < minimum) level else minimum)
		var $result = []
		var $pending = []
		var $label = ""
		for block in body {
			match block {
				Heading({ level, content }) if level_number(level) == chapter_level => {
					if !$pending.is_empty() {
						$result = $result.concat(scoped_chapter($pending, $label, options, assets, metadata)?)
					}
					$pending = []
					$label = heading(content).label
				}
				_ => {}
			}
			$pending = $pending.append(block)
		}
		$result = $result.concat(scoped_chapter($pending, $label, options, assets, metadata)?)
		# Preserve the book destination even though its title is on the cover.
		if book {
			h = match blocks.first() {
				Ok(Heading({ content, .. })) => heading(content)
				_ => { id: "", label: "" }
			}
			Ok([Pdf.destination_heading({ name: Destination.encode(h.id), level: 1, text: h.label })].concat($result))
		} else Ok($result)
	}

	scoped_chapter = |blocks, label, options, assets, metadata| {
		contents = pdf_blocks(blocks, options, False, assets)?
		if contents.is_empty() {
			return Ok([])
		}
		if label == "" {
			return Ok(contents)
		}
		chapter_bar = Scene.Drawing.empty.rectangle({ bounds: { origin: { x: 0, y: 0 }, size: { width: 36, height: 2 } }, color: rgb(83, 104, 90) })
		decorated = [Pdf.decoration({ above: 0, below: 8, drawing: chapter_bar, layer: Front })].concat(contents)
		show_version = !metadata.version.is_empty() and metadata.version.to_utf8().len() <= 24
		label_width = if (show_version) 360 else 420
		header = Pdf.region({
			height: 20,
			slot_inset: 6,
			backdrop: Backdrop(header_rule()),
			start: [Pdf.furniture_text([Pdf.reserved_width({ width: label_width, align: Start, contents: [Pdf.running_label] })])],
			end: if (show_version) [Pdf.furniture_text([Pdf.text(metadata.version)])] else [],
		})
		Ok([Pdf.page_scope({ running_label: Label(label), page_templates: Templates({ opening: Pdf.page_template({ footer: chapter_footer(metadata), gap: 12 }), continuation: Pdf.page_template({ header, footer: chapter_footer(metadata), gap: 12 }) }) }, decorated)])
	}

	chapter_footer = |metadata| {
		footer_label = if (metadata.author.is_empty()) metadata.title else metadata.author
		Pdf.region({
			height: 20,
			slot_inset: 6,
			backdrop: Backdrop(footer_rule()),
			start: if (footer_label.is_empty()) [] else [Pdf.furniture_text([Pdf.text(footer_label)])],
			end: [Pdf.furniture_text([Pdf.page_number(Decimal), Pdf.text(" / "), Pdf.total_pages(Decimal)])],
		})
	}

	front_matter = |blocks, metadata| {
		accent_bar = Scene.Drawing.empty.rectangle({ bounds: { origin: { x: 0, y: 0 }, size: { width: 64, height: 3 } }, color: rgb(192, 46, 37) })
		divider = Scene.Drawing.empty.rectangle({ bounds: { origin: { x: 0, y: 0 }, size: { width: 471, height: 0.6 } }, color: rgb(218, 212, 194) })
		author_text = if (metadata.author.is_empty()) "Project documentation" else metadata.author
		version_text = if (metadata.version.is_empty()) "unreleased" else metadata.version
		meta_block = Pdf.scoped({ text: Themed(rgb(97, 106, 93)) }, [Pdf.paragraph("${author_text}  ·  ${version_text}")])
		header = [Pdf.decoration({ above: 0, below: 12, drawing: accent_bar, layer: Front }), Pdf.title(metadata.title), Pdf.spacer(10), meta_block]
		entries = flatten_blocks(blocks).keep_oks(
			|block| match block {
				Heading({ level, content }) => Ok({ level: level_number(level), label: heading(content).label, id: heading(content).id })
				_ => Err(NotHeading)
			},
		)
		# The book title already appears above the contents. Chapters begin the
		# navigation tree; heading-level jumps still represent one parent edge.
		selected = match entries.first() {
			Ok(first) if first.level == 1 and first.label == metadata.title => entries.drop_first(1)
			_ => entries
		}
		tree = contents_items(selected, 0, 0, 0)
		if tree.items.is_empty() {
			header
		} else {
			toc_entries = [Pdf.scoped({ link: Themed(rgb(23, 34, 27)) }, tree.items)]
			header.concat([Pdf.spacer(18), Pdf.decoration({ above: 0, below: 14, drawing: divider, layer: Front }), Pdf.heading(1, "Contents"), Pdf.spacer(8)]).concat(toc_entries)
		}
	}

	ContentsEntry : { level : U8, label : Str, id : Str }
	contents_items : List(ContentsEntry), U64, U8, U8 -> { items : List(Document.Block), next : U64 }
	contents_items = |entries, start, parent_level, depth| {
		var $next = start
		var $items = []
		var $first_top = True
		while $next < entries.len() {
			entry = entries.get($next) ?? { level: 0, label: "", id: "" }
			if entry.level <= parent_level {
				break
			}
			children = contents_items(entries, $next + 1, entry.level, depth + 1)
			$next = children.next
			# Limit displayed ancestry, rather than absolute heading numbers, so
			# a book's H2/H3/H4 chapters receive three useful contents levels.
			if depth < 3 {
				if depth == 0 and !$first_top {
					$items = $items.append(Pdf.spacer(3))
				}
				if depth == 0 {
					$first_top = False
				}
				label = if (depth == 0) [Pdf.strong([Pdf.text(entry.label)])] else [Pdf.text(entry.label)]
				$items = $items.append(Pdf.contents_entry({ title: label, reference: { destination: Destination.encode(entry.id), width: 32 }, indent: Layout.Unit.points(depth.to_i64() * 18), leader: if (depth == 0) NoLeader else Dots }))
				for child in children.items {
					$items = $items.append(child)
				}
			}
		}
		{ items: $items, next: $next }
	}

	plain : List(Markdown.Inline) -> Str
	plain = |inlines| Str.join_with(
		inlines.map(
			|inline| match inline {
				Text(text) | InlineCode(text) => text
				Strong(children) | Emphasis(children) | Strikethrough(children) => plain(children)
				Link({ label, .. }) => plain(label)
				Image({ alt, .. }) => plain(alt)
				HardBreak => " "
				HtmlInline(_) => ""
			},
		),
		"",
	)

	slug : Str -> Str
	slug = |text| {
		var $bytes = []
		for byte in Str.to_utf8(text) {
			if byte >= 'A' and byte <= 'Z' {
				$bytes = $bytes.append(byte + 32)
			} else if (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte >= 128 {
				$bytes = $bytes.append(byte)
			} else if byte == ' ' or byte == '-' {
				$bytes = $bytes.append('-')
			}
		}
		Str.from_utf8_lossy($bytes)
	}

	outline : List(Markdown) -> List(Document.OutlineEntry)
	outline = |blocks| flatten_blocks(blocks).keep_oks(
		|block| match block {
			Heading({ level, content }) => Ok({ depth: if (level_number(level) == 1) 0 else level_number(level).to_u64() - 2, destination: Destination.encode(heading(content).id), open: True, title: heading(content).label })
			_ => Err(NotHeading)
		},
	)

	flatten_blocks : List(Markdown) -> List(Markdown)
	flatten_blocks = |blocks| {
		var $result = []
		for block in blocks {
			$result = $result.append(block)
			match block {
				Blockquote(children) => {
					$result = $result.concat(flatten_blocks(children))
				}
				ListBlock({ items, .. }) => {
					for item in items {
						$result = $result.concat(flatten_blocks(item.blocks))
					}
				}
				_ => {}
			}
		}
		$result
	}

	level_number : Markdown.Level -> U8
	level_number = |level| match level {
		One => 1
		Two => 2
		Three => 3
		Four => 4
		Five => 5
		Six => 6
	}

	callout_block : List(Markdown), Pdf.Options, List(Asset) -> Try(Document.Block, _)
	callout_block = |children, options, assets| {
		rendered = pdf_blocks(children, options, True, assets)?
		admonition = match children.first() {
			Ok(Paragraph([Strong([Text(kind)])])) if ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"].contains(kind) => kind
			_ => ""
		}
		style = match admonition {
			"WARNING" | "CAUTION" => {
				name: admonition,
				fill: rgb(253, 244, 239),
				border: rgb(192, 46, 37),
				width: 0.75,
				accent: Themed(rgb(156, 36, 28)),
			}
			"IMPORTANT" => {
				name: "IMPORTANT",
				fill: rgb(236, 240, 228),
				border: rgb(83, 104, 90),
				width: 0.75,
				accent: Themed(rgb(35, 58, 44)),
			}
			"TIP" => {
				name: "TIP",
				fill: rgb(238, 247, 241),
				border: rgb(74, 134, 98),
				width: 0.75,
				accent: Themed(rgb(29, 88, 57)),
			}
			"NOTE" => {
				name: "NOTE",
				fill: rgb(245, 244, 237),
				border: rgb(123, 146, 127),
				width: 0.75,
				accent: Themed(rgb(46, 61, 49)),
			}
			_ => {
				name: "Note",
				fill: rgb(248, 245, 237),
				border: rgb(194, 189, 169),
				width: 0.6,
				accent: Inherited,
			}
		}
		contents = match (style.accent, rendered.first()) {
			(Themed(color), Ok(first)) => [Pdf.scoped({ strong: Themed(color) }, [first])].concat(rendered.drop_first(1))
			_ => rendered
		}
		Ok(Pdf.callout({ name: style.name, contents, padding: 10, fragmentation: Lines, panel: { fill: Fill(style.fill), border: Border({ color: style.border, width: style.width }) } }))
	}

	pdf_blocks : List(Markdown), Pdf.Options, Bool, List(Asset) -> Try(List(Document.Block), _)
	pdf_blocks = |blocks, options, in_container, assets| {
		var $result = []
		for entry in blocks.map_with_index(|block, index| { block, index }) {
			block = entry.block
			is_last = entry.index + 1 == blocks.len()
			match block {
				Heading({ level, content }) => {
					h = heading(content)
					num = level_number(level)
					if !in_container and entry.index > 0 and num > 1 {
						$result = $result.append(Pdf.spacer(if (num == 2) 12 else 8))
					}
					$result = $result.append(Pdf.destination_heading({ name: Destination.encode(h.id), level: num, text: h.label }))
					if !in_container {
						$result = $result.append(Pdf.spacer(2))
					}
				}
				Paragraph([Image({ alt, target })]) => {
					asset = image_asset(assets, target.href)?
					drawing = match asset.data {
						Raster(raster) => {
							image = Image.Source.rgb8({ dimensions: raster.dimensions, pixels: raster.pixels, row_stride: raster.dimensions.width.to_u64() * 3, alpha: NoAlpha })
							Scene.Drawing.empty.image({ image, placement: { origin: { x: 0, y: 0 }, size: raster.size } })
						}
						Vector(vector) => VectorDrawing.drawing(vector.picture)
					}
					caption = Pdf.no_caption
					$result = $result.append(Pdf.figure({ drawing, alt: plain(alt), caption, fit: ScaleToFit({ minimum_percent: 1 }) }))
					if !in_container {
						$result = $result.append(Pdf.spacer(4))
					}
				}
				Paragraph(inlines) => {
					paragraph = Pdf.rich_paragraph(pdf_inlines(inlines)?)
					followed_by_image = match blocks.get(entry.index + 1) {
						Ok(Paragraph([Image(_)])) => True
						_ => False
					}
					$result = $result.append(if (followed_by_image) Pdf.keep_with_next(Preferred, paragraph) else paragraph)
					if !in_container and !followed_by_image {
						$result = $result.append(Pdf.spacer(3))
					}
				}
				Code({ info, pre }) => {
					$result = $result.append(code_panel(info, pre, options)?)
					if !in_container {
						$result = $result.append(Pdf.spacer(4))
					}
				}
				Table({ header, rows, align }) => {
					var $headers = []
					for cell in header {
						$headers = $headers.append(Pdf.header_cell(Column, [Pdf.strong(pdf_inlines(cell)?)]))
					}
					var $rows = []
					for row in rows {
						var $cells = []
						for cell in row {
							$cells = $cells.append(Pdf.cell(pdf_inlines(cell)?))
						}
						$rows = $rows.append(Pdf.row($cells))
					}
					table = Pdf.table({
						caption: Pdf.no_caption,
						columns: table_columns(header, rows, align),
						header_rows: [Pdf.row($headers)],
						row_split: SplitRows,
						body_rows: $rows,
					})
					$result = $result.append(table)
					if !in_container {
						$result = $result.append(Pdf.spacer(5))
					}
				}
				ListBlock({ kind, items, .. }) => {
					if items.any(|item| item.task != NoTask) {
						return Err(UnsupportedMarkdown("task list"))
					}
					var $items = []
					for item in items {
						children = pdf_blocks(item.blocks, options, True, assets)?
						# Rich list items require a paragraph before other children.
						body = match item.blocks.first() {
							Ok(Paragraph(content)) if !contains_image(content) => children
							_ => [Pdf.paragraph(" ")].concat(children)
						}
						$items = $items.append(Pdf.list_item(body))
					}
					$result = $result.append(
						match kind {
							Unordered => Pdf.bullet_list($items)
							Ordered({ start }) => Pdf.numbered_list({ start: start }, $items)
						},
					)
					if !in_container {
						$result = $result.append(Pdf.spacer(4))
					}
				}

				Blockquote(children) => {
					$result = $result.append(callout_block(children, options, assets)?)
					if !in_container {
						$result = $result.append(Pdf.spacer(4))
					}
				}
				ThematicBreak => {
					if !in_container and !is_last {
						divider = Scene.Drawing.empty.rectangle({ bounds: { origin: { x: 0, y: 0 }, size: { width: 471, height: 0.45 } }, color: rgb(218, 212, 194) })
						$result = $result.append(Pdf.decoration({ above: 6, below: 6, drawing: divider, layer: Front }))
					} else if !in_container {
						$result = $result.append(Pdf.spacer(8))
					}
				}
				_ => return Err(UnsupportedMarkdown("block: ${Str.inspect(block)}"))
			}
		}
		Ok($result)
	}

	contains_image : List(Markdown.Inline) -> Bool
	contains_image = |inlines| inlines.any(
		|inline| match inline {
			Image(_) => True
			Strong(children) | Emphasis(children) | Strikethrough(children) => contains_image(children)
			Link({ label, .. }) => contains_image(label)
			_ => False
		},
	)

	# Native source layout owns whitespace, wrapping and page continuation.
	code_panel : Str, Str, Pdf.Options -> Try(Document.Block, _)
	code_panel = |language, source, options| {
		face = match options.theme.source_code {
			Face(value) => value
			_ => return Err(UnsupportedMarkdown("source blocks require a registered code face"))
		}
		trimmed = if (source.ends_with("\n") and source != "\n") source.drop_suffix("\n") else source
		foregrounds = SyntaxHighlight.foregrounds(SyntaxHighlight.light, CodeHighlight.highlight(language, trimmed))
		Ok(
			Pdf.source_block({
				text: trimmed,
				face: Face(face),
				size: 8.6,
				leading: 13.2,
				padding: 9,
				background: Background(rgb(246, 243, 234)),
				color: Color.srgb8(SyntaxHighlight.light.text),
				foregrounds: foregrounds.map(|span| { start: span.start, end: span.end, color: Color.srgb8(span.color) }),
			}),
		)
	}

	# Balance multi-column tables from measured cell lengths so short key
	# columns stay compact while prose columns never starve the last column.
	table_columns : List(List(Markdown.Inline)), List(List(List(Markdown.Inline))), List(Markdown.Alignment) -> List(Pdf.Column)
	table_columns = |header, rows, align| {
		count = align.len()
		all_rows = [header].concat(rows)
		var $max_lens = List.repeat(0.U64, count)
		var $max_words = List.repeat(0.U64, count)
		for row in all_rows {
			for cell_entry in row.map_with_index(|cell, index| { cell, index }) {
				if cell_entry.index < count {
					text = plain(cell_entry.cell).trim()
					len = text.to_utf8().len()
					prev_len = $max_lens.get(cell_entry.index) ?? 0
					if len > prev_len {
						$max_lens = $max_lens.set(cell_entry.index, len) ?? $max_lens
					}
					longest_word = text.split_on(" ").fold(0.U64, |best, word| if (word.to_utf8().len() > best) word.to_utf8().len() else best)
					prev_word = $max_words.get(cell_entry.index) ?? 0
					if longest_word > prev_word {
						$max_words = $max_words.set(cell_entry.index, longest_word) ?? $max_words
					}
				}
			}
		}
		any_long = $max_lens.any(|len| len >= 36)
		align.map_with_index(
			|alignment, index| {
				max_len = $max_lens.get(index) ?? 16
				max_word = $max_words.get(index) ?? 8
				weight = {
					base = if (max_len < 16) 16 else if (max_len > 62) 62 else max_len
					floor = if (max_word + 2 > 42) 42 else max_word + 2
					if (floor > base) floor else base
				}
				width = if count == 1 {
					Share(1)
				} else if index + 1 < count and any_long and max_len <= 22 {
					Content
				} else {
					Share(weight.to_u16_wrap())
				}
				{
					width,
					align: match alignment {
						Right => End
						Center => Center
						_ => Start
					},
				}
			},
		)
	}

	pdf_inlines : List(Markdown.Inline) -> Try(List(Pdf.Inline), _)
	pdf_inlines = |inlines| {
		var $result = []
		for inline in inlines {
			value = match inline {
				Text(text) => Pdf.text(Str.join_with(Str.split_on(text, "\n"), " "))
				InlineCode(text) => Pdf.code(text)
				Strong(children) => Pdf.strong(pdf_inlines(children)?)
				Emphasis(children) => Pdf.emphasis(pdf_inlines(children)?)
				Link({ label, target }) => {
					if !safe_link(target.href) {
						return Err(UnsupportedLink(target.href))
					}
					if (target.href.starts_with("#")) Pdf.inline_internal_link(pdf_inlines(label)?, Destination.encode(target.href.drop_prefix("#"))) else Pdf.inline_link(pdf_inlines(label)?, target.href)
				}
				HardBreak => Pdf.line_break
				_ => return Err(UnsupportedMarkdown("inline: ${Str.inspect(inline)}"))
			}
			$result = $result.append(value)
		}
		Ok($result)
	}

	html_document = |blocks, metadata, assets| {
		html_assets = assets.map(|a| { href: a.href, name: a.name })
		body = Html.blocks(blocks, html_assets)?
		Ok(Html.document(body, blocks, metadata, False, 3, ""))
	}
}
