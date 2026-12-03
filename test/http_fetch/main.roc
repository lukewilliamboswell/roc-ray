app [Model, program] {
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	rr: platform "../../platform/main.roc",
}

import rr.App
import rr.Task
import rr.Http
import rr.Url
import http.Request
import http.Response

## Probe: GET a URL from a local server on a task and check what came back.
##
## `scripts/test_http_client.py` serves known files over localhost, runs this
## headless, and reads the exit code. The check happens in Roc, on the value
## `Http.send_with!` returned, so the test fails if the response reaches the app
## wrong -- a truncated body, a lost status, a header list that does not survive
## the boundary -- and not only if the host's own trace line is missing.
##
## Exit codes: 0 the expectation held, 3 it did not, 4 nothing arrived in time.
##
## Usage:
##     --http-url URL              what to fetch
##     --http-expect TEXT          pass when a 200 body contains TEXT
##     --http-expect-error TEXT    pass when the send fails and says TEXT
##     --http-timeout-ms N         set a deadline in milliseconds
##     --http-no-deadline          use the explicit no-deadline setting
##     --http-max-bytes N          override Http.default_config.max_response_bytes
##     --http-get-utf8 yes         exercise the UTF-8 convenience method
##     --http-get-json yes         exercise the JSON convenience method
##     --http-query-method yes     try the unsupported QUERY method
Model : {
	url : Str,
	config : Http.Config,
	method : [Raw, Utf8, Json, Query],
	expectation : Expectation,
	cycle : U64,
	outcome : Outcome,
}

## What this run is checking for.
Expectation : [Body(Str), Failure(Str)]

Outcome : [Pending, Passed, FailedWith(Str)]

Msg : [Fetched(U16, Str, U64), Decoded(Str), Failed(Str)]

## How long to wait for the task before calling the run a failure. At the
## headless pace this is far longer than a localhost round trip.
deadline_cycles : U64
deadline_cycles = 240

Verdict : [Passed, WrongResult, TimedOut]

## Encodes the verdict for the external probe runner.
exit_code : Verdict -> I64
exit_code = |verdict|
	match verdict {
		Passed => 0
		WrongResult => 3
		TimedOut => 4
	}

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init_for_args(
	# Declare exactly the origin of the URL this run fetches, so a redirect
	# anywhere else is refused.
	|args|
		match Url.parse(flag_value(args, "--http-url", "")) {
			Ok(url) => { permissions: [HttpOrigin(url)] }
			Err(_) => {}
		},
	|io| {
		args = io.read_args!()
		expected_error = flag_value(args, "--http-expect-error", "")
		timeout = if args.contains("--http-no-deadline") {
			NoDeadline
		} else {
			match U64.from_str(flag_value(args, "--http-timeout-ms", "")) {
				Ok(ms) => Milliseconds(ms)
				Err(_) => Http.default_config.timeout
			}
		}
		method = if flag_value(args, "--http-get-utf8", "") == "yes" {
			Utf8
		} else if flag_value(args, "--http-get-json", "") == "yes" {
			Json
		} else if flag_value(args, "--http-query-method", "") == "yes" {
			Query
		} else {
			Raw
		}
		Ok({
			url: flag_value(args, "--http-url", ""),
			config: {
				timeout,
				max_response_bytes: flag_number(args, "--http-max-bytes", Http.default_config.max_response_bytes),
			},
			method,
			expectation: if (expected_error == "") Body(flag_value(args, "--http-expect", "")) else Failure(expected_error),
			cycle: 0,
			outcome: Pending,
		})
	},
)

## The argument following `flag`, or `fallback` when it is absent.
flag_value : List(Str), Str, Str -> Str
flag_value = |args, flag, fallback| {
	var $found = fallback
	var $index = 0
	for arg in args {
		if arg == flag and $index + 1 < List.len(args) {
			$found = List.get(args, $index + 1) ?? fallback
		}
		$index = $index + 1
	}
	$found
}

## The same, parsed as a decimal count.
flag_number : List(Str), Str, U64 -> U64
flag_number = |args, flag, fallback| {
	bytes = Str.to_utf8(flag_value(args, flag, ""))
	if List.is_empty(bytes) or Bool.not(List.all(bytes, |byte| byte >= 48 and byte <= 57)) {
		fallback
	} else {
		List.fold(bytes, 0, |acc, byte| acc * 10 + U8.to_u64(byte - 48))
	}
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	if model.cycle == 0 {
		url = model.url
		config = model.config
		method = model.method
		Task.spawn!(
			input,
			|| match method {
				Raw => fetch!(io, config, Request.from_method(GET).with_uri(url))
				Query => fetch!(io, config, Request.from_method(QUERY).with_uri(url))
				Utf8 => fetch_utf8!(io, config, url)
				Json => fetch_json!(io, config, url)
			},
		)
	}
	outcome = List.fold(input.messages, model.outcome, |current, message| judge(current, message, model.expectation))
	next = { ..model, cycle: model.cycle + 1, outcome }
	match verdict(outcome, next.cycle) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok(next)
	}
}

## Converts a completed check or an expired deadline into the probe verdict.
verdict : Outcome, U64 -> Try(Verdict, [Pending])
verdict = |outcome, cycle|
	match outcome {
		Passed => Ok(Passed)
		FailedWith(_) => Ok(WrongResult)
		Pending => if (cycle > deadline_cycles) Ok(TimedOut) else Err(Pending)
	}

## A verified outcome passes even on the last cycle.
expect verdict(Passed, 1) == Ok(Passed)

## A failed assertion returns the wrong-result verdict.
expect verdict(FailedWith("unexpected result"), 1) == Ok(WrongResult)

## An unresolved outcome times out past its deadline.
expect verdict(Pending, deadline_cycles + 1) == Ok(TimedOut)

## The whole exchange, written as if it were synchronous. It is not: the host
## parks this coroutine on the socket and the frame loop keeps running.
fetch! : App.Io, Http.Config, Request => Msg
fetch! = |io, config, request|
	match io.http().send_with!(config, request) {
		Ok(response) =>
			match Str.from_utf8(Response.body(response)) {
				Ok(text) => Fetched(Response.status(response), text, List.len(Response.headers(response)))
				Err(_) => Failed("the response body was not valid UTF-8")
			}
		Err(err) => Failed(describe(err))
	}

## An error in the convenience method must still be named by its typed tag.
fetch_utf8! : App.Io, Http.Config, Str => Msg
fetch_utf8! = |io, config, url|
	match Url.parse(url) {
		Err(_) => Failed("the URL was rejected before any host effect ran")
		Ok(parsed) => match io.http().get_utf8_with!(config, parsed) {
			Err(BodyNotUtf8) => Failed("the response body was not valid UTF-8")
			Err(HttpError(err)) => Failed(describe_transport(err))
			Err(PermissionDenied) => Failed("the origin was not declared")
			Ok(body) => Decoded(body)
		}
	}

## Decode a record with the convenience JSON getter.
fetch_json! : App.Io, Http.Config, Str => Msg
fetch_json! = |io, config, url|
	match Url.parse(url) {
		Err(_) => Failed("the URL was rejected before any host effect ran")
		Ok(parsed) => {
			result : Try({ value : Str }, _)
			result = io.http().get_json_with!(config, parsed)
			match result {
				Err(BodyNotUtf8) => Failed("the response body was not valid UTF-8")
				Err(JsonError(_)) => Failed("the response body was not valid JSON")
				Err(HttpError(err)) => Failed(describe_transport(err))
				Err(PermissionDenied) => Failed("the origin was not declared")
				Ok({ value }) => Decoded(value)
			}
		}
	}

## Decide the run's verdict from one delivered message.
judge : Outcome, Msg, Expectation -> Outcome
judge = |current, message, expectation|
	match current {
		Passed => Passed
		FailedWith(reason) => FailedWith(reason)
		Pending =>
			match (expectation, message) {
				(Failure(wanted), Failed(reason)) =>
					if Str.contains(reason, wanted) {
						Passed
					} else {
						FailedWith(Str.concat("the send failed for another reason: ", reason))
					}
				(Failure(_), Fetched(_, _, _)) | (Failure(_), Decoded(_)) => FailedWith("the send was expected to fail but it succeeded")
				(Body(_), Failed(reason)) => FailedWith(reason)
				(Body(wanted), Decoded(body)) =>
					if body.contains(wanted) {
						Passed
					} else FailedWith("the decoded body did not contain the expected text")
				(Body(wanted), Fetched(status, body, header_count)) =>
					if status != 200 {
						FailedWith("unexpected status")
					} else if header_count == 0 {
						FailedWith("no response headers crossed the boundary")
					} else if !Str.contains(body, wanted) {
						FailedWith("the body did not contain the expected text")
					} else {
						Passed
					}
			}
	}

## Name a send failure without depending on how the platform renders it.
describe : Http.SendError -> Str
describe = |err|
	match err {
		PermissionDenied => "the origin was not declared"
		InvalidUrl(_) => "the URL was rejected before any host effect ran"
		HttpError(transport) => describe_transport(transport)
	}

describe_transport : Http.TransportError -> Str
describe_transport = |err|
	match err {
		Busy => "the HTTP response budget is busy"
		LimitExceedsMax({ requested, max }) => "the requested response limit ${requested.to_str()} exceeds the maximum ${max.to_str()}"
		ResponseTooLarge => "the response body is larger than max_response_bytes"
		Unavailable => "the HTTP runtime is unavailable"
		Timeout => "the request timed out"
		NetworkError => "the request failed at the network layer"
		MalformedResponse => "the reply was not a well-formed HTTP response"
		BodyNotAllowed => "this method cannot carry a request body"
		InvalidHeader => "a request header is invalid"
		OutOfMemory => "the host ran out of memory during the request"
		TlsFailure => "the host could not initialize TLS"
		UnsupportedUri => "the host could not use the URI"
		UnsupportedMethod(name) => "the host cannot send the ${name} method"
		Other(message) => message
	}

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

## The raw response contains the expected text.
expect judge(Pending, Fetched(200, "hello token", 3), Body("token")) == Passed

## A non-200 status fails the raw response probe.
expect judge(Pending, Fetched(404, "hello token", 3), Body("token")) == FailedWith("unexpected status")

## Missing expected text fails the probe.
expect judge(Pending, Fetched(200, "nothing", 3), Body("token")) == FailedWith("the body did not contain the expected text")

## A raw response must keep its headers.
expect judge(Pending, Fetched(200, "hello token", 0), Body("token")) == FailedWith("no response headers crossed the boundary")

## A named failure matches the probe's expectation.
expect judge(Pending, Failed("the request timed out"), Failure("timed out")) == Passed

## A different failure fails the probe.
expect judge(Pending, Failed("the request failed at the network layer"), Failure("timed out")) != Passed

## A successful response fails a probe expecting an error.
expect judge(Pending, Fetched(200, "hello", 3), Failure("timed out")) == FailedWith("the send was expected to fail but it succeeded")

## A supplied flag value overrides the default.
expect flag_value(["--http-url", "http://x", "--http-expect", "y"], "--http-expect", "z") == "y"

## A flag with no argument uses the default.
expect flag_value(["--http-url"], "--http-url", "z") == "z"

## A decimal flag value is parsed.
expect flag_number(["--http-max-bytes", "64"], "--http-max-bytes", 9) == 64

## An invalid numeric flag value uses the probe default.
expect flag_number(["--http-max-bytes", "not a number"], "--http-max-bytes", 9) == 9
