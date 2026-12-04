## Send HTTP requests and decode common response bodies.
##
## Requests are built and read with the shared
## [`roc-lang/http`](https://github.com/roc-lang/http) `Request` and `Response`
## types. This module adds the hosted effects plus JSON and UTF-8 conveniences.
##
## An app that names `Request` or `Response` declares the `http` package in its
## own header, beside the platform:
##
## ```roc
## app [Model, program] {
##     rr: platform "../../platform/main.roc",
##     http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
## }
##
## import rr.Http
## import http.Request
## ```
##
## `Http.Client.get_json!` and `Http.Client.get_utf8!` take a URL and return decoded data, so
## an app that uses only those needs no package dependency of its own.
##
## `Http.Client.send!` waits, so it belongs inside `Task.spawn!`:
##
## ```roc
## update! = |model, input, io| {
##     if input.devices.is_key_pressed(KeyR) {
##         http = io.http()
##         Task.spawn!(
##             input,
##             || match http.get_utf8!("http://127.0.0.1:8000/data.json") {
##                 Ok(body) => Loaded(body)
##                 Err(HttpError(Timeout)) => Failed("the request timed out")
##                 Err(HttpError(_)) => Failed("the request failed at the network layer")
##                 Err(BodyNotUtf8) => Failed("the reply was not valid UTF-8")
##                 Err(PermissionDenied) => Failed("that origin is not declared")
##             },
##         )
##     }
##     Ok(model)
## }
## ```
##
## `send!` is legal in `init!`, where it blocks startup, and in tasks, where it
## parks the task; it is refused in `update!` and `render!`.
##
## Up to three redirects are followed, and the `Response` is the one at the end
## of that chain.
##
## Every send defaults to a thirty-second deadline and an eight-MiB response
## limit. Use `send_with!`, `send_json_with!`, `get_utf8_with!`, or `get_json_with!`
## to override either field in `Config`.
##
## The body limit is measured after decompression. A response over the limit
## fails with `HttpError(ResponseTooLarge)`. A requested limit above 64 MiB is
## refused with `HttpError(LimitExceedsMax({ requested, max }))` before any network work.
##
## An HTTP status is not an error. A 404 or a 503 arrives as `Ok(response)`
## with that status. An incomplete exchange returns a typed failure.
##
## `get_json!` and `send_json!` infer the JSON type from their call site. Add a type
## annotation when the expected decoded or encoded type is ambiguous.
##
## HTTPS verifies peers with the operating system's certificate store. Custom
## certificate authorities and disabling verification are not supported.
import Host
import Resource
import Url
import http.Request
import http.Response
import http.Method

Http := [].{

	## Why the exchange did not produce an HTTP response.
	##
	## An HTTP status is never one of these: a 404 or a 503 is an `Ok`
	## response.
	##
	## `Timeout` is the deadline expiring before the exchange finished.
	## `NetworkError` is a connection that could not be made or did not survive
	## the exchange -- a refused port, a dropped socket, an unreachable host.
	## `MalformedResponse` is a reply that arrived but was not a well-formed
	## HTTP response. `ResponseTooLarge` means the decoded response exceeded
	## the request's byte limit. `LimitExceedsMax({ requested, max })` reports a
	## requested cap above the host maximum. `Busy` means the host could not
	## reserve room in its shared response budget. The app can try again after
	## an exchange finishes. `Unavailable` means the HTTP runtime has stopped.
	##
	## `UnsupportedMethod` names a method this host cannot send. `UnsupportedUri`
	## means the host could not use the URI. `BodyNotAllowed` and `InvalidHeader`
	## report request fields the client refused. `TlsFailure` covers failures
	## initializing TLS or loading the system trust store. `OutOfMemory` reports
	## allocation failure. `Other` carries a remaining host diagnostic.
	TransportError : [
		BodyNotAllowed,
		Busy,
		InvalidHeader,
		LimitExceedsMax({ requested : U64, max : U64 }),
		MalformedResponse,
		NetworkError,
		Other(Str),
		OutOfMemory,
		ResponseTooLarge,
		Timeout,
		TlsFailure,
		Unavailable,
		UnsupportedMethod(Str),
		UnsupportedUri,
	]

	## Failure of a raw HTTP request before or during the exchange.
	SendError : [PermissionDenied, InvalidUrl(Url.ParseError), HttpError(TransportError)]

	## Per-send props with defaults of 30 seconds and 8 MiB.
	##
	## `timeout` covers connection, request, and the complete response. A
	## request's own `TimeoutMilliseconds` overrides it. A request with
	## `NoTimeout` uses this config. `NoDeadline` disables the timer and
	## `Milliseconds(0)` expires before connecting.
	##
	## `max_response_bytes` caps the decompressed response body. A zero limit
	## accepts only an empty body.
	Config := {
		timeout : [Milliseconds(U64), NoDeadline] ?? Milliseconds(30_000),
		max_response_bytes : U64 ?? 8 * 1024 * 1024,
	}

	default_config : Config
	default_config = {}

	## Encode a value as JSON and set it as the request body.
	##
	## This uses Roc's builtin JSON encoder, so the value's type determines the
	## encoder through static dispatch. A `Content-Type: application/json`
	## header is added.
	with_json_body : Request, _ -> Try(Request, [JsonError(_)])
	with_json_body = |request, value| {
		body = Json.to_str_try(value) ? JsonError

		Ok(
			request
				.add_header("Content-Type", "application/json")
				.with_body(Str.to_utf8(body)),
		)
	}

	## Decode a response body as JSON.
	##
	## This uses Roc's builtin JSON parser, so the expected result type
	## determines the parser through static dispatch.
	decode_json_response : Response -> Try(_, [BodyNotUtf8, JsonError(_)])
	decode_json_response = |response| {
		body = decode_text_response(response)?
		decoded = Json.parse(body) ? JsonError
		Ok(decoded)
	}

	## Opaque HTTP authority supplied by App.Io, scoped by the app's declared
	## `HttpOrigin` entries.
	Client :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		for_host : Resource.Authority -> Client
		for_host = |authority| Client.(authority)

		## Validate and send an HTTP request under `default_config`.
		##
		## The request URI must be an absolute HTTP or HTTPS URL accepted by `Url`.
		## An invalid URL returns `InvalidUrl` before any host effect occurs.
		## Fragments are removed, because they are client-side identifiers and are
		## not sent.
		##
		## The native host supports nine standard methods. `QUERY` and
		## `Unknown(ext)` return `HttpError(UnsupportedMethod(name))` before the
		## host effect runs.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		##
		## ```roc
		## request = Request.from_method(GET).with_uri("https://www.roc-lang.org")
		## response = io.http().send!(request)?
		## ```
		send! : Client, Request => Try(Response, SendError)
		send! = |client, request| client.send_with!(default_config, request)

		## Validate and send an HTTP request under explicit limits.
		##
		## The same validation, the same phases, and the same outcomes as `send!`;
		## only the deadline and the body cap differ.
		##
		## ```roc
		## response = io.http().send_with!({ timeout: Milliseconds(2_000) }, request)?
		## ```
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the
		## task; refused in `update!` and `render!`.
		send_with! : Client, Config, Request => Try(Response, SendError)
		send_with! = |Client.(authority), config, request| {
			method = method_for_host(Request.method(request)) ? HttpError
			url = Url.parse(Request.uri(request)) ? InvalidUrl
			send_parsed!(authority, config, { request, url, method })
		}

		## Encode a value as JSON, attach it to the request body, and send it.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the
		## task; refused in `update!` and `render!`.
		send_json! : Client, Request, _ => Try(Response, [PermissionDenied, JsonError(_), InvalidUrl(Url.ParseError), HttpError(TransportError)])
		send_json! = |client, request, value| client.send_json_with!(default_config, { request, value })

		## As `send_json!` with explicit limits.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		send_json_with! : Client, Config, { request : Request, value : _ } => Try(Response, [PermissionDenied, JsonError(_), InvalidUrl(Url.ParseError), HttpError(TransportError)])
		send_json_with! = |client, config, { request, value }| {
			json_request = with_json_body(request, value)?
			client.send_with!(config, json_request)
		}

		## Perform an HTTP GET and decode the response body as a UTF-8 `Str`.
		##
		## The argument is a validated `Url`. Quoted literals work through
		## `Url.from_quote`, so a URL written out in the source is checked at compile
		## time; a string built at runtime goes through `Url.parse`.
		##
		## A complete reply containing invalid UTF-8 returns `BodyNotUtf8`.
		## Every status can accompany a text body, including an error page.
		##
		## ```roc
		## hello_str = io.http().get_utf8!("http://localhost:8000")?
		## ```
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the
		## task; refused in `update!` and `render!`.
		get_utf8! : Client, Url.Url => Try(Str, [PermissionDenied, BodyNotUtf8, HttpError(TransportError)])
		get_utf8! = |client, url| client.get_utf8_with!(default_config, url)

		## As `get_utf8!` with explicit limits.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		get_utf8_with! : Client, Config, Url.Url => Try(Str, [PermissionDenied, BodyNotUtf8, HttpError(TransportError)])
		get_utf8_with! = |Client.(authority), config, url| {
			response = send_parsed!(authority, config, { request: Request.from_method(GET), url, method: GET })?
			decode_text_response(response)
		}

		## Perform an HTTP GET and decode the response body as JSON.
		##
		## The expected result type selects the parser through static dispatch. The
		## status is not inspected, so a JSON error page decodes if it happens to fit
		## the expected shape. Same phases as `send!`.
		##
		## ```roc
		## payload : Try({ foo : Str }, _)
		## payload = io.http().get_json!("http://localhost:8000")
		## ```
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the
		## task; refused in `update!` and `render!`.
		get_json! : Client, Url.Url => Try(_, [PermissionDenied, BodyNotUtf8, HttpError(TransportError), JsonError(_)])
		get_json! = |client, url| client.get_json_with!(default_config, url)

		## As `get_json!` with explicit limits.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		get_json_with! : Client, Config, Url.Url => Try(_, [PermissionDenied, BodyNotUtf8, HttpError(TransportError), JsonError(_)])
		get_json_with! = |Client.(authority), config, url| {
			response = send_parsed!(authority, config, { request: Request.from_method(GET), url, method: GET })?
			decode_json_response(response)
		}

	}

}

## Only the supported methods can cross the host boundary.
method_for_host : Method.Method -> Try(Host.HttpMethod, [UnsupportedMethod(Str)])
method_for_host = |method|
	match method {
		CONNECT => Ok(CONNECT)
		DELETE => Ok(DELETE)
		GET => Ok(GET)
		HEAD => Ok(HEAD)
		OPTIONS => Ok(OPTIONS)
		PATCH => Ok(PATCH)
		POST => Ok(POST)
		PUT => Ok(PUT)
		TRACE => Ok(TRACE)
		QUERY => Err(UnsupportedMethod("QUERY"))
		Unknown(name) => Err(UnsupportedMethod(name))
	}

## The URL and method are validated before this record is built.
ParsedRequest : { request : Request, url : Url.Url, method : Host.HttpMethod }

## Flatten the request, using the parsed URL and omitting its fragment.
to_host_request : Http.Config, ParsedRequest -> Host.HttpRequestToHost
to_host_request = |config, { request, url, method }| {
	method,
	headers: Request.headers(request).map(|{ name, value }| { name, value }),
	uri: url.without_fragment().to_str(),
	body: Request.body(request),
	timeout: timeout_for_host(Request.timeout(request), config.timeout),
	max_response_bytes: config.max_response_bytes,
}

## Rebuild the shared Response from the host's flat record.
from_host_response : Host.HttpResponseFromHost -> Response
from_host_response = |raw|
	Response.from_status(raw.status)
		.with_headers(raw.headers.map(|{ name, value }| { name, value }))
		.with_body(raw.body)

## The request's own deadline overrides the client config when present.
timeout_for_host : [TimeoutMilliseconds(U64), NoTimeout], Host.HttpTimeout -> Host.HttpTimeout
timeout_for_host = |timeout, configured|
	match timeout {
		TimeoutMilliseconds(ms) => Milliseconds(ms)
		NoTimeout => configured
	}

decode_text_response : Response -> Try(Str, [BodyNotUtf8])
decode_text_response = |response| Str.from_utf8(Response.body(response)).map_err(|_| BodyNotUtf8)

send_parsed! : Resource.Authority, Http.Config, ParsedRequest => Try(Response, [PermissionDenied, HttpError(Http.TransportError)])
send_parsed! = |authority, config, request|
	match Host.http_send!(authority, to_host_request(config, request)) {
		Ok(raw) => Ok(from_host_response(raw))
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(BodyNotAllowed) => Err(HttpError(BodyNotAllowed))
		Err(Busy) => Err(HttpError(Busy))
		Err(InvalidHeader) => Err(HttpError(InvalidHeader))
		Err(LimitExceedsMax(limit)) => Err(HttpError(LimitExceedsMax(limit)))
		Err(MalformedResponse) => Err(HttpError(MalformedResponse))
		Err(NetworkError) => Err(HttpError(NetworkError))
		Err(Other(message)) => Err(HttpError(Other(message)))
		Err(OutOfMemory) => Err(HttpError(OutOfMemory))
		Err(ResponseTooLarge) => Err(HttpError(ResponseTooLarge))
		Err(Timeout) => Err(HttpError(Timeout))
		Err(TlsFailure) => Err(HttpError(TlsFailure))
		Err(Unavailable) => Err(HttpError(Unavailable))
		Err(UnsupportedUri) => Err(HttpError(UnsupportedUri))
	}

## CONNECT retains its hosted method tag.
expect method_for_host(CONNECT) == Ok(CONNECT)

## DELETE retains its hosted method tag.
expect method_for_host(DELETE) == Ok(DELETE)

## GET retains its hosted method tag.
expect method_for_host(GET) == Ok(GET)

## HEAD retains its hosted method tag.
expect method_for_host(HEAD) == Ok(HEAD)

## OPTIONS retains its hosted method tag.
expect method_for_host(OPTIONS) == Ok(OPTIONS)

## PATCH retains its hosted method tag.
expect method_for_host(PATCH) == Ok(PATCH)

## POST retains its hosted method tag.
expect method_for_host(POST) == Ok(POST)

## PUT retains its hosted method tag.
expect method_for_host(PUT) == Ok(PUT)

## TRACE retains its hosted method tag.
expect method_for_host(TRACE) == Ok(TRACE)

## QUERY is refused and identified before any exchange.
expect method_for_host(QUERY) == Err(UnsupportedMethod("QUERY"))

## Unsupported extension methods retain their spelling.
expect method_for_host(Unknown("FROB")) == Err(UnsupportedMethod("FROB"))

## An unspecified request timeout uses the configured deadline.
expect timeout_for_host(NoTimeout, Milliseconds(30_000)) == Milliseconds(30_000)

## An unspecified request timeout can inherit NoDeadline explicitly.
expect timeout_for_host(NoTimeout, NoDeadline) == NoDeadline

## An explicit request timeout overrides the client config, even at zero.
expect timeout_for_host(TimeoutMilliseconds(0), NoDeadline) == Milliseconds(0)

## A host request retains method, headers, body and both limits.
expect {
	request =
		Request.from_method(POST)
			.with_uri("https://unused.example")
			.add_header("Example", "value")
			.with_body([1, 2, 3])
			.with_timeout(TimeoutMilliseconds(75))
	url = Url.parse("HTTPS://EXAMPLE.COM:443/data?q=1#client-only")?
	raw = to_host_request({ timeout: NoDeadline, max_response_bytes: 20 }, { request, url, method: POST })
	actual =
		\\method: ${Str.inspect(raw.method)}
		\\URI: ${Str.inspect(raw.uri)}
		\\headers: ${Str.inspect(raw.headers)}
		\\body: ${Str.inspect(raw.body)}
		\\timeout: ${Str.inspect(raw.timeout)}
		\\response limit: ${Str.inspect(raw.max_response_bytes)}
	expected =
		\\method: POST
		\\URI: "https://example.com/data?q=1"
		\\headers: [{ name: "Example", value: "value" }]
		\\body: [1, 2, 3]
		\\timeout: Milliseconds(75)
		\\response limit: 20
	actual == expected
}

## A complete non-2xx response retains its status, duplicate headers and bytes.
expect {
	response = from_host_response({
		status: 404,
		headers: [{ name: "Example", value: "first" }, { name: "Example", value: "second" }],
		body: [255, 0],
	})
	actual =
		\\status: ${Str.inspect(Response.status(response))}
		\\headers: ${Str.inspect(Response.headers(response).map(|{ name, value }| { name, value }))}
		\\body: ${Str.inspect(Response.body(response))}
	expected =
		\\status: 404
		\\headers: [{ name: "Example", value: "first" }, { name: "Example", value: "second" }]
		\\body: [255, 0]
	actual == expected
}

## A UTF-8 response body decodes to its text.
expect decode_text_response(Response.from_status(200).with_body("café".to_utf8())) == Ok("café")

## A non-UTF-8 body gets a typed decoding error.
expect decode_text_response(Response.from_status(200).with_body([255])) == Err(BodyNotUtf8)

## A JSON response decodes to the selected record type.
expect {
	decoded : { answer : U64 }
	decoded = Http.decode_json_response(Response.from_status(200).with_body("{\"answer\":42}".to_utf8()))?
	decoded == { answer: 42 }
}

## JSON decoding reports invalid UTF-8 before attempting to parse the body.
expect {
	decoded : Try({ answer : U64 }, _)
	decoded = Http.decode_json_response(Response.from_status(200).with_body([255]))
	decoded == Err(BodyNotUtf8)
}

## Text with malformed JSON retains the JSON error.
expect {
	decoded : Try({ answer : U64 }, _)
	decoded = Http.decode_json_response(Response.from_status(200).with_body("{".to_utf8()))
	match decoded {
		Err(JsonError(_)) => True
		_ => False
	}
}
