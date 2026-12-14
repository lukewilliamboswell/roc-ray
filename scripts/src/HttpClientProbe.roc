## Requests and trace assertions for the local HTTP capability probe.
import ApiDocsRepr

HttpClientProbe := [].{
	Trace : [Contains(Str), NoRequest]
	Case : { name : Str, args : List(Str), trace : Trace }
	Fixture : { url : Str, token : Str, bytes : U64, gzip_bytes : U64, slow_ms : U64, capture : Str }

	## Exercise the same application-visible cases, in release-test order.
	cases : Fixture -> List(Case)
	cases = |{ url, token, bytes, gzip_bytes, slow_ms, capture }| {
		ok = Contains("http body: ${token}")
		too_large = Contains("http GET failed: ResponseTooLarge")
		[
			request({
				name: "fetch",
				url: "${url}/data.txt",
				extra: ["--http-expect", token, "--host-stats-output=${capture}", "--host-stats-detail=full", "--host-stats-payloads=none", "--host-stats-full-buffer=drop"],
				trace: ok,
			}),
			request({
				name: "response size cap",
				url: "${url}/data.txt",
				extra: ["--http-max-bytes", "8", "--http-expect-error", "larger than max_response_bytes"],
				trace: too_large,
			}),
			request({
				name: "exact response limit",
				url: "${url}/data.txt",
				extra: ["--http-max-bytes", bytes.to_str(), "--http-expect", token],
				trace: ok,
			}),
			request({
				name: "decompressed limit via UTF-8 helper",
				url: "${url}/gzip",
				extra: ["--http-get-utf8", "yes", "--http-max-bytes", gzip_bytes.to_str(), "--http-expect-error", "larger than max_response_bytes"],
				trace: too_large,
			}),
			request({
				name: "empty body at zero limit",
				url: "${url}/empty",
				extra: ["--http-max-bytes", "0", "--http-expect", ""],
				trace: Contains("resumed with 0 byte body"),
			}),
			request({
				name: "unsupported response limit",
				url: "${url}/data.txt",
				extra: ["--http-max-bytes", "67108865", "--http-expect-error", "requested response limit 67108865 exceeds the maximum 67108864"],
				trace: NoRequest,
			}),
			request({
				name: "zero deadline expires before connecting",
				url: "${url}/data.txt",
				extra: ["--http-timeout-ms", "0", "--http-expect-error", "timed out"],
				trace: NoRequest,
			}),
			request({
				name: "explicitly no deadline",
				url: "${url}/data.txt",
				extra: ["--http-no-deadline", "--http-expect", token],
				trace: ok,
			}),
			request({
				name: "invalid UTF-8 body",
				url: "${url}/invalid-utf8",
				extra: ["--http-get-utf8", "yes", "--http-expect-error", "the response body was not valid UTF-8"],
				trace: Contains("resumed with 1 byte body"),
			}),
			request({
				name: "JSON convenience getter",
				url: "${url}/body.json",
				extra: ["--http-get-json", "yes", "--http-expect", "JSON fixture value"],
				trace: Contains("http body: "),
			}),
			request({
				name: "unsupported method",
				url: "${url}/data.txt",
				extra: ["--http-query-method", "yes", "--http-expect-error", "the host cannot send the QUERY method"],
				trace: NoRequest,
			}),
			request({
				name: "timeout",
				url: "${url}/slow",
				extra: ["--http-timeout-ms", slow_ms.to_str(), "--http-expect-error", "timed out"],
				trace: Contains("http GET failed: Timeout"),
			}),
			request({
				name: "redirect within the declared origin",
				url: "${url}/redirect-home",
				extra: ["--http-expect", token],
				trace: ok,
			}),
			request({
				name: "redirect to an undeclared origin",
				url: "${url}/redirect-away",
				extra: ["--http-expect-error", "the origin was not declared"],
				trace: Contains("http GET failed: RedirectNotPermitted"),
			}),
		]
	}

	## Exit status takes precedence over a false or missing trace.
	check : Case, { code : I64, output : Str } -> Try({}, Str)
	check = |test, { code, output }| {
		if code != 0 {
			return Err("http client ${test.name} (exit ${code.to_str()})")
		}
		match test.trace {
			NoRequest if output.contains("[TASK] http ") => Err("http client ${test.name} made a network request")
			Contains(expected) if !output.contains(expected) => {
				display = ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text: expected, limit: expected.count_utf8_bytes() })
				Err("http client ${test.name} (no ${display} in the task trace)")
			}
			_ => Ok({})
		}
	}
}

request : { name : Str, url : Str, extra : List(Str), trace : HttpClientProbe.Trace } -> HttpClientProbe.Case
request = |{ name, url, extra, trace }|
	{ name, trace, args: ["--host-headless", "--host-headless-frames=600", "--http-url", url].concat(extra) }

## The case list sends fourteen requests or local refusals with measured fixture lengths.
expect {
	planned = HttpClientProbe.cases({ url: "http://127.0.0.1:7890", token: "secret", bytes: 50, gzip_bytes: 80, slow_ms: 200, capture: "capture" })
	exact = planned.get(2)?
	gzip = planned.get(3)?
	{
		count: planned.len(),
		exact: exact.args,
		gzip: gzip.args,
		local_refusals: planned.keep_if(|test| test.trace == NoRequest).map(|test| test.name),
	} == {
		count: 14,
		exact: ["--host-headless", "--host-headless-frames=600", "--http-url", "http://127.0.0.1:7890/data.txt", "--http-max-bytes", "50", "--http-expect", "secret"],
		gzip: ["--host-headless", "--host-headless-frames=600", "--http-url", "http://127.0.0.1:7890/gzip", "--http-get-utf8", "yes", "--http-max-bytes", "80", "--http-expect-error", "larger than max_response_bytes"],
		local_refusals: ["unsupported response limit", "zero deadline expires before connecting", "unsupported method"],
	}
}

## A quiet local refusal, missing trace, unexpected network request, or bad exit remain distinct.
expect {
	no_network = { name: "refusal", args: [], trace: NoRequest }
	needs_trace = { name: "fetch", args: [], trace: Contains("body") }
	{
		refused: HttpClientProbe.check(no_network, { code: 0, output: "" }),
		requested: HttpClientProbe.check(no_network, { code: 0, output: "[TASK] http done" }),
		missing: HttpClientProbe.check(needs_trace, { code: 0, output: "" }),
		bad_exit: HttpClientProbe.check(no_network, { code: 7, output: "[TASK] http done" }),
	} == {
		refused: Ok({}),
		requested: Err("http client refusal made a network request"),
		missing: Err("http client fetch (no 'body' in the task trace)"),
		bad_exit: Err("http client refusal (exit 7)"),
	}
}
