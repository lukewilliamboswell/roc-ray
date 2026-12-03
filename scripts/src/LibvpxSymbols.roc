## Check the internal symbols reported by a libvpx archive's symbol reader.
LibvpxSymbols := [].{

	## Read the symbols that must resolve inside the archive.
	parse : Str -> Set(Str)
	parse = |output| {
		output.replace_each("\t", " ").split_on("\n").fold(
			Set.empty(),
			|found, line| {
				name = match line.trim().split_last(" ") {
					Ok({ after, .. }) => undecorate(after)
					Err(NotFound) => undecorate(line.trim())
				}
				# The arm64 dispatch tables also reference this helper outside the codec prefixes.
				if name.starts_with("vpx_") or name.starts_with("vp8_") or name == "arm_cpu_caps" {
					found.insert(name)
				} else {
					found
				}
			},
		)
	}

	## Report whether every internal reference is defined by some archive member.
	check : Str, Set(Str), Set(Str) -> Try(Str, Str)
	check = |relative, defined, undefined| {
		if defined.is_empty() {
			return Err("${relative}: no libvpx symbols found at all -- nm read the archive but produced nothing, so this check is not actually checking anything")
		}
		missing = List.from_iter(undefined.iter()).keep_if(|name| !defined.contains(name))
		if missing.is_empty() {
			Ok("ok   ${relative} (${defined.len().to_str()} libvpx symbols, all resolved)")
		} else {
			preview = missing.sort_with(|a, b| by_bytes(a.to_utf8(), b.to_utf8())).take_first(8)
			Err("${relative}: ${missing.len().to_str()} libvpx symbols nothing defines: ${Str.join_with(preview, ", ")}")
		}
	}
}

# Mach-O adds leading underscores to C symbols.
undecorate : Str -> Str
undecorate = |name| if (name.starts_with("_")) undecorate(name.drop_prefix("_")) else name

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as rest_a], [y, .. as rest_b]) => if (x < y) Before else if (x > y) After else by_bytes(rest_a, rest_b)
	}

## A real reader may use tabs, end lines with CRLF, and decorate Mach-O names.
expect LibvpxSymbols.parse("member: T\t__vpx_encode\r\nmember: T _vp8_pack \nmember: T arm_cpu_caps\nmember: U _memcpy\nmember: T vpx_encode\n")
	== Set.empty().insert("vpx_encode").insert("vp8_pack").insert("arm_cpu_caps")

## A reader that returned only unrelated symbols did not verify the archive.
expect LibvpxSymbols.check("libvpx.a", LibvpxSymbols.parse("T _memcpy"), LibvpxSymbols.parse("U arm_cpu_caps"))
	== Err("libvpx.a: no libvpx symbols found at all -- nm read the archive but produced nothing, so this check is not actually checking anything")

## Report all unresolved references in the count and only the first eight in byte order.
expect LibvpxSymbols.check(
	"libvpx.a",
	LibvpxSymbols.parse("T vpx_ok"),
	LibvpxSymbols.parse("U vpx_j\nU vpx_i\nU vpx_h\nU vpx_g\nU vpx_f\nU vpx_e\nU vpx_d\nU vpx_c\nU vpx_b\nU vpx_a\nU vpx_ok\nU arm_cpu_caps"),
) == Err("libvpx.a: 11 libvpx symbols nothing defines: arm_cpu_caps, vpx_a, vpx_b, vpx_c, vpx_d, vpx_e, vpx_f, vpx_g")
