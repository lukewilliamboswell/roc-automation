import parser.RocSyntax

## Pure Roc highlighting: original UTF-8 byte ranges and a caller-selected
## palette. No HTML, PDF, font, platform or layout dependency. Consumers declare
## the parser package in their app header; see README.md for the pinned bundle.
SyntaxHighlight :: [].{
	Category : RocSyntax.HighlightCategory
	Span : { start : U64, end : U64, category : Category }
	Rgb : { red : U8, green : U8, blue : U8 }
	Theme : { text : Rgb, comment : Rgb, name : Rgb, type_name : Rgb, keyword : Rgb, number : Rgb, string : Rgb, symbol : Rgb, invalid : Rgb }
	Foreground : { start : U64, end : U64, color : Rgb }

	## A readable light palette shared by HTML and PDF adapters.
	light : Theme
	light = {
		text: { red: 38, green: 46, blue: 39 },
		comment: { red: 90, green: 102, blue: 91 },
		name: { red: 31, green: 86, blue: 118 },
		type_name: { red: 24, green: 98, blue: 72 },
		keyword: { red: 136, green: 52, blue: 42 },
		number: { red: 148, green: 76, blue: 18 },
		string: { red: 44, green: 102, blue: 52 },
		symbol: { red: 82, green: 92, blue: 82 },
		invalid: { red: 176, green: 36, blue: 30 },
	}

	## Lexer-only: partial snippets are highlighted without requiring a valid
	## file or type checking. EOF is omitted. Adjacent equal categories merge,
	## including string delimiters/contents. Text is never normalized here.
	highlight : Str -> List(Span)
	highlight = |source| {
		lexed = RocSyntax.tokenize_str(source)
		var $cursor = 0
		var $spans = []
		for token in lexed.tokens {
			if token.start != $cursor or token.end < token.start or token.end > lexed.source.len() {
				return plain(source)
			}
			$cursor = token.end
			if token.end > token.start {
				chunk = Str.from_utf8(lexed.source.sublist({ start: token.start, len: token.end - token.start }))
				if chunk.is_err() {
					return plain(source)
				}
				span = { start: token.start, end: token.end, category: RocSyntax.highlight_category(token.kind) }
				match $spans.last() {
					Ok(previous) if previous.category == span.category => {
						$spans = $spans.drop_last(1).append({ ..previous, end: span.end })
					}
					_ => {
						$spans = $spans.append(span)
					}
				}
			}
		}
		if ($cursor == lexed.source.len()) $spans else plain(source)
	}

	## The adapter should slice the original source, never a wrapped version.
	text : Str, Span -> Str
	text = |source, span| Str.from_utf8_lossy(source.to_utf8().sublist({ start: span.start, len: span.end - span.start }))

	color : Theme, Category -> Rgb
	color = |theme, category| match category {
		Trivia => theme.text
		CommentText => theme.comment
		Name => theme.name
		TypeName => theme.type_name
		ReservedWord => theme.keyword
		NumericLiteral => theme.number
		StringText => theme.string
		Symbol => theme.symbol
		InvalidText => theme.invalid
	}

	## Ranges remain in original source coordinates. Trivia inherits the block
	## colour. Consumers convert RGB to their renderer's colour type.
	foregrounds : Theme, List(Span) -> List(Foreground)
	foregrounds = |theme, spans| spans.keep_if(|span| span.category != Trivia).map(|span| { start: span.start, end: span.end, color: color(theme, span.category) })

	name : Category -> Str
	name = |category| match category {
		Trivia => "plain"
		CommentText => "comment"
		Name => "name"
		TypeName => "type"
		ReservedWord => "keyword"
		NumericLiteral => "number"
		StringText => "string"
		Symbol => "symbol"
		InvalidText => "invalid"
	}
}

plain = |source| if (source.is_empty()) [] else [{ start: 0, end: source.to_utf8().len(), category: Trivia }]

# These properties cover the interchange contract, not lexer grammar details.
expect {
	inputs = ["", "app [main!] {}\n", "# café\r\n\tvalue = \"green\"\n\n", "value = \"unterminated", "value = \"\u(0301)\"\n"]
	inputs.all(
		|source| {
			spans = SyntaxHighlight.highlight(source)
			Str.join_with(spans.map(|span| SyntaxHighlight.text(source, span)), "") == source and spans.all(|span| span.start < span.end)
		},
	)
}

expect {
	spans = SyntaxHighlight.highlight("\"green\"")
	spans == [{ start: 0, end: 7, category: StringText }]
}

expect {
	spans = SyntaxHighlight.highlight("app value = 42 # comment\n")
	spans.any(|span| span.category == ReservedWord) and spans.any(|span| span.category == Name) and spans.any(|span| span.category == NumericLiteral) and spans.any(|span| span.category == CommentText)
}
