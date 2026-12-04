## RGBA colors.
##
## Channels are 8-bit sRGB values. Alpha is `0` for transparent and `255` for
## fully opaque. A color is a plain value: build one, keep it in the model, and
## pass it to any drawing call.
##
## The named constants cover the common cases, `from_hex_rgb` reads the form a
## designer usually gives you, and `with_alpha` makes any of them translucent.
##
## ```roc
## accent = Color.from_hex_rgb(0x2f80ed)
## glow = Color.with_alpha(accent, 100)
## ```
Color := [].{

	## An 8-bit sRGB color with alpha.
	Rgba := {
		r : U8,
		g : U8,
		b : U8,
		a : U8,
	}.{

		## Encode this color as one semantic leaf for formats that support colors.
		## Shader uniform records use this to upload one normalized `vec4` rather
		## than traversing the four byte channels as separate fields.
		encoder_for : encoding -> (Rgba, state -> Try(state, err))
			where [
				encoding.encode_color : Rgba, state -> Try(state, err),
			]
		encoder_for = |_encoding| {
			Encoding : encoding

			|color, state| Encoding.encode_color(color, state)
		}

		## Compare all four color channels for equality.
		is_eq : _
	}

	## Construct a color from red, green, blue, and alpha channels.
	rgba : U8, U8, U8, U8 -> Rgba
	rgba = |r, g, b, a| { r, g, b, a }

	## Construct an opaque color from red, green, and blue channels.
	rgb : U8, U8, U8 -> Rgba
	rgb = |r, g, b| Color.rgba(r, g, b, 255)

	## Return a copy with a new alpha channel.
	with_alpha : Rgba, U8 -> Rgba
	with_alpha = |color, a| { r: color.r, g: color.g, b: color.b, a }

	## Decode `0xRRGGBB` into an opaque color.
	from_hex_rgb : U32 -> Rgba
	from_hex_rgb = |hex| {
		r = ((hex // 0x10000) % 0x100).to_u8_wrap()
		g = ((hex // 0x100) % 0x100).to_u8_wrap()
		b = (hex % 0x100).to_u8_wrap()
		Color.rgba(r, g, b, 255)
	}

	## Decode `0xRRGGBBAA` into a color.
	from_hex_rgba : U32 -> Rgba
	from_hex_rgba = |hex| {
		r = ((hex // 0x1000000) % 0x100).to_u8_wrap()
		g = ((hex // 0x10000) % 0x100).to_u8_wrap()
		b = ((hex // 0x100) % 0x100).to_u8_wrap()
		a = (hex % 0x100).to_u8_wrap()
		Color.rgba(r, g, b, a)
	}

	## Fully transparent black.
	transparent : Rgba
	transparent = Color.rgba(0, 0, 0, 0)

	## Black.
	black : Rgba
	black = Color.rgb(0, 0, 0)

	## Raylib's standard blue.
	blue : Rgba
	blue = Color.rgb(0, 121, 241)

	## Raylib's standard dark gray.
	dark_gray : Rgba
	dark_gray = Color.rgb(80, 80, 80)

	## Raylib's standard gray.
	gray : Rgba
	gray = Color.rgb(130, 130, 130)

	## Raylib's standard green.
	green : Rgba
	green = Color.rgb(0, 228, 48)

	## Raylib's standard light gray.
	light_gray : Rgba
	light_gray = Color.rgb(200, 200, 200)

	## Raylib's standard orange.
	orange : Rgba
	orange = Color.rgb(255, 161, 0)

	## Raylib's standard pink.
	pink : Rgba
	pink = Color.rgb(255, 109, 194)

	## Raylib's standard purple.
	purple : Rgba
	purple = Color.rgb(200, 122, 255)

	## Raylib's warm off-white background color.
	ray_white : Rgba
	ray_white = Color.rgb(245, 245, 245)

	## Raylib's standard red.
	red : Rgba
	red = Color.rgb(230, 41, 55)

	## White.
	white : Rgba
	white = Color.rgb(255, 255, 255)

	## Raylib's standard yellow.
	yellow : Rgba
	yellow = Color.rgb(253, 249, 0)
}

## RGB construction supplies fully opaque alpha.
expect Color.rgb(1, 2, 3) == Color.rgba(1, 2, 3, 255)

## Hex RGB decodes each byte in channel order.
expect Color.from_hex_rgb(0x0079F1) == Color.blue

## Hex RGBA decodes the final byte as alpha.
expect Color.from_hex_rgba(0xFFFFFF00) == Color.with_alpha(Color.white, 0)

## Replacing alpha uses the supplied alpha channel.
expect Color.with_alpha(Color.white, 55).a == 55

## Transparent is black with zero alpha.
expect Color.transparent == Color.rgba(0, 0, 0, 0)
