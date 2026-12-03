## Dimensions shared by the cabinet, ball rules, and window.
Court := [].{
	window : { width : I32, height : I32 }
	window = { width: 800, height: 600 }
	width = I32.to_f32(window.width)
	height = I32.to_f32(window.height)
	hud_line = 58.F32
}
