app [target] { star: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/0.9.0/H3eSzfPVYWLuu72sYBELu47Au5orUA34FBPBfeW88qaX.tar.zst" }

import star.Fuzz
import Url

max_bytes : U64
max_bytes = 256

base : Url
base = "https://example.test/base/index?view=summary"

## Accepted URLs serialize as stable ASCII and parse to the same value.
check_canonical : Try(Url, Url.ParseError) -> {}
check_canonical = |result|
	match result {
		Ok(url) => {
			canonical = url.to_str()
			if !canonical.to_utf8().all(|byte| byte < 128) {
				crash "A canonical URL must be ASCII"
			}
			match Url.parse(canonical) {
				Ok(reparsed) if reparsed == url and reparsed.to_str() == canonical => {}
				_ => crash "A canonical URL must round-trip through Url.parse"
			}
		}
		Err(_) => {}
	}

## Check direct parsing, parsing with an established authority, and resolution.
check_url : List(U8) -> Fuzz.Outcome
check_url = |bytes| {
	if bytes.len() > max_bytes {
		return Fuzz.reject
	}
	match Str.from_utf8(bytes) {
		Ok(text) => {
			check_canonical(Url.parse(text))
			check_canonical(Url.parse("https://example.test/${text}"))
			check_canonical(base.resolve(text))
			Fuzz.keep
		}
		Err(_) => Fuzz.reject
	}
}

target = Fuzz.target_with({
	name: "url-canonical-round-trip",
	examples: [
		Fuzz.example({ name: "absolute URL", revision: "1", make: || "https://example.test:443/a/../b?q=roc#top".to_utf8() }),
		Fuzz.example({ name: "IPv6 URL", revision: "1", make: || "http://[::1]:8080/item".to_utf8() }),
		Fuzz.example({ name: "relative UTF-8 path", revision: "1", make: || "../café?view=short".to_utf8() }),
	],
	generator: Fuzz.list(Fuzz.u8, max_bytes),
	test: check_url,
	show: Str.inspect,
})
