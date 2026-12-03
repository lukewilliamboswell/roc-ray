#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.OsStr
import cli.Path
import src/ObservatoryReport
import src/ReleaseDocs
import src/Run

usage = "usage: scripts/analyze_observatory.roc CAPTURE [--compare AFTER] [--slowest COUNT]"

## Read a finalized Observatory capture in sqlite3 safe mode. Report all
## measured families, or compare cycle distributions for matching environments.
##
##     blueprint run analyze-observatory -- capture.rrstats --slowest 5
##     blueprint run analyze-observatory -- before.rrstats --compare after.rrstats
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	empty = { capture: Missing, compare: Missing, slowest: 10 }
	match parse(args.map(OsStr.display), empty, True) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok({ capture: Missing, .. }) => Run.fail!({ message: "${usage}\nerror: CAPTURE is required", code: 2 })
		Ok({ capture: Given(before), compare, slowest }) => {
			path = Path.utf8(ReleaseDocs.display_path(before))
			result = match compare {
				Given(after) => ObservatoryReport.compare!(path, Path.utf8(ReleaseDocs.display_path(after)))
				Missing => ObservatoryReport.report!(path, slowest)
			}
			match result {
				Ok(message) => Run.say!(message).map_err(|_| Exit(1))
				Err(Failed(reason)) => Run.fail!({ message: "error: ${reason}", code: 1 })
			}
		}
	}
}

Operand : [Missing, Given(Str)]

Options : { capture : Operand, compare : Operand, slowest : U64 }

ParseError : [Help, Invalid(Str)]

parse : List(Str), Options, Bool -> Try(Options, ParseError)
parse = |args, options, flags|
	match args {
		[] => Ok(options)
		["--", .. as rest] if flags => parse(rest, options, False)
		["--help", ..] | ["-h", ..] if flags => Err(Help)
		[argument, .. as rest] if flags and argument.starts_with("--slowest=") =>
			set_option("--slowest", argument.drop_prefix("--slowest="), rest, options)
		[argument, .. as rest] if flags and argument.starts_with("--compare=") =>
			set_option("--compare", argument.drop_prefix("--compare="), rest, options)
		["--slowest" as flag, value, .. as rest] | ["--compare" as flag, value, .. as rest] if flags and !value.starts_with("--") =>
			set_option(flag, value, rest, options)
		[argument, ..] if flags and argument.starts_with("-") and argument != "-" =>
			Err(Invalid("unrecognized argument or missing value: ${argument}"))
		[argument, .. as rest] =>
			match options.capture {
				Missing => parse(rest, { ..options, capture: Given(argument) }, flags)
				Given(_) => Err(Invalid("unrecognized argument: ${argument}"))
			}
	}

set_option : Str, Str, List(Str), Options -> Try(Options, ParseError)
set_option = |flag, value, rest, options| {
	if flag == "--compare" {
		return parse(rest, { ..options, compare: Given(value) }, True)
	}
	number = I64.from_str(value.trim()) ? |_| Invalid("--slowest must be an integer")
	if number < 0 {
		return Err(Invalid("--slowest must not be negative"))
	}
	parse(rest, { ..options, slowest: number.to_u64_wrap() }, True)
}
