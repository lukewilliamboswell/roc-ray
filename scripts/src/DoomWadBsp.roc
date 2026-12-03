import DoomWadMap

## Clip the classic BSP into the convex polygons used by the E1M1 renderer.
DoomWadBsp := [].{
	Bounds : { min_x : I64, min_y : I64, max_x : I64, max_y : I64 }
	Point : { x : I128, y : I128, weight : I128 }
	Polygon : { subsector : U64, sector : U64, points : List(Point) }
	Cells : { bounds : Bounds, polygons : List(Polygon) }

	build : DoomWadMap.Map -> Try(Cells, Str)
	build = |map| {
		first = map.vertices.first() ? |_| "map has no vertices"
		bounds = map.vertices.fold(
			{ min_x: first.x, min_y: first.y, max_x: first.x, max_y: first.y },
			|acc, vertex| {
				min_x: acc.min_x.min(vertex.x),
				min_y: acc.min_y.min(vertex.y),
				max_x: acc.max_x.max(vertex.x),
				max_y: acc.max_y.max(vertex.y),
			},
		)
		if bounds.min_x >= bounds.max_x or bounds.min_y >= bounds.max_y {
			return Err("map vertex bounds are degenerate")
		}
		if map.nodes.is_empty() {
			return Err("map has no BSP root node")
		}
		initial = [
			point(bounds.min_x, bounds.min_y),
			point(bounds.max_x, bounds.min_y),
			point(bounds.max_x, bounds.max_y),
			point(bounds.min_x, bounds.max_y),
		]
		var $remaining = [(NodeIndex(map.nodes.len() - 1), initial)]
		var $visited = Set.empty()
		var $leaves = Dict.empty()
		while match $remaining.first() {
			Ok(_) => True
			Err(_) => False
		} {
			(branch, polygon) = $remaining.first() ?? crash "BSP work list is empty"
			$remaining = $remaining.drop_first(1)
			match branch {
				SubsectorIndex(index) => {
					if index >= map.subsectors.len() {
						return Err("BSP subsector index ${index.to_str()} is out of range")
					}
					if $leaves.contains(index) {
						return Err("BSP reaches subsector ${index.to_str()} more than once")
					}
					$leaves = $leaves.insert(index, polygon)
				}
				NodeIndex(index) => {
					if $visited.contains(index) {
						return Err("BSP reaches node ${index.to_str()} more than once")
					}
					node = map.nodes.get(index) ? |_| "BSP node index ${index.to_str()} is out of range"
					if node.dx == 0 and node.dy == 0 {
						return Err("BSP node ${index.to_str()} has a zero partition vector")
					}
					$visited = $visited.insert(index)
					right = clip(polygon, node, True)?
					left = clip(polygon, node, False)?
					$remaining = [(node.right_child, right), (node.left_child, left)].concat($remaining)
				}
			}
		}
		if $leaves.len() != map.subsectors.len() {
			return Err("BSP subsector coverage mismatch")
		}
		if $visited.len() != map.nodes.len() {
			return Err("BSP node coverage mismatch")
		}
		var $polygons = []
		var $subsector = 0.U64
		for record in map.subsectors {
			polygon = $leaves.get($subsector) ? |_| "BSP subsector coverage mismatch"
			if polygon.len() < 3 {
				return Err("subsector ${$subsector.to_str()} clips to fewer than three points")
			}
			positive = strictly_convex(polygon)?
			if !positive {
				return Err("subsector ${$subsector.to_str()} polygon is degenerate, clockwise, or non-convex")
			}
			sector = subsector_sector(map, record, $subsector)?
			$polygons = $polygons.append({ subsector: $subsector, sector, points: polygon })
			$subsector = $subsector + 1
		}
		Ok({ bounds, polygons: $polygons })
	}

	## Round a projected coordinate to the generator's nine decimal places.
	coordinate : I128, I128 -> Str
	coordinate = |numerator, weight| {
		if numerator % weight == 0 {
			return (numerator / weight).to_str()
		}
		negative = numerator < 0
		magnitude = abs(numerator) * 1_000_000_000
		whole = magnitude / weight
		remainder = magnitude % weight
		up = remainder * 2 > weight or (remainder * 2 == weight and whole % 2 != 0)
		rounded = if (up) whole + 1 else whole
		integral = (rounded / 1_000_000_000).to_str()
		fractional = (rounded % 1_000_000_000).to_str()
		padded = Str.repeat("0", 9 - fractional.count_utf8_bytes()).concat(fractional)
		var $length = padded.count_utf8_bytes()
		digits = padded.to_utf8()
		while $length > 1 and digits.get($length - 1) == Ok(48) {
			$length = $length - 1
		}
		prefix = if (negative) "-" else ""
		"${prefix}${integral}.${Str.from_utf8_lossy(digits.take_first($length))}"
	}
}

point : I64, I64 -> DoomWadBsp.Point
point = |x, y| { x: x.to_i128(), y: y.to_i128(), weight: 1 }

## A homogeneous point lets the partition and edge meet using integer products.
## Each reduced point is the intersection of two original integer map lines.
intersect : DoomWadBsp.Point, DoomWadBsp.Point, I128, I128 -> Try(DoomWadBsp.Point, Str)
intersect = |start, end, start_side, end_side| {
	x = difference(start.x, end_side, end.x, start_side)?
	y = difference(start.y, end_side, end.y, start_side)?
	weight = difference(start.weight, end_side, end.weight, start_side)?
	if weight == 0 {
		return Err("BSP partition intersection is at infinity")
	}
	divisor = gcd(gcd(abs(x), abs(y)), abs(weight))
	sign = if (weight < 0) -divisor else divisor
	Ok({ x: x / sign, y: y / sign, weight: weight / sign })
}

abs : I128 -> I128
abs = |number| if (number < 0) 0 - number else number

gcd : I128, I128 -> I128
gcd = |a, b| if (b == 0) a else gcd(b, a % b)

difference : I128, I128, I128, I128 -> Try(I128, Str)
difference = |a, b, c, d| {
	left = a.times_try(b) ? |_| "BSP coordinate arithmetic overflow"
	right = c.times_try(d) ? |_| "BSP coordinate arithmetic overflow"
	left.minus_try(right).map_err(|_| "BSP coordinate arithmetic overflow")
}

side : DoomWadMap.Node, DoomWadBsp.Point -> Try(I128, Str)
side = |node, at| {
	# A reduced intersection from I16 input lines fits comfortably here.
	x = at.x - node.x.to_i128() * at.weight
	y = at.y - node.y.to_i128() * at.weight
	difference(node.dx.to_i128(), y, node.dy.to_i128(), x)
}

clip : List(DoomWadBsp.Point), DoomWadMap.Node, Bool -> Try(List(DoomWadBsp.Point), Str)
clip = |polygon, node, keep_right| {
	if polygon.is_empty() {
		return Ok([])
	}
	following = polygon.drop_first(1).append(polygon.first() ?? crash "missing first BSP corner")
	var $clipped = []
	for (start, end) in polygon.map2(following, |start, end| (start, end)) {
		start_side = side(node, start)?
		end_side = side(node, end)?
		start_inside = if (keep_right) start_side <= 0 else start_side >= 0
		end_inside = if (keep_right) end_side <= 0 else end_side >= 0
		if start_inside {
			$clipped = append_different($clipped, start)
		}
		if start_inside != end_inside {
			intersection = intersect(start, end, start_side, end_side)?
			$clipped = append_different($clipped, intersection)
		}
	}
	if $clipped.len() > 1 and $clipped.first() == $clipped.last() {
		$clipped = $clipped.take_first($clipped.len() - 1)
	}
	simplify($clipped)
}

append_different : List(DoomWadBsp.Point), DoomWadBsp.Point -> List(DoomWadBsp.Point)
append_different = |corners, point_value| if (corners.last() == Ok(point_value)) corners else corners.append(point_value)

simplify : List(DoomWadBsp.Point) -> Try(List(DoomWadBsp.Point), Str)
simplify = |polygon| {
	if polygon.len() < 3 {
		return Ok(polygon)
	}
	var $corners = []
	for (a, b, c) in triples(polygon) {
		area = orientation(a, b, c)?
		if area != 0 {
			$corners = $corners.append(b)
		}
	}
	if $corners.len() == polygon.len() {
		Ok($corners)
	} else {
		simplify($corners)
	}
}

strictly_convex : List(DoomWadBsp.Point) -> Try(Bool, Str)
strictly_convex = |polygon| {
	for (a, b, c) in triples(polygon) {
		area = orientation(a, b, c)?
		if area <= 0 {
			return Ok(False)
		}
	}
	Ok(True)
}

triples : List(DoomWadBsp.Point) -> List((DoomWadBsp.Point, DoomWadBsp.Point, DoomWadBsp.Point))
triples = |polygon| {
	before = [polygon.last() ?? crash "missing previous BSP corner"].concat(polygon.take_first(polygon.len() - 1))
	after = polygon.drop_first(1).append(polygon.first() ?? crash "missing next BSP corner")
	before.map3(polygon, after, |a, b, c| (a, b, c))
}

orientation : DoomWadBsp.Point, DoomWadBsp.Point, DoomWadBsp.Point -> Try(I128, Str)
orientation = |a, b, c| {
	# Determinant of three homogeneous points. W is always positive.
	i = difference(b.y, c.weight, b.weight, c.y)?
	j = difference(b.x, c.weight, b.weight, c.x)?
	k = difference(b.x, c.y, b.y, c.x)?
	xy = difference(a.x, i, a.y, j)?
	last = a.weight.times_try(k) ? |_| "BSP coordinate arithmetic overflow"
	xy.plus_try(last).map_err(|_| "BSP coordinate arithmetic overflow")
}

subsector_sector : DoomWadMap.Map, DoomWadMap.Subsector, U64 -> Try(U64, Str)
subsector_sector = |map, { first_seg, seg_count }, index| {
	definition = "subsector ${index.to_str()}"
	if first_seg > map.segs.len() or seg_count > map.segs.len() - first_seg {
		return Err("${definition} references an invalid SEG range")
	}
	var $sectors = Set.empty()
	for segment in map.segs.drop_first(first_seg).take_first(seg_count) {
		line = map.linedefs.get(segment.linedef) ? |_| "${definition} references an invalid linedef"
		sidedef = if (segment.direction == 0) line.right_sidedef else line.left_sidedef
		match sidedef {
			Ok(side_index) => {
				entry = map.sidedefs.get(side_index) ? |_| "${definition} references an invalid sidedef"
				if entry.sector >= map.sectors.len() {
					return Err("${definition} references an invalid sector")
				}
				$sectors = $sectors.insert(entry.sector)
			}
			Err(Absent) => {}
		}
	}
	match List.from_iter($sectors.iter()) {
		[sector] => Ok(sector)
		_ => Err("${definition} does not resolve to one sector")
	}
}

## Homogeneous clipping preserves exact intersections and the original winding.
expect {
	bbox = { top: 0, bottom: 0, left: 0, right: 0 }
	node = { x: 2, y: 0, dx: 0, dy: 1, right_bbox: bbox, left_bbox: bbox, right_child: SubsectorIndex(0), left_child: SubsectorIndex(1) }
	square = [point(0, 0), point(4, 0), point(4, 4), point(0, 4)]
	clip(square, node, True) == Ok([point(2, 0), point(4, 0), point(4, 4), point(2, 4)])
}

## Non-integral output retains the legacy compact nine-place decimal spelling.
expect [DoomWadBsp.coordinate(1, 3), DoomWadBsp.coordinate(-3, 2), DoomWadBsp.coordinate(6, 2)] == ["0.333333333", "-1.5", "3"]
