## A sibling module travels with its application in the examples archive.
Format := [].{

	## Join a greeting and recipient name with a comma.
	line : { greeting : Str, name : Str } -> Str
	line = |{ greeting, name }| "${greeting}, ${name}"
}
