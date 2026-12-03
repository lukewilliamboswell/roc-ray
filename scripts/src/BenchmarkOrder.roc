## Match the benchmark's original seeded order, including the stream consumed
## by warmups. Python's Random uses MT19937 with its array-seeding routine.
BenchmarkOrder := [].{
	State : { words : List(U32), cursor : U64 }

	seeded : I128 -> State
	seeded = |seed| {
		magnitude = if (seed < 0) (0.U128).minus_wrap(seed.to_u128_wrap()) else seed.to_u128_wrap()
		key = seed_words(magnitude, [])
		var $words = [19650218.U32]
		var $word = 1.U64
		while $word < 624 {
			previous = get($words, $word - 1)
			value = scramble(previous).times_wrap(1812433253).plus_wrap($word.to_u32_wrap())
			$words = $words.append(value)
			$word = $word + 1
		}
		var $i = 1.U64
		var $j = 0.U64
		var $step = 0.U64
		while $step < 624 {
			previous = get($words, $i - 1)
			value = get($words, $i).bitwise_xor(scramble(previous).times_wrap(1664525))
			mixed = value.plus_wrap(get(key, $j)).plus_wrap($j.to_u32_wrap())
			$words = put($words, $i, mixed)
			($words, $i) = advance($words, $i)
			$j = ($j + 1) % key.len()
			$step = $step + 1
		}
		$step = 0
		while $step < 623 {
			previous = get($words, $i - 1)
			value = get($words, $i).bitwise_xor(scramble(previous).times_wrap(1566083941))
			$words = put($words, $i, value.minus_wrap($i.to_u32_wrap()))
			($words, $i) = advance($words, $i)
			$step = $step + 1
		}
		{ words: put($words, 0, 0x8000_0000), cursor: 624 }
	}

	shuffle : State, List(item) -> (State, List(item))
	shuffle = |state, items| {
		var $next = state
		var $order = items
		var $remaining = items.len()
		while $remaining > 1 {
			($next, selected) = below($next, $remaining)
			$order = $order.swap($remaining - 1, selected) ?? crash "Benchmark shuffle index outside sample order"
			$remaining = $remaining - 1
		}
		($next, $order)
	}
}

seed_words : U128, List(U32) -> List(U32)
seed_words = |remaining, words| {
	next = words.append(remaining.to_u32_wrap())
	rest = remaining.shr_wrap(32)
	if (rest == 0) next else seed_words(rest, next)
}

scramble : U32 -> U32
scramble = |word| word.bitwise_xor(word.shr_wrap(30))

get : List(U32), U64 -> U32
get = |words, index| words.get(index) ?? crash "Benchmark random word index out of bounds"

put : List(U32), U64, U32 -> List(U32)
put = |words, index, value| words.set(index, value) ?? crash "Benchmark random word index out of bounds"

advance : List(U32), U64 -> (List(U32), U64)
advance = |words, index|
	if (index == 623) (put(words, 0, get(words, 623)), 1) else (words, index + 1)

twist : List(U32) -> List(U32)
twist = |source| {
	var $words = source
	var $index = 0.U64
	while $index < 624 {
		high = get($words, $index).bitwise_and(0x8000_0000)
		low = get($words, ($index + 1) % 624).bitwise_and(0x7FFF_FFFF)
		word = high.bitwise_or(low)
		tweak = if (word.bitwise_and(1) == 0) 0 else 0x9908_B0DF
		mixed = get($words, ($index + 397) % 624).bitwise_xor(word.shr_wrap(1)).bitwise_xor(tweak)
		$words = put($words, $index, mixed)
		$index = $index + 1
	}
	$words
}

draw : BenchmarkOrder.State -> (BenchmarkOrder.State, U32)
draw = |state| {
	current = if (state.cursor == 624) { words: twist(state.words), cursor: 0 } else state
	word = get(current.words, current.cursor)
	first = word.bitwise_xor(word.shr_wrap(11))
	second = first.bitwise_xor(first.shl_wrap(7).bitwise_and(0x9D2C_5680))
	third = second.bitwise_xor(second.shl_wrap(15).bitwise_and(0xEFC6_0000))
	({ ..current, cursor: current.cursor + 1 }, third.bitwise_xor(third.shr_wrap(18)))
}

bit_width : U64, U8 -> U8
bit_width = |left, bits| if (left == 0) bits else bit_width(left.shr_wrap(1), bits + 1)

below : BenchmarkOrder.State, U64 -> (BenchmarkOrder.State, U64)
below = |state, limit| {
	width = bit_width(limit, 0)
	(next, number) = draw(state)
	# There are five modes. The wider case also lets this work for any list
	# whose index does not fit in a single word.
	(final, candidate) =
		if width <= 32 {
			(next, number.shr_wrap(32 - width).to_u64())
		} else {
			(after, high) = draw(next)
			(after, high.shr_wrap(64 - width).to_u64().shl_wrap(32).bitwise_or(number.to_u64()))
		}
	if (candidate < limit) (final, candidate) else below(final, limit)
}

## Warmups consume the same first draw as Python before the first sample.
expect {
	items = [0, 1, 2, 3, 4]
	(next, warmup) = BenchmarkOrder.shuffle(BenchmarkOrder.seeded(178), items)
	(after, first) = BenchmarkOrder.shuffle(next, items)
	(_, second) = BenchmarkOrder.shuffle(after, items)
	warmup == [1, 4, 2, 3, 0] and first == [4, 0, 1, 3, 2] and second == [1, 2, 4, 3, 0]
}

## Python uses the integer magnitude, including bits from the second seed word.
expect {
	items = [0, 1, 2, 3, 4]
	(_, negative) = BenchmarkOrder.shuffle(BenchmarkOrder.seeded(-178), items)
	(_, wide) = BenchmarkOrder.shuffle(BenchmarkOrder.seeded(18446744073709551615), items)
	negative == [1, 4, 2, 3, 0] and wide == [2, 4, 3, 1, 0]
}

## Preserve the seeded stream after shuffles consume the first 624 random words.
expect {
	items = [0, 1, 2, 3, 4]
	var $rng = BenchmarkOrder.seeded(178)
	var $order = []
	var $count = 0.U64
	while $count < 201 {
		($rng, $order) = BenchmarkOrder.shuffle($rng, items)
		$count = $count + 1
	}
	$order == [0, 2, 1, 3, 4]
}
