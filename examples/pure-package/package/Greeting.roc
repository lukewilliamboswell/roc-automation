## A small reusable module; package CI checks it with the latest Roc release.
Greeting := [].{

	## What the package says to everyone.
	greeting : Str
	greeting = "Hello from a Roc package"
}

## The package greeting starts with "Hello".
expect Greeting.greeting.starts_with("Hello")
