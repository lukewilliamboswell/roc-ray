## Keyboard state and the key constants that name it.
##
## Read a key through the snapshot `App.Input` contains --
## `input.devices.is_key_pressed(KeySpace)` -- rather than through the packed
## bytes. `set_source!` and `set_text!` are the other half: they let a run
## drive its own keyboard, which is what a scripted demo or a headless test
## needs.
##
import Host
import DeviceState

Keys := [].{

	## Named raylib keyboard keys plus a validated backend-specific escape hatch.
	Key := [
		KeyAndroidBack,
		KeyAndroidMenu,
		KeyVolumeUp,
		KeyVolumeDown,
		KeyApostrophe,
		KeyComma,
		KeyMinus,
		KeyPeriod,
		KeySlash,
		Key0,
		Key1,
		Key2,
		Key3,
		Key4,
		Key5,
		Key6,
		Key7,
		Key8,
		Key9,
		KeySemicolon,
		KeyEqual,
		KeyA,
		KeyB,
		KeyC,
		KeyD,
		KeyE,
		KeyF,
		KeyG,
		KeyH,
		KeyI,
		KeyJ,
		KeyK,
		KeyL,
		KeyM,
		KeyN,
		KeyO,
		KeyP,
		KeyQ,
		KeyR,
		KeyS,
		KeyT,
		KeyU,
		KeyV,
		KeyW,
		KeyX,
		KeyY,
		KeyZ,
		KeyLeftBracket,
		KeyBackslash,
		KeyRightBracket,
		KeyGrave,
		KeySpace,
		KeyEscape,
		KeyEnter,
		KeyTab,
		KeyBackspace,
		KeyInsert,
		KeyDelete,
		KeyRight,
		KeyLeft,
		KeyDown,
		KeyUp,
		KeyPageUp,
		KeyPageDown,
		KeyHome,
		KeyEnd,
		KeyCapsLock,
		KeyScrollLock,
		KeyNumLock,
		KeyPrintScreen,
		KeyPause,
		KeyF1,
		KeyF2,
		KeyF3,
		KeyF4,
		KeyF5,
		KeyF6,
		KeyF7,
		KeyF8,
		KeyF9,
		KeyF10,
		KeyF11,
		KeyF12,
		KeyLeftShift,
		KeyLeftControl,
		KeyLeftAlt,
		KeyLeftSuper,
		KeyRightShift,
		KeyRightControl,
		KeyRightAlt,
		KeyRightSuper,
		KeyKbMenu,
		KeyKp0,
		KeyKp1,
		KeyKp2,
		KeyKp3,
		KeyKp4,
		KeyKp5,
		KeyKp6,
		KeyKp7,
		KeyKp8,
		KeyKp9,
		KeyKpDecimal,
		KeyKpDivide,
		KeyKpMultiply,
		KeyKpSubtract,
		KeyKpAdd,
		KeyKpEnter,
		KeyKpEqual,
		Unnamed(KeyCode),
	].{

		## Compare two of these values.
		is_eq : _

		## Hash the key for use in a set or as a dictionary key.
		to_hash : _
	}

	## A validated code in the backend's packed keyboard table.
	KeyCode :: U64.{

		## Compare two validated codes.
		is_eq : _

		## Hash a validated code.
		to_hash : _

		## Resolve the key identified by this validated code.
		to_key : KeyCode -> Key
		to_key = |KeyCode.(code)| decode_key(code)
	}

	## Which key, if any, ends the app. `NoExitKey` disables the behaviour.
	ExitKey := [NoExitKey, ExitKey(Key)].{

		## Compare two of these values.
		# Explicit equality avoids the pinned compiler's derived-equality loop
		# when this type is compared through the public App.ExitKey alias.
		is_eq : ExitKey, ExitKey -> Bool
		is_eq = |a, b| match (a, b) {
			(NoExitKey, NoExitKey) => Bool.True
			(ExitKey(left), ExitKey(right)) => left == right
			_ => Bool.False
		}
	}

	## Flatten an exit key to the raylib key code the host passes to
	## `SetExitKey`. `0` is raylib's `KEY_NULL`, which disables the behaviour.
	## Shared by startup configuration and the runtime `SetExitKey` command so the
	## Validate an exit key before applying it at startup or during a run.
	validate_exit_key : ExitKey -> Try(Host.ExitKeySetting, [InvalidExitKey(U64)])
	validate_exit_key = |setting|
		match setting {
			NoExitKey => Ok(NoExitKey)
			ExitKey(key) => {
				code = key_code(key)
				if (code > 0 and code < DeviceState.key_count) Ok(ExitKey(U64.to_i32_wrap(code))) else Err(InvalidExitKey(code))
			}
		}

	## Name a code from the backend's packed keyboard table.
	## Named keys decode to their tags. Other in-range codes become `Unnamed`.
	from_code : U64 -> Try(Key, [InvalidKeyCode(U64)])
	from_code = |code|
		if (code < DeviceState.key_count) Ok(decode_key(code)) else Err(InvalidKeyCode(code))

	## raylib key code for a key (index into the snapshot key-state list).
	key_code : Key -> U64
	key_code = |key|
		match key {
			KeyAndroidBack => 4
			KeyAndroidMenu => 5
			KeyVolumeUp => 24
			KeyVolumeDown => 25
			KeyApostrophe => 39
			KeyComma => 44
			KeyMinus => 45
			KeyPeriod => 46
			KeySlash => 47
			Key0 => 48
			Key1 => 49
			Key2 => 50
			Key3 => 51
			Key4 => 52
			Key5 => 53
			Key6 => 54
			Key7 => 55
			Key8 => 56
			Key9 => 57
			KeySemicolon => 59
			KeyEqual => 61
			KeyA => 65
			KeyB => 66
			KeyC => 67
			KeyD => 68
			KeyE => 69
			KeyF => 70
			KeyG => 71
			KeyH => 72
			KeyI => 73
			KeyJ => 74
			KeyK => 75
			KeyL => 76
			KeyM => 77
			KeyN => 78
			KeyO => 79
			KeyP => 80
			KeyQ => 81
			KeyR => 82
			KeyS => 83
			KeyT => 84
			KeyU => 85
			KeyV => 86
			KeyW => 87
			KeyX => 88
			KeyY => 89
			KeyZ => 90
			KeyLeftBracket => 91
			KeyBackslash => 92
			KeyRightBracket => 93
			KeyGrave => 96
			KeySpace => 32
			KeyEscape => 256
			KeyEnter => 257
			KeyTab => 258
			KeyBackspace => 259
			KeyInsert => 260
			KeyDelete => 261
			KeyRight => 262
			KeyLeft => 263
			KeyDown => 264
			KeyUp => 265
			KeyPageUp => 266
			KeyPageDown => 267
			KeyHome => 268
			KeyEnd => 269
			KeyCapsLock => 280
			KeyScrollLock => 281
			KeyNumLock => 282
			KeyPrintScreen => 283
			KeyPause => 284
			KeyF1 => 290
			KeyF2 => 291
			KeyF3 => 292
			KeyF4 => 293
			KeyF5 => 294
			KeyF6 => 295
			KeyF7 => 296
			KeyF8 => 297
			KeyF9 => 298
			KeyF10 => 299
			KeyF11 => 300
			KeyF12 => 301
			KeyKp0 => 320
			KeyKp1 => 321
			KeyKp2 => 322
			KeyKp3 => 323
			KeyKp4 => 324
			KeyKp5 => 325
			KeyKp6 => 326
			KeyKp7 => 327
			KeyKp8 => 328
			KeyKp9 => 329
			KeyKpDecimal => 330
			KeyKpDivide => 331
			KeyKpMultiply => 332
			KeyKpSubtract => 333
			KeyKpAdd => 334
			KeyKpEnter => 335
			KeyKpEqual => 336
			KeyLeftShift => 340
			KeyLeftControl => 341
			KeyLeftAlt => 342
			KeyLeftSuper => 343
			KeyRightShift => 344
			KeyRightControl => 345
			KeyRightAlt => 346
			KeyRightSuper => 347
			KeyKbMenu => 348
			Unnamed(KeyCode.(code)) => code
		}

	## Each named key round-trips through its native key code.
	expect List.all(every_key, |key| from_code(key_code(key)) == Ok(key))

	## A raw key can be used as a dictionary key.
	expect {
		key : Key
		key = from_code(7) ?? crash "expected a valid unnamed key"
		Dict.single(key, "raw key").get(key) == Ok("raw key")
	}

	## A has the expected native key code.
	expect key_code(KeyA) == 65

	## Escape has the expected native key code.
	expect key_code(KeyEscape) == 256

	## Left Shift has the expected native key code.
	expect key_code(KeyLeftShift) == 340

	## The Right Arrow code decodes to its named key.
	expect from_code(262) == Ok(KeyRight)

	## The A code decodes to its named key.
	expect from_code(65) == Ok(KeyA)

	## Code zero has no named key.
	expect match from_code(0) {
		Ok(Unnamed(_)) => True
		_ => False
	}

	## The keyboard menu key survives a code round trip.
	expect from_code(key_code(KeyKbMenu)) == Ok(KeyKbMenu)

	## An unnamed key survives a code round trip.
	expect {
		key = from_code(7) ?? crash "expected a valid unnamed key"
		key_code(key) == 7
	}

	## A code beyond the table is refused.
	expect from_code(DeviceState.key_count) == Err(InvalidKeyCode(DeviceState.key_count))

	## Set which key ends the app.
	##
	## `NoExitKey` stops any key from ending it; `App.Config` defaults to
	## `ExitKey(KeyEscape)`. The exit key ends the app directly, before
	## `update!` sees the press, whatever `App.Config.close_request`
	## chose. The window's close button follows `close_request` and is
	## unaffected by this.
	##
	## A raw code outside the key table, or zero, returns `InvalidExitKey`
	## with that code. Use `NoExitKey` to disable the exit key.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	set_exit_key! : ExitKey => Try({}, [InvalidExitKey(U64)])
	set_exit_key! = |setting| {
		validated = validate_exit_key(setting)?
		Host.keys_set_exit_key!(validated)
		Ok({})
	}

	## A named exit key carries its validated native code.
	expect validate_exit_key(ExitKey(KeyEscape)) == Ok(ExitKey(256))

	## A disabled exit key retains a distinct tag.
	expect validate_exit_key(NoExitKey) == Ok(NoExitKey)

	## Code zero cannot be used as an active exit key.
	expect {
		key = from_code(0) ?? crash "expected a valid unnamed key"
		validate_exit_key(ExitKey(key)) == Err(InvalidExitKey(0))
	}

	## Where keyboard state comes from: the hardware, or a script.
	##
	## `Virtual` supplies the complete set of held keys for the next host cycle.
	## The host derives transitions the same way for both sources. A key added
	## since the previous input is pressed, and a removed key is released. Hardware
	## edges are shut out entirely while a script is the source.
	Source : [Hardware, Virtual(List(Key))]

	## A scripted source holding exactly these keys down.
	##
	## `Keys.holding([])` is a scripted keyboard with nothing held, which is not
	## the same as `Hardware`: it keeps the real keyboard shut out.
	holding : List(Key) -> Source
	holding = |keys| Virtual(keys)

	## A script can hold exactly Space.
	expect Keys.holding([KeySpace]) == Virtual([KeySpace])

	## A script with no held keys stays distinct from hardware.
	expect Keys.holding([]) != Hardware

	## Hand keyboard state to a scripted source, or back to the hardware keyboard.
	##
	## Scripted and hardware keys both reach `input.devices`. Its
	## `is_key_pressed` method reads edges from either source, so recorded
	## demos and headless tests exercise the same input path.
	##
	## The source installed on one cycle is what the host samples for the next,
	## the same way `Mouse.set_source!` places the pointer.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	##
	## ```roc
	## Keys.set_source!(Keys.holding([KeyRight]))
	## ```
	set_source! : Source => {}
	set_source! = |source|
		match source {
			Hardware => Host.capture_set_virtual_keys!({ active: Bool.False, keys: [] })
			Virtual(keys) => Host.capture_set_virtual_keys!({ active: Bool.True, keys: List.map(keys, key_code) })
		}

	## Enter text on the next host cycle as though it had been typed.
	##
	## Text is a separate channel from key state: it follows the active keyboard
	## layout, so a scripted key code cannot produce it and this cannot produce
	## key state. An app that reads both wants `Keys.set_source!` as well.
	##
	## Text arrives once on the next cycle in `input.devices.text_input`.
	## Each input holds up to 32 Unicode scalars as UTF-8.
	## The host discards excess text.
	## `text_input_status` reports `Overflowed` for scripted and hardware input.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	##
	## ```roc
	## Keys.set_text!("hello")
	## ```
	set_text! : Str => {}
	set_text! = |text| Host.capture_set_virtual_text!(text)
}

every_key : List(Keys.Key)
every_key = [
	KeyAndroidBack,
	KeyAndroidMenu,
	KeyVolumeUp,
	KeyVolumeDown,
	KeyApostrophe,
	KeyComma,
	KeyMinus,
	KeyPeriod,
	KeySlash,
	Key0,
	Key1,
	Key2,
	Key3,
	Key4,
	Key5,
	Key6,
	Key7,
	Key8,
	Key9,
	KeySemicolon,
	KeyEqual,
	KeyA,
	KeyB,
	KeyC,
	KeyD,
	KeyE,
	KeyF,
	KeyG,
	KeyH,
	KeyI,
	KeyJ,
	KeyK,
	KeyL,
	KeyM,
	KeyN,
	KeyO,
	KeyP,
	KeyQ,
	KeyR,
	KeyS,
	KeyT,
	KeyU,
	KeyV,
	KeyW,
	KeyX,
	KeyY,
	KeyZ,
	KeyLeftBracket,
	KeyBackslash,
	KeyRightBracket,
	KeyGrave,
	KeySpace,
	KeyEscape,
	KeyEnter,
	KeyTab,
	KeyBackspace,
	KeyInsert,
	KeyDelete,
	KeyRight,
	KeyLeft,
	KeyDown,
	KeyUp,
	KeyPageUp,
	KeyPageDown,
	KeyHome,
	KeyEnd,
	KeyCapsLock,
	KeyScrollLock,
	KeyNumLock,
	KeyPrintScreen,
	KeyPause,
	KeyF1,
	KeyF2,
	KeyF3,
	KeyF4,
	KeyF5,
	KeyF6,
	KeyF7,
	KeyF8,
	KeyF9,
	KeyF10,
	KeyF11,
	KeyF12,
	KeyKp0,
	KeyKp1,
	KeyKp2,
	KeyKp3,
	KeyKp4,
	KeyKp5,
	KeyKp6,
	KeyKp7,
	KeyKp8,
	KeyKp9,
	KeyKpDecimal,
	KeyKpDivide,
	KeyKpMultiply,
	KeyKpSubtract,
	KeyKpAdd,
	KeyKpEnter,
	KeyKpEqual,
	KeyLeftShift,
	KeyLeftControl,
	KeyLeftAlt,
	KeyLeftSuper,
	KeyRightShift,
	KeyRightControl,
	KeyRightAlt,
	KeyRightSuper,
	KeyKbMenu,
]

## Resolve a code already validated by the platform or native keyboard sampler.
decode_key : U64 -> Keys.Key
decode_key = |code|
	match code {
		4 => KeyAndroidBack
		5 => KeyAndroidMenu
		24 => KeyVolumeUp
		25 => KeyVolumeDown
		32 => KeySpace
		39 => KeyApostrophe
		44 => KeyComma
		45 => KeyMinus
		46 => KeyPeriod
		47 => KeySlash
		48 => Key0
		49 => Key1
		50 => Key2
		51 => Key3
		52 => Key4
		53 => Key5
		54 => Key6
		55 => Key7
		56 => Key8
		57 => Key9
		59 => KeySemicolon
		61 => KeyEqual
		65 => KeyA
		66 => KeyB
		67 => KeyC
		68 => KeyD
		69 => KeyE
		70 => KeyF
		71 => KeyG
		72 => KeyH
		73 => KeyI
		74 => KeyJ
		75 => KeyK
		76 => KeyL
		77 => KeyM
		78 => KeyN
		79 => KeyO
		80 => KeyP
		81 => KeyQ
		82 => KeyR
		83 => KeyS
		84 => KeyT
		85 => KeyU
		86 => KeyV
		87 => KeyW
		88 => KeyX
		89 => KeyY
		90 => KeyZ
		91 => KeyLeftBracket
		92 => KeyBackslash
		93 => KeyRightBracket
		96 => KeyGrave
		256 => KeyEscape
		257 => KeyEnter
		258 => KeyTab
		259 => KeyBackspace
		260 => KeyInsert
		261 => KeyDelete
		262 => KeyRight
		263 => KeyLeft
		264 => KeyDown
		265 => KeyUp
		266 => KeyPageUp
		267 => KeyPageDown
		268 => KeyHome
		269 => KeyEnd
		280 => KeyCapsLock
		281 => KeyScrollLock
		282 => KeyNumLock
		283 => KeyPrintScreen
		284 => KeyPause
		290 => KeyF1
		291 => KeyF2
		292 => KeyF3
		293 => KeyF4
		294 => KeyF5
		295 => KeyF6
		296 => KeyF7
		297 => KeyF8
		298 => KeyF9
		299 => KeyF10
		300 => KeyF11
		301 => KeyF12
		320 => KeyKp0
		321 => KeyKp1
		322 => KeyKp2
		323 => KeyKp3
		324 => KeyKp4
		325 => KeyKp5
		326 => KeyKp6
		327 => KeyKp7
		328 => KeyKp8
		329 => KeyKp9
		330 => KeyKpDecimal
		331 => KeyKpDivide
		332 => KeyKpMultiply
		333 => KeyKpSubtract
		334 => KeyKpAdd
		335 => KeyKpEnter
		336 => KeyKpEqual
		340 => KeyLeftShift
		341 => KeyLeftControl
		342 => KeyLeftAlt
		343 => KeyLeftSuper
		344 => KeyRightShift
		345 => KeyRightControl
		346 => KeyRightAlt
		347 => KeyRightSuper
		348 => KeyKbMenu
		_ => Unnamed(Keys.KeyCode.(code))
	}
