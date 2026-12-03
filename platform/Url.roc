## Validated HTTP and HTTPS URLs.
##
## HTTP effects accept `Url`, so validation finishes before host work begins.
##
## Quoted literals expected as `Url` use `from_quote` and are validated at
## compile time. Use `parse` for runtime strings and `resolve` for relative
## references.
##
## ```roc
## body = io.http().get_utf8!("http://127.0.0.1:8000/data.json")?
## ```
##
## Parsing is deliberately stricter than a browser's. Hosts must be ASCII DNS
## names, dotted-decimal IPv4 addresses, or bracketed IPv6 addresses made from
## hexadecimal groups with optional `::` elision. IPv4-in-IPv6 and Unicode
## domain names are unsupported, and inputs a browser would repair -- missing
## authority slashes, backslashes -- are rejected rather than fixed.
##
UrlHost : [Name(Str), Ipv4(Str), Ipv6(Str)]

UrlPort : [SchemeDefault, Port(U16)]

UrlQuery : [NoQuery, Query(Str)]

UrlFragment : [NoFragment, Fragment(Str)]

UrlSuffix : { path : Str, query : UrlQuery, fragment : UrlFragment }

Component : [PathComponent, QueryComponent, FragmentComponent]

Url :: {
	scheme : [Http, Https],
	host : UrlHost,
	port : UrlPort,
	path : Str,
	query : UrlQuery,
	fragment : UrlFragment,
}.{

	## A reason a URL or relative reference could not be parsed.
	##
	## This error set describes this module's strict HTTP/HTTPS subset. Inputs
	## that browsers might repair, such as missing authority slashes or
	## backslashes, are rejected instead.
	ParseError : [
		CredentialsNotAllowed,
		EmptyHost,
		InternationalHostUnsupported,
		InvalidCharacter(U8),
		InvalidHost(Str),
		InvalidIpv4(Str),
		InvalidIpv6(Str),
		InvalidPercentEncoding(U64),
		InvalidPort(Str),
		MissingAuthority,
		MissingScheme,
		PortOutOfRange(U64),
		UnsupportedScheme(Str),
	]

	## Parse a dynamic string as an absolute HTTP or HTTPS URL.
	##
	## The input must contain an explicit scheme and authority. Its host is
	## lowercased, default ports are removed, dot path segments are normalized,
	## and non-ASCII path, query, and fragment bytes are percent-encoded.
	parse : Str -> Try(Url, ParseError)
	parse = |input| parse_absolute(input)

	## Convert a quoted literal to a URL using the same validation as parse.
	##
	## Roc calls this automatically when a quoted literal is expected to have
	## type Url. A rejected literal reports a descriptive BadQuotedBytes error.
	from_quote : Str -> Try(Url, [BadQuotedBytes(Str)])
	from_quote = |input|
		match parse_absolute(input) {
			Ok(url) => Ok(url)
			Err(err) => Err(BadQuotedBytes(parse_error_to_str(err)))
		}

	## Parse a URL from a string value supplied by a generic encoding.
	parser_for : encoding -> (state -> Try({ value : Url, rest : state }, err))
		where [
			encoding.parse_str : encoding, state -> Try({ value : Str, rest : state }, err),
			encoding.invalid_value : encoding, state -> err,
		]
	parser_for = |encoding| {
		Encoding : encoding

		|state| {
			parsed = Encoding.parse_str(encoding, state)?

			match parse(parsed.value) {
				Ok(url) => Ok({ value: url, rest: parsed.rest })
				Err(_) => Err(Encoding.invalid_value(encoding, state))
			}
		}
	}

	## Encode a URL as its canonical string through a generic encoding.
	encoder_for : encoding -> (Url, state -> Try(state, err))
		where [
			encoding.encode_str : Str, state -> Try(state, err),
		]
	encoder_for = |_encoding| {
		Encoding : encoding

		|url, state| Encoding.encode_str(to_str(url), state)
	}

	## Serialize the URL in a stable normalized ASCII form.
	##
	## Scheme and DNS host names are lowercase, default ports are omitted,
	## paths are absolute, and IPv6 addresses use eight unpadded groups.
	to_str : Url -> Str
	to_str = |url| {
		query_text = match url.query {
			NoQuery => ""
			Query(value) => "?${value}"
		}
		fragment_text = match url.fragment {
			NoFragment => ""
			Fragment(value) => "#${value}"
		}
		"${origin(url)}${url.path}${query_text}${fragment_text}"
	}

	## Render a URL for debugging and test failures.
	to_inspect : Url -> Str
	to_inspect = |url| "Url(${Json.to_str(to_str(url))})"

	## Compare the normalized URL components.
	is_eq : _

	## Hash the normalized URL components.
	to_hash : _

	## Return the canonical scheme and authority as an HTTP origin.
	##
	## IPv6 addresses keep their brackets. The port is included only when it
	## differs from the scheme default.
	origin : Url -> Str
	origin = |url| {
		scheme_text = match url.scheme {
			Http => "http"
			Https => "https"
		}
		host_text = match url.host {
			Name(value) | Ipv4(value) => value
			Ipv6(value) => "[${value}]"
		}
		port_text = match url.port {
			SchemeDefault => ""
			Port(value) => ":${value.to_str()}"
		}
		"${scheme_text}://${host_text}${port_text}"
	}

	## Return Http or Https.
	scheme : Url -> [Http, Https]
	scheme = |url| url.scheme

	## Return the canonical host.
	##
	## IPv6 brackets are omitted. to_str and origin include them.
	host : Url -> Str
	host = |url|
		match url.host {
			Name(value) | Ipv4(value) | Ipv6(value) => value
		}

	## Return the scheme default or an explicit non-default port.
	##
	## Ports 80 for HTTP and 443 for HTTPS are canonicalized to SchemeDefault.
	port : Url -> UrlPort
	port = |url| url.port

	## Return the absolute percent-encoded path, beginning with slash.
	path : Url -> Str
	path = |url| url.path

	## Return the percent-encoded query without its leading question mark.
	##
	## NoQuery denotes an absent query and Query("") denotes a present empty query.
	query : Url -> UrlQuery
	query = |url| url.query

	## Return the percent-encoded fragment without its leading hash.
	##
	## NoFragment denotes an absent fragment and Fragment("") denotes a present empty fragment.
	fragment : Url -> UrlFragment
	fragment = |url| url.fragment

	## Return this URL without its query.
	without_query : Url -> Url
	without_query = |Url.(url)| Url.{ ..url, query: NoQuery }

	## Return this URL without its fragment. HTTP never transmits fragments.
	without_fragment : Url -> Url
	without_fragment = |Url.(url)| Url.{ ..url, fragment: NoFragment }

	## Resolve a strict relative reference or absolute web URL against this URL.
	##
	## Root-relative, path-relative, query-only, and fragment-only references
	## are supported. Scheme-relative references are rejected.
	resolve : Url, Str -> Try(Url, ParseError)
	resolve = |base, reference| resolve_reference(base, reference)

	## Append unencoded path segments.
	##
	## Each list item is one segment, so slash characters inside an item are
	## percent-encoded rather than treated as separators.
	append_path_segments : Url, List(Str) -> Url
	append_path_segments = |Url.(url), segments| {
		suffix = Str.join_with(segments.map(percent_encode), "/")
		next_path =
			if suffix.is_empty() {
				url.path
			} else if url.path.ends_with("/") {
				"${url.path}${suffix}"
			} else {
				"${url.path}/${suffix}"
			}
		Url.{ ..url, path: normalize_path(next_path) }
	}

	## Append one application/x-www-form-urlencoded query pair.
	##
	## Existing parameters, ordering, duplicate names, and the fragment are
	## preserved.
	append_query_param : Url, { name : Str, value : Str } -> Url
	append_query_param = |Url.(url), { name, value }| {
		pair = "${form_encode(name)}=${form_encode(value)}"
		next_query =
			match url.query {
				NoQuery | Query("") => pair
				Query(existing) => "${existing}&${pair}"
			}
		Url.{ ..url, query: Query(next_query) }
	}

	## Decode the query into ordered name/value records.
	##
	## Plus signs decode as spaces, parameters without equals receive an empty
	## value, and duplicate names remain. Decoded bytes that are invalid UTF-8
	## return QueryNotUtf8.
	query_pairs : Url -> Try(List({ name : Str, value : Str }), [QueryNotUtf8])
	query_pairs = |url|
		match url.query {
			NoQuery | Query("") => Ok([])
			Query(query_str) =>
				query_str.split_on("&").map_try(
					|pair| {
						parts = match pair.split_first("=") {
							Ok(found) => found
							Err(NotFound) => { before: pair, after: "" }
						}
						name = form_decode(parts.before)?
						value = form_decode(parts.after)?
						Ok({ name, value })
					},
				)
		}

	## Replace the query. An empty string produces a present empty query.
	##
	## Unicode is percent-encoded. Other bytes must obey the query grammar.
	with_query : Url, Str -> Try(Url, ParseError)
	with_query = |Url.(url), raw| {
		value = validate_component(raw, QueryComponent)?
		Ok(Url.{ ..url, query: Query(value) })
	}

	## Replace the fragment. An empty string produces a present empty fragment.
	##
	## Unicode is percent-encoded. Other bytes must obey the fragment grammar.
	with_fragment : Url, Str -> Try(Url, ParseError)
	with_fragment = |Url.(url), raw| {
		value = validate_component(raw, FragmentComponent)?
		Ok(Url.{ ..url, fragment: Fragment(value) })
	}

}

# Absolute URL and authority parsing.

parse_absolute : Str -> Try(Url, Url.ParseError)
parse_absolute = |input| {
	scheme_parts =
		match input.split_first("://") {
			Ok(parts) => Ok(parts)
			Err(NotFound) =>
				if Str.contains(input, ":") {
					Err(MissingAuthority)
				} else {
					Err(MissingScheme)
				}
		}?
	scheme =
		match Str.with_ascii_lowercased(scheme_parts.before) {
			"http" => Ok(Http)
			"https" => Ok(Https)
			other => Err(UnsupportedScheme(other))
		}?
	{ authority, suffix } = split_authority(scheme_parts.after)
	if Str.is_empty(authority) {
		Err(EmptyHost)
	} else if Str.contains(authority, "@") {
		Err(CredentialsNotAllowed)
	} else {
		parsed_authority = parse_authority(authority, scheme)?
		components = parse_relative(suffix)?
		Ok(
			Url.{
				scheme,
				host: parsed_authority.host,
				port: parsed_authority.port,
				path: normalize_path(components.path),
				query: components.query,
				fragment: components.fragment,
			},
		)
	}
}

parse_authority : Str, [Http, Https] -> Try({ host : UrlHost, port : UrlPort }, Url.ParseError)
parse_authority = |authority, scheme|
	if authority.starts_with("[") {
		match authority.drop_prefix("[").split_first("]") {
			Err(NotFound) => Err(InvalidIpv6(authority))
			Ok({ before, after }) => {
				address = validate_ipv6(before)?
				port =
					if after.is_empty() {
						Ok(SchemeDefault)
					} else if after.starts_with(":") {
						parse_port(after.drop_prefix(":"), scheme)
					} else {
						Err(InvalidIpv6(authority))
					}
				Ok({ host: Ipv6(address), port: port? })
			}
		}
	} else {
		match authority.split_last(":") {
			Err(NotFound) => Ok({ host: validate_host(authority)?, port: SchemeDefault })
			Ok({ before, after }) => {
				host = validate_host(before)?
				port = parse_port(after, scheme)?
				Ok({ host, port })
			}
		}
	}

validate_host : Str -> Try(UrlHost, Url.ParseError)
validate_host = |raw_host| {
	bytes = raw_host.to_utf8()
	if bytes.is_empty() {
		Err(EmptyHost)
	} else if bytes.any(|byte| byte > 0x7F) {
		Err(InternationalHostUnsupported)
	} else if bytes.all(|byte| is_digit(byte) or byte == '.') {
		Ok(Ipv4(validate_ipv4(raw_host)?))
	} else {
		Ok(Name(validate_dns_name(raw_host)?))
	}
}

validate_dns_name : Str -> Try(Str, [InvalidHost(Str)])
validate_dns_name = |raw_host| {
	host = raw_host.with_ascii_lowercased()
	if host.count_utf8_bytes() <= 253 and host.split_on(".").all(is_dns_label) {
		Ok(host)
	} else {
		Err(InvalidHost(raw_host))
	}
}

is_dns_label : Str -> Bool
is_dns_label = |label| {
	bytes = label.to_utf8()
	match (bytes.first(), bytes.last()) {
		(Ok(first), Ok(last)) =>
			bytes.len() <= 63 and is_alphanumeric(first) and is_alphanumeric(last) and
				bytes.all(|byte| is_alphanumeric(byte) or byte == '-')
		_ => False
	}
}

validate_ipv4 : Str -> Try(Str, [InvalidIpv4(Str)])
validate_ipv4 = |raw_host| {
	parts = Str.split_on(raw_host, ".")
	if List.len(parts) != 4 {
		Err(InvalidIpv4(raw_host))
	} else {
		match parse_ipv4_parts(parts, []) {
			Err(_) => Err(InvalidIpv4(raw_host))
			Ok(values) => Ok(Str.join_with(values.map(U64.to_str), "."))
		}
	}
}

parse_ipv4_parts : List(Str), List(U64) -> Try(List(U64), [BadIpv4Part])
parse_ipv4_parts = |parts, out|
	match parts {
		[] => Ok(out)
		[first, .. as rest] =>
			match parse_decimal(first) {
				Ok(value) =>
					if value <= 255 {
						parse_ipv4_parts(rest, out.append(value))
					} else {
						Err(BadIpv4Part)
					}
				Err(_) => Err(BadIpv4Part)
			}
	}

parse_port : Str, [Http, Https] -> Try(UrlPort, [InvalidPort(Str), PortOutOfRange(U64)])
parse_port = |raw, scheme|
	match parse_decimal(raw) {
		Err(_) => Err(InvalidPort(raw))
		Ok(value) =>
			if value > 65535 {
				Err(PortOutOfRange(value))
			} else {
				port = U64.to_u16_wrap(value)
				is_default =
					match scheme {
						Http => port == 80
						Https => port == 443
					}
				Ok(
					if is_default {
						SchemeDefault
					} else {
						Port(port)
					},
				)
			}
	}

parse_decimal : Str -> Try(U64, [NotDecimal])
parse_decimal = |raw| {
	bytes = Str.to_utf8(raw)
	if List.is_empty(bytes) or Bool.not(List.all(bytes, is_digit)) {
		Err(NotDecimal)
	} else {
		# The digit check keeps URL syntax independent of the builtin number grammar.
		U64.from_str(raw).map_err(|_| NotDecimal)
	}
}

# IPv6 parsing.
#
# Addresses are validated as eight hexadecimal groups, with at most one ::
# elision. IPv4-in-IPv6 syntax is outside this module's deliberately small
# subset. Serialization expands elided groups and removes leading zeroes.
validate_ipv6 : Str -> Try(Str, [InvalidIpv6(Str)])
validate_ipv6 = |raw|
	match raw.split_on("::") {
		[single] => {
			groups = parse_ipv6_side(single)?
			if groups.len() == 8 {
				Ok(serialize_ipv6(groups))
			} else {
				Err(InvalidIpv6(raw))
			}
		}
		[before, after] => {
			left = parse_ipv6_side(before)?
			right = parse_ipv6_side(after)?
			count = left.len() + right.len()
			if count >= 8 {
				Err(InvalidIpv6(raw))
			} else {
				Ok(serialize_ipv6(left.concat(List.repeat(0, 8 - count)).concat(right)))
			}
		}
		_ => Err(InvalidIpv6(raw))
	}

parse_ipv6_side : Str -> Try(List(U16), [InvalidIpv6(Str)])
parse_ipv6_side = |raw|
	if Str.is_empty(raw) {
		Ok([])
	} else {
		parse_hex_groups(Str.split_on(raw, ":"), [])
	}

parse_hex_groups : List(Str), List(U16) -> Try(List(U16), [InvalidIpv6(Str)])
parse_hex_groups = |parts, out|
	match parts {
		[] => Ok(out)
		[first, .. as rest] => {
			bytes = Str.to_utf8(first)
			if List.is_empty(bytes) or List.len(bytes) > 4 or Bool.not(List.all(bytes, is_hex)) {
				Err(InvalidIpv6(first))
			} else {
				value = List.fold(bytes, 0, |acc, byte| acc * 16 + U8.to_u16(hex_value(byte)))
				parse_hex_groups(rest, out.append(value))
			}
		}
	}

serialize_ipv6 : List(U16) -> Str
serialize_ipv6 = |groups| Str.join_with(groups.map(u16_to_hex), ":")

u16_to_hex : U16 -> Str
u16_to_hex = |value|
	if value == 0 {
		"0"
	} else {
		u16_to_hex_help(value, [])
	}

u16_to_hex_help : U16, List(U8) -> Str
u16_to_hex_help = |value, digits| {
	next_digits = [lower_hex_digit_byte(U16.to_u8_wrap(value % 16))].concat(digits)
	next = value // 16
	if next == 0 {
		string_from_bytes(next_digits)
	} else {
		u16_to_hex_help(next, next_digits)
	}
}

validate_component : Str, Component -> Try(Str, Url.ParseError)
validate_component = |raw, kind| {
	bytes = validate_component_help(raw.to_utf8(), { kind, index: 0, out: [] })?
	Ok(string_from_bytes(bytes))
}

validate_component_help : List(U8), { kind : Component, index : U64, out : List(U8) } -> Try(List(U8), Url.ParseError)
validate_component_help = |bytes, { kind, index, out }|
	match bytes {
		[] => Ok(out)
		['%', high, low, .. as rest] if is_hex(high) and is_hex(low) => {
			next = out.append('%').append(ascii_upper_hex(high)).append(ascii_upper_hex(low))
			validate_component_help(rest, { kind, index: index + 3, out: next })
		}
		['%', ..] => Err(InvalidPercentEncoding(index))
		[byte, .. as rest] => {
			if byte > 0x7F {
				validate_component_help(rest, { kind, index: index + 1, out: append_percent_byte(out, byte) })
			} else if is_forbidden(byte, kind) {
				Err(InvalidCharacter(byte))
			} else {
				validate_component_help(rest, { kind, index: index + 1, out: out.append(byte) })
			}
		}
	}

is_forbidden : U8, Component -> Bool
is_forbidden = |byte, kind| {
	common = byte <= ' ' or byte == 0x7F or byte == '"' or byte == '<' or byte == '>' or byte == '\\'
	if common {
		True
	} else {
		match kind {
			PathComponent => byte == '#' or byte == '?'
			QueryComponent => byte == '#'
			FragmentComponent => False
		}
	}
}

# Relative-reference resolution and path normalization.

resolve_reference : Url, Str -> Try(Url, Url.ParseError)
resolve_reference = |Url.(base), reference| {
	lower = reference.with_ascii_lowercased()
	if lower.starts_with("http://") or lower.starts_with("https://") {
		parse_absolute(reference)
	} else if reference.contains("://") or reference.starts_with("//") {
		Err(MissingScheme)
	} else {
		relative = parse_relative(reference)?
		next_path =
			if relative.path.is_empty() {
				base.path
			} else if relative.path.starts_with("/") {
				normalize_path(relative.path)
			} else {
				normalize_path("${path_directory(base.path)}${relative.path}")
			}
		next_query =
			match relative.query {
				Query(value) => Query(value)
				NoQuery => if relative.path.is_empty() {
					base.query
				} else NoQuery
			}
		Ok(Url.{ ..base, path: next_path, query: next_query, fragment: relative.fragment })
	}
}

parse_relative : Str -> Try(UrlSuffix, Url.ParseError)
parse_relative = |reference| {
	{ before_fragment, fragment } =
		match reference.split_first("#") {
			Ok({ before, after }) => { before_fragment: before, fragment: Fragment(after) }
			Err(NotFound) => { before_fragment: reference, fragment: NoFragment }
		}
	{ raw_path, query } =
		match before_fragment.split_first("?") {
			Ok({ before, after }) => { raw_path: before, query: Query(after) }
			Err(NotFound) => { raw_path: before_fragment, query: NoQuery }
		}
	path = validate_component(raw_path, PathComponent)?
	encoded_query = match query {
		Query(value) => Query(validate_component(value, QueryComponent)?)
		NoQuery => NoQuery
	}
	encoded_fragment = match fragment {
		Fragment(value) => Fragment(validate_component(value, FragmentComponent)?)
		NoFragment => NoFragment
	}
	Ok({ path, query: encoded_query, fragment: encoded_fragment })
}

normalize_path : Str -> Str
normalize_path = |path_str| {
	rooted = if (path_str.starts_with("/")) path_str else "/${path_str}"
	trailing = rooted.ends_with("/") or rooted.ends_with("/.") or rooted.ends_with("/..")
	normalized = normalize_segments(rooted.split_on("/"), [])
	joined = "/${Str.join_with(normalized, "/")}"
	if trailing and joined != "/" {
		"${joined}/"
	} else {
		joined
	}
}

normalize_segments : List(Str), List(Str) -> List(Str)
normalize_segments = |segments, out|
	match segments {
		[] => out
		["", .. as rest] => normalize_segments(rest, out)
		[".", .. as rest] => normalize_segments(rest, out)
		["..", .. as rest] => normalize_segments(rest, List.drop_last(out, 1))
		[first, .. as rest] => normalize_segments(rest, out.append(first))
	}

path_directory : Str -> Str
path_directory = |path_str|
	match path_str.split_last("/") {
		Ok({ before, after: _ }) => "${before}/"
		Err(NotFound) => crash "Url.path_directory: expected an absolute path"
	}

# Percent encoding and application/x-www-form-urlencoded query handling.

percent_encode : Str -> Str
percent_encode = |input|
	string_from_bytes(
		List.fold(
			Str.to_utf8(input),
			[],
			|out, byte|
				if is_unreserved(byte) {
					out.append(byte)
				} else {
					append_percent_byte(out, byte)
				},
		),
	)

form_encode : Str -> Str
form_encode = |input|
	string_from_bytes(
		List.fold(
			Str.to_utf8(input),
			[],
			|out, byte|
				if byte == ' ' {
					out.append('+')
				} else if is_form_unescaped(byte) {
					out.append(byte)
				} else {
					append_percent_byte(out, byte)
				},
		),
	)

form_decode : Str -> Try(Str, [QueryNotUtf8])
form_decode = |input|
	Str.from_utf8(form_decode_help(input.to_utf8(), [])).map_err(|_| QueryNotUtf8)

form_decode_help : List(U8), List(U8) -> List(U8)
form_decode_help = |bytes, out|
	match bytes {
		[] => out
		['+', .. as rest] => form_decode_help(rest, out.append(' '))
		['%', high, low, .. as rest] => form_decode_help(rest, out.append(hex_value(high) * 16 + hex_value(low)))
		['%', ..] => crash "Url.form_decode_help: expected a validated percent escape"
		[byte, .. as rest] => form_decode_help(rest, out.append(byte))
	}

split_authority : Str -> { authority : Str, suffix : Str }
split_authority = |after_scheme| {
	bytes = after_scheme.to_utf8()
	index = match bytes.find_first_index(|byte| byte == '/' or byte == '?' or byte == '#') {
		Ok(found) => found
		Err(NotFound) => bytes.len()
	}
	authority = string_from_bytes(bytes.take_first(index))
	suffix = string_from_bytes(bytes.drop_first(index))
	{ authority, suffix }
}

## The caller supplies generated ASCII or a string split at an ASCII byte.
string_from_bytes : List(U8) -> Str
string_from_bytes = |bytes|
	match Str.from_utf8(bytes) {
		Ok(value) => value
		Err(_) => crash "Url.string_from_bytes: expected valid UTF-8"
	}

parse_error_to_str : Url.ParseError -> Str
parse_error_to_str = |err|
	match err {
		CredentialsNotAllowed => "URL credentials are not supported"
		EmptyHost => "URL host is empty"
		InternationalHostUnsupported => "URL host must be ASCII; use its Punycode form"
		InvalidCharacter(byte) => "URL contains invalid byte ${byte.to_str()}"
		InvalidHost(host) => "Invalid URL host: ${host}"
		InvalidIpv4(host) => "Invalid IPv4 address: ${host}"
		InvalidIpv6(host) => "Invalid IPv6 address: ${host}"
		InvalidPercentEncoding(index) => "Invalid percent escape at byte ${index.to_str()}"
		InvalidPort(port) => "Invalid URL port: ${port}"
		MissingAuthority => "URL must contain :// after its scheme"
		MissingScheme => "URL must start with http:// or https://"
		PortOutOfRange(port) => "URL port is out of range: ${port.to_str()}"
		UnsupportedScheme(scheme) => "Unsupported URL scheme: ${scheme}"
	}

ascii_upper_hex : U8 -> U8
ascii_upper_hex = |byte|
	if byte >= 'a' and byte <= 'f' {
		byte - ('a' - 'A')
	} else {
		byte
	}

is_unreserved : U8 -> Bool
is_unreserved = |byte| is_alphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~'

is_form_unescaped : U8 -> Bool
is_form_unescaped = |byte| is_alphanumeric(byte) or byte == '*' or byte == '-' or byte == '.' or byte == '_'

is_alphanumeric : U8 -> Bool
is_alphanumeric = |byte| is_digit(byte) or (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z')

is_digit : U8 -> Bool
is_digit = |byte| byte >= '0' and byte <= '9'

is_hex : U8 -> Bool
is_hex = |byte| is_digit(byte) or (byte >= 'A' and byte <= 'F') or (byte >= 'a' and byte <= 'f')

hex_value : U8 -> U8
hex_value = |byte|
	if byte <= '9' {
		byte - '0'
	} else if byte <= 'F' {
		byte - 'A' + 10
	} else {
		byte - 'a' + 10
	}

append_percent_byte : List(U8), U8 -> List(U8)
append_percent_byte = |out, byte|
	out.append('%').append(hex_digit_byte(byte // 16)).append(hex_digit_byte(byte % 16))

hex_digit_byte : U8 -> U8
hex_digit_byte = |value|
	if value < 10 {
		value + '0'
	} else {
		value - 10 + 'A'
	}

lower_hex_digit_byte : U8 -> U8
lower_hex_digit_byte = |value|
	if value < 10 {
		value + '0'
	} else {
		value - 10 + 'a'
	}

# The parsing cases below are a curated strict HTTP/HTTPS subset informed by
# web-platform-tests/url/resources/urltestdata.json at WPT commit
# dc97e7bed3096ac9e0e591ab5fa22e7fb8844ead (BSD-3-Clause).

## HTTP spelling, default port and dot segments canonicalize together.
expect {
	url = Url.parse("HTTP://Example.COM:80/a/../b")?
	Url.to_str(url) == "http://example.com/b"
}

## HTTPS exposes the parsed scheme, host, default port and root path.
expect {
	url = Url.parse("https://example.com:443")?
	actual =
		\\scheme: ${Str.inspect(Url.scheme(url))}
		\\host: ${Str.inspect(Url.host(url))}
		\\port: ${Str.inspect(Url.port(url))}
		\\path: ${Str.inspect(Url.path(url))}
	expected =
		\\scheme: Https
		\\host: "example.com"
		\\port: SchemeDefault
		\\path: "/"
	actual == expected
}

## Dotted IPv4 octets serialize without leading zeroes.
expect {
	url = Url.parse("https://127.000.000.001:8443/")?
	Url.to_str(url) == "https://127.0.0.1:8443/"
}

## An elided IPv6 loopback retains its non-default port.
expect {
	url = Url.parse("http://[::1]:8080/")?
	actual =
		\\host: ${Str.inspect(Url.host(url))}
		\\URL: ${Str.inspect(Url.to_str(url))}
	expected =
		\\host: "0:0:0:0:0:0:0:1"
		\\URL: "http://[0:0:0:0:0:0:0:1]:8080/"
	actual == expected
}

## Unicode outside the authority is percent-encoded.
expect {
	url = Url.parse("https://example.com/café?q=naïve#résumé")?
	Url.to_str(url) == "https://example.com/caf%C3%A9?q=na%C3%AFve#r%C3%A9sum%C3%A9"
}

## Existing percent escapes serialize with uppercase digits.
expect {
	url = Url.parse("https://example.com/%7euser")?
	Url.to_str(url) == "https://example.com/%7Euser"
}

## A bare host has no scheme.
expect Url.parse("example.com") == Err(MissingScheme)

## A scheme without an HTTP-style authority is invalid.
expect Url.parse("mailto:user@example.com") == Err(MissingAuthority)

## An unsupported scheme is reported.
expect Url.parse("ftp://example.com") == Err(UnsupportedScheme("ftp"))

## User information in an authority is rejected.
expect Url.parse("https://user:secret@example.com") == Err(CredentialsNotAllowed)

## A non-ASCII host is rejected.
expect Url.parse("https://münich.example") == Err(InternationalHostUnsupported)

## An empty authority has no host.
expect Url.parse("https://") == Err(EmptyHost)

## A DNS label cannot start with a hyphen.
expect Url.parse("https://-example.com") == Err(InvalidHost("-example.com"))

## Adjacent dots leave an invalid empty DNS label.
expect Url.parse("https://example..com") == Err(InvalidHost("example..com"))

## An IPv4 octet cannot exceed 255.
expect Url.parse("https://127.0.0.256") == Err(InvalidIpv4("127.0.0.256"))

## An IPv4 octet that overflows U64 is an invalid address.
expect {
	host = "127.0.0.99999999999999999999999"
	Url.parse("https://${host}/") == Err(InvalidIpv4(host))
}

## Dotted IPv4 requires four octets.
expect Url.parse("https://127.0.0") == Err(InvalidIpv4("127.0.0"))

## An IPv6 address cannot contain a triple colon.
expect
	match Url.parse("https://[:::1]") {
		Err(InvalidIpv6(_)) => True
		_ => False
	}

## A port must contain decimal digits.
expect Url.parse("https://example.com:wat") == Err(InvalidPort("wat"))

## A run of port digits that overflows U64 is invalid.
expect {
	port = "99999999999999999999999"
	Url.parse("https://example.com:${port}/") == Err(InvalidPort(port))
}

## A long run of leading zeroes still allows an in-range port.
expect {
	url = Url.parse("https://example.com:0000000000000000000000008443/")?
	url.to_str() == "https://example.com:8443/"
}

## A numeric separator is invalid URL port syntax.
expect Url.parse("https://example.com:1_000/") == Err(InvalidPort("1_000"))

## A decimal port above 65535 reports its value.
expect Url.parse("https://example.com:70000") == Err(PortOutOfRange(70000))

## A percent escape must contain hex digits.
expect Url.parse("https://example.com/%zz") == Err(InvalidPercentEncoding(1))

## A raw space is rejected.
expect Url.parse("https://example.com/a b") == Err(InvalidCharacter(' '))

## A backslash is rejected.
expect Url.parse("https://example.com/a\\b") == Err(InvalidCharacter('\\'))

## Empty query and fragment delimiters retain explicit presence.
expect {
	url = Url.parse("https://example.com/?#")?
	actual =
		\\query: ${Str.inspect(Url.query(url))}
		\\fragment: ${Str.inspect(Url.fragment(url))}
	expected =
		\\query: Query("")
		\\fragment: Fragment("")
	actual == expected
}

## Appending escaped path segments and repeated query values preserves their order.
expect {
	url = Url.parse("https://example.com/")?
	with_path = Url.append_path_segments(url, ["a/b", "café"])
	with_first = Url.append_query_param(with_path, { name: "tag", value: "one" })
	built = Url.append_query_param(with_first, { name: "tag", value: "two words" })
	pairs = built.query_pairs()?
	actual =
		\\URL: ${Str.inspect(Url.to_str(built))}
		\\query pairs: ${Str.inspect(pairs)}
	expected =
		\\URL: "https://example.com/a%2Fb/caf%C3%A9?tag=one&tag=two+words"
		\\query pairs: [{ name: "tag", value: "one" }, { name: "tag", value: "two words" }]
	actual == expected
}

## A relative path replaces the previous query and fragment.
expect {
	base = Url.parse("https://example.com/a/b?old=1#old")?
	resolved = Url.resolve(base, "../c?new=2#fresh")?
	Url.to_str(resolved) == "https://example.com/c?new=2#fresh"
}

## A query-only reference keeps the path and replaces the query.
expect {
	base = Url.parse("https://example.com/a/b?old=1#old")?
	resolved = Url.resolve(base, "?new=2")?
	Url.to_str(resolved) == "https://example.com/a/b?new=2"
}

## A fragment-only reference keeps the path and query.
expect {
	base = Url.parse("https://example.com/a/b?old=1")?
	resolved = Url.resolve(base, "#fresh")?
	Url.to_str(resolved) == "https://example.com/a/b?old=1#fresh"
}

## A root-relative reference replaces the entire path.
expect {
	base = Url.parse("https://example.com/a/b")?
	resolved = Url.resolve(base, "/root/./x/../y")?
	Url.to_str(resolved) == "https://example.com/root/y"
}

## Removing the fragment preserves an existing query.
expect {
	url = Url.parse("https://example.com/a?x=1#frag")?
	Url.to_str(Url.without_fragment(url)) == "https://example.com/a?x=1"
}

## A valid quoted URL uses the same canonical form as runtime input.
expect {
	url = Url.from_quote("https://example.com")?
	Url.to_str(url) == "https://example.com/"
}

## Port zero is explicit and a trailing slash survives dot-segment normalization.
expect {
	url = Url.parse("http://localhost:0/a/./b/../../c/")?
	actual =
		\\port: ${Str.inspect(Url.port(url))}
		\\URL: ${Str.inspect(Url.to_str(url))}
	expected =
		\\port: Port(0)
		\\URL: "http://localhost:0/c/"
	actual == expected
}

## The largest valid port remains explicit.
expect {
	url = Url.parse("https://example.com:65535")?
	actual =
		\\port: ${Str.inspect(Url.port(url))}
		\\URL: ${Str.inspect(Url.to_str(url))}
	expected =
		\\port: Port(65535)
		\\URL: "https://example.com:65535/"
	actual == expected
}

## A port delimiter must be followed by digits.
expect Url.parse("https://example.com:") == Err(InvalidPort(""))

## A port just above the limit is out of range.
expect Url.parse("https://example.com:65536") == Err(PortOutOfRange(65536))

## Underscores are invalid in DNS hosts.
expect Url.parse("https://example_com") == Err(InvalidHost("example_com"))

## A trailing DNS dot is rejected.
expect Url.parse("https://example.com.") == Err(InvalidHost("example.com."))

## Full IPv6 groups canonicalize to lowercase without leading zeroes.
expect {
	url = Url.parse("http://[2001:0DB8:0000:0000:0000:ff00:0042:8329]/")?
	actual =
		\\host: ${Str.inspect(Url.host(url))}
		\\URL: ${Str.inspect(Url.to_str(url))}
	expected =
		\\host: "2001:db8:0:0:0:ff00:42:8329"
		\\URL: "http://[2001:db8:0:0:0:ff00:42:8329]/"
	actual == expected
}

## An all-zero IPv6 address expands to eight groups.
expect {
	url = Url.parse("http://[::]/")?
	Url.host(url) == "0:0:0:0:0:0:0:0"
}

## An unelided IPv6 address cannot have seven groups.
expect
	match Url.parse("http://[1:2:3:4:5:6:7]/") {
		Err(InvalidIpv6(_)) => True
		_ => False
	}

## IPv6 rejects more than eight groups.
expect
	match Url.parse("http://[1:2:3:4:5:6:7:8:9]/") {
		Err(InvalidIpv6(_)) => True
		_ => False
	}

## IPv4-mapped IPv6 syntax is outside the supported subset.
expect
	match Url.parse("http://[::ffff:192.0.2.1]/") {
		Err(InvalidIpv6(_)) => True
		_ => False
	}

## Path escapes normalize the case of their hex digits.
expect {
	url = Url.parse("https://example.com/a/%2f/%aa")?
	Url.path(url) == "/a/%2F/%AA"
}

## A trailing percent sign starts an incomplete escape.
expect Url.parse("https://example.com/%") == Err(InvalidPercentEncoding(1))

## A percent escape with one hex digit is truncated.
expect Url.parse("https://example.com/%0") == Err(InvalidPercentEncoding(1))

## Unsafe raw path characters are rejected.
expect Url.parse("https://example.com/<unsafe>") == Err(InvalidCharacter('<'))

## Escapes and literal delimiters stay in their own URL component.
expect {
	url = Url.parse("https://example.com/path?reserved=%23%26/?#fragment/?")?
	actual =
		\\path: ${Str.inspect(Url.path(url))}
		\\query: ${Str.inspect(Url.query(url))}
		\\fragment: ${Str.inspect(Url.fragment(url))}
	expected =
		\\path: "/path"
		\\query: Query("reserved=%23%26/?")
		\\fragment: Fragment("fragment/?")
	actual == expected
}

## Query decoding preserves order, empty values, Unicode and form spaces.
expect {
	url = Url.parse("https://example.com/?name=Roc+Lang&letter=%C3%A9&flag&name=again")?
	Url.query_pairs(url)? == [
		{ name: "name", value: "Roc Lang" },
		{ name: "letter", value: "é" },
		{ name: "flag", value: "" },
		{ name: "name", value: "again" },
	]
}

## An explicitly empty query contains no pairs.
expect {
	url = Url.parse("https://example.com/?")?
	Url.query_pairs(url)? == []
}

## An absent query also contains no pairs.
expect {
	url = Url.parse("https://example.com/")?
	url.query_pairs()? == []
}

## Invalid UTF-8 in a decoded query name is a typed error.
expect {
	url = Url.parse("https://example.com/?valid=1&%FF=value")?
	url.query_pairs() == Err(QueryNotUtf8)
}

## Invalid UTF-8 in a decoded query value is a typed error.
expect {
	url = Url.parse("https://example.com/?name=%C3")?
	url.query_pairs() == Err(QueryNotUtf8)
}

## Appending to an explicitly empty query adds no leading separator.
expect {
	url = Url.parse("https://example.com/?#fragment")?
	url.append_query_param({ name: "a+b", value: "x y" }).to_str() == "https://example.com/?a%2Bb=x+y#fragment"
}

## Appending path segments retains the existing query and fragment.
expect {
	url = Url.parse("https://example.com/base?old=1#frag")?
	appended = Url.append_path_segments(url, ["space here", "?and#"])
	Url.to_str(appended) == "https://example.com/base/space%20here/%3Fand%23?old=1#frag"
}

## Appending an empty list leaves the URL unchanged.
expect {
	url = Url.parse("https://example.com/base")?
	Url.append_path_segments(url, []) == url
}

## Removing a query preserves the fragment.
expect {
	url = Url.parse("https://example.com/path?old=1#frag")?
	Url.to_str(Url.without_query(url)) == "https://example.com/path#frag"
}

## Setting a query canonicalizes Unicode.
expect {
	url = Url.parse("https://example.com/path")?
	changed = Url.with_query(url, "term=café&empty=")?
	Url.to_str(changed) == "https://example.com/path?term=caf%C3%A9&empty="
}

## A query cannot contain a raw fragment delimiter.
expect {
	url = Url.parse("https://example.com/path")?
	Url.with_query(url, "bad#query") == Err(InvalidCharacter('#'))
}

## Removing a fragment leaves the rest unchanged.
expect {
	url = Url.parse("https://example.com/path#old")?
	Url.to_str(Url.without_fragment(url)) == "https://example.com/path"
}

## Setting a fragment preserves the path and escapes Unicode.
expect {
	url = Url.parse("https://example.com/path")?
	changed = Url.with_fragment(url, "résumé/?")?
	Url.to_str(changed) == "https://example.com/path#r%C3%A9sum%C3%A9/?"
}

## A fragment cannot contain a backslash.
expect {
	url = Url.parse("https://example.com/path")?
	Url.with_fragment(url, "bad\\fragment") == Err(InvalidCharacter('\\'))
}

## An empty replacement query keeps the query delimiter.
expect {
	url = Url.parse("https://example.com/path?q=1")?
	url.with_query("")?.to_str() == "https://example.com/path?"
}

## An empty replacement fragment keeps the fragment delimiter.
expect {
	url = Url.parse("https://example.com/path#old")?
	url.with_fragment("")?.to_str() == "https://example.com/path#"
}

## An empty relative reference preserves the query and drops the fragment.
expect {
	base = Url.parse("https://example.com/a/b?old=1#old")?
	resolved = Url.resolve(base, "")?
	Url.to_str(resolved) == "https://example.com/a/b?old=1"
}

## Relative traversal beyond the root stays at the root.
expect {
	base = Url.parse("https://example.com/a/b")?
	resolved = Url.resolve(base, "../../../root")?
	Url.to_str(resolved) == "https://example.com/root"
}

## An absolute reference resolves as its own canonical URL.
expect {
	base = Url.parse("https://example.com/a/b")?
	resolved = Url.resolve(base, "HTTP://Other.EXAMPLE:80/x")?
	Url.to_str(resolved) == "http://other.example/x"
}

## A network-path reference requires an explicit scheme.
expect {
	base = Url.parse("https://example.com/a/b")?
	Url.resolve(base, "//other.example/x") == Err(MissingScheme)
}

## Resolution rejects unsupported absolute schemes.
expect {
	base = Url.parse("https://example.com/a/b")?
	Url.resolve(base, "ftp://other.example/x") == Err(MissingScheme)
}

## An invalid quoted URL explains the required scheme.
expect
	match Url.from_quote("not a url") {
		Err(BadQuotedBytes(message)) => Str.contains(message, "http:// or https://")
		Ok(_) => False
	}

## Inspection uses the canonical URL and identifies the nominal type.
expect {
	url = Url.parse("HTTPS://EXAMPLE.COM:443/a")?
	Str.inspect(url) == "Url(\"https://example.com/a\")"
}

## Canonically equivalent URLs compare and hash identically.
expect {
	stored = Url.parse("HTTPS://EXAMPLE.COM:443/a")?
	lookup = Url.parse("https://example.com/a")?
	actual =
		\\equal: ${Str.inspect(stored == lookup)}
		\\lookup: ${Str.inspect(Dict.single(stored, "found").get(lookup))}
	expected =
		\\equal: True
		\\lookup: Ok("found")
	actual == expected
}

## Generic encoders represent URLs as canonical strings.
expect {
	url : Url
	url = "https://example.com/a?q=roc"
	Json.to_str(url) == "\"https://example.com/a?q=roc\""
}

## Generic parsers validate and canonicalize encoded URL strings.
expect {
	decoded : Url
	decoded = Json.parse("\"HTTPS://EXAMPLE.COM:443/a\"")?
	decoded.to_str() == "https://example.com/a"
}

## The generic parser rejects strings that are not valid URLs.
expect {
	decoded : Try(Url, [InvalidJson(Str)])
	decoded = Json.parse("\"not a url\"")
	decoded == Err(Json.invalid_json({}))
}
