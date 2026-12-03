import ApiDocsRepr

## Numeric formatting for Observatory reports, using the capture's nanoseconds.
ObservatoryMath := [].{
	percentile : List(I128), F64 -> F64
	percentile = |values, fraction| {
		if values.is_empty() {
			return 0.0
		}
		ordered = values.sort()
		position = (ordered.len() - 1).to_f64() * fraction
		lower = position.to_u64_wrap()
		below = ordered.get(lower) ?? crash "Observatory percentile index outside the sorted sample"
		offset = position - lower.to_f64()
		if offset == 0.0 {
			below.to_f64()
		} else {
			above = ordered.get(lower + 1) ?? crash "Observatory percentile interval outside the sorted sample"
			below.to_f64() + (above - below).to_f64() * offset
		}
	}

	ms : I64 -> Str
	ms = |ns| millis(ns.to_f64())

	millis : F64 -> Str
	millis = |ns| fixed(ns / 1_000_000.0, Three)

	fixed : F64, [Whole, One, Three] -> Str
	fixed = |value, places| {
		sign = if (value < 0.0) "-" else ""
		scale = match places {
			Whole => 1
			One => 10
			Three => 1000
		}
		sample = rounded_scaled(value, scale)
		whole = (sample / scale.to_u128()).to_str()
		digits = (sample % scale.to_u128()).to_str()
		match places {
			Whole => "${sign}${whole}"
			One => "${sign}${whole}.${digits}"
			Three => {
				padded = match digits.count_utf8_bytes() {
					1 => "00${digits}"
					2 => "0${digits}"
					_ => digits
				}
				"${sign}${whole}.${padded}"
			}
		}
	}

	quote : ApiDocsRepr.Nonprinting, Str -> Str
	quote = |ranges, text| ApiDocsRepr.prefix(ranges, { text, limit: text.count_utf8_bytes() })
}

# Format a binary64 value to fixed decimal places using round-to-nearest-even.
# Scaling the significand as an integer avoids a second floating-point
# rounding near a decimal midpoint. Subnormal values always round to zero.
rounded_scaled : F64, U64 -> U128
rounded_scaled = |ms, scale| {
	bits = ms.to_bits()
	biased_exponent = bits.shr_wrap(52).bitwise_and(0x7FF)
	if biased_exponent == 0 {
		return 0
	}
	significand = bits.bitwise_and(0x000F_FFFF_FFFF_FFFF).bitwise_or(0x0010_0000_0000_0000) * scale
	if biased_exponent >= 1075 {
		return significand.to_u128().shl_wrap((biased_exponent - 1075).to_u8_wrap())
	}
	shift = 1075 - biased_exponent
	if shift >= 64 {
		return 0
	}
	places = significand.shr_wrap(shift.to_u8_wrap())
	half = U64.shl_wrap(1, (shift - 1).to_u8_wrap())
	remainder = significand.bitwise_and(2 * half - 1)
	rounded = if (remainder > half or (remainder == half and places % 2 == 1)) places + 1 else places
	rounded.to_u128()
}

## Order and interpolate the measured values, including samples far apart.
expect ObservatoryMath.percentile([19, 7, 4, 3], 0.5) == 5.5

## Keep three decimal places and agree with binary64 rounding at a half.
expect [500, 1500, 2500, 62500, 187500, -400].map(ObservatoryMath.ms) == ["0.001", "0.002", "0.003", "0.062", "0.188", "-0.000"]
