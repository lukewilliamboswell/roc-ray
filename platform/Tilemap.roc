## Tiled TMX data, tileset drawing, and grid queries.
##
## `load_tmx!` waits and is legal only in `init!` or a task. Bind the tilesets
## and assign roles when building the tilemap, then retain it in the model.
##
## ```roc
## source = Tilemap.load_tmx!(store, "level.tmx")?
## tilemap = Tilemap.build(source, {
##     tilesets: [{ first_gid: 1, texture: tiles }],
##     layer_roles: [{ name: "Walls", role: Solid }],
## })?
## tilemap.draw!(frame, {})
## ```
##
## Drawing requires a `Draw.Frame`. Grid queries and coordinate conversions
## are pure, so an app can use them in `update!` for collision and picking.
import Assets
import Files
import Draw
import Math
import Host
import Texture

TilemapSource :: Host.TilemapMap.{

	## Read the tilesets in authored order to bind their textures.
	tilesets : TilemapSource -> List(Host.TilemapTileset)
	tilesets = |TilemapSource.(source)| source.tilesets
}

TilemapLayer :: { name : Str, index : U64 }

PackedGid := U64.{
	is_eq : _
}

TileId := U64.{
	is_eq : _
}

TilemapTextureBinding : { first_gid : U64, texture : Assets.Texture }

TilemapLayerRoleRule : { name : Str, role : Host.TilemapLayerRole }

TilemapObjectRole := [Spawn, Collectible, Hazard, Goal, Checkpoint, Decoration, Exit].{
	is_eq : _
}

TilemapObjectRoleRule : { key : Str, role : TilemapObjectRole }

TilemapCell : { col : U64, row : U64 }

TilemapCellRange : Host.TilemapRenderCells

TilemapFlip : { horizontal : Bool, vertical : Bool, diagonal : Bool }

TilemapBuildProps := {
	origin : Math.Vec2 ?? Math.zero,
	tilesets : List(TilemapTextureBinding),
	layer_roles : List(TilemapLayerRoleRule) ?? [],
	object_roles : List(TilemapObjectRoleRule) ?? [],
}

TilemapBuildError : [
	MissingTilesetBinding(U64),
	DuplicateTilesetBinding(U64),
	UnusedTilesetBinding(U64),
	ZeroTilesetColumns(U64),
	DuplicateLayerName(Str),
	UnknownLayerRole(Str),
	DuplicateLayerRole(Str),
	UnknownObjectRole(Str),
	DuplicateObjectRole(Str),
	AmbiguousObjectRole(Str),
]

flip_horizontal = 0x8000_0000.U64

flip_vertical = 0x4000_0000.U64

flip_diagonal = 0x2000_0000.U64

tile_id_mask = 0x0fff_ffff.U64

empty_tilemap_source : Host.TilemapMap
empty_tilemap_source = {
	width: 0,
	height: 0,
	tile_width: 0,
	tile_height: 0,
	map_property_start: 0,
	map_property_count: 0,
	tilesets: [],
	tile_properties: [],
	layers: [],
	gids: [],
	objects: [],
	points: [],
	properties: [],
}

Tilemap :: {
	raw : Host.TilemapMap,
	object_roles : List(TilemapObjectRoleRule),
	origin : Math.Vec2,
	render_layers : List(Host.TilemapRenderLayer),
	render_tilesets : List(Host.TilemapRenderTileset),
}.{

	## Immutable parsed TMX data. Bind its textures with `build`.
	Source : TilemapSource

	## A layer resolved once by name on a built map.
	Layer : TilemapLayer

	## Parsed tileset metadata used to bind its texture.
	Tileset : Host.TilemapTileset

	## Parsed Tiled object metadata, including its typed shape.
	Object : Host.TilemapObject

	## A named, typed Tiled property.
	Property : Host.TilemapProperty

	## Scalar data authored as a Tiled property.
	PropertyValue : Host.TilemapPropertyValue

	## The transform flags and global tile ID from one Tiled cell.
	PackedGid : PackedGid

	## A global tile ID with the Tiled transform flags removed.
	TileId : TileId

	## Zero-based tile column and row.
	Cell : TilemapCell

	## Inclusive rectangular range of map cells.
	CellRange : TilemapCellRange

	## Decoded Tiled tile-transform flags.
	Flip : TilemapFlip

	## A layer can be visible, solid for collision, or hidden from ordinary draws.
	LayerRole : Host.TilemapLayerRole

	## The two roles available to role-based drawing.
	DrawRole : Host.TilemapDrawRole

	## Application-level behavior assigned to an object name or type.
	ObjectRole : TilemapObjectRole

	## Tileset textures and optional semantic configuration.
	BuildProps : TilemapBuildProps

	## Structural errors detected before a map is used for rendering.
	BuildError : TilemapBuildError

	## Select layers and optionally cull them to a world-space view.
	## `All` and `WithRole` omit hidden layers. `Only` selects one resolved
	## layer even if its configured role is hidden. Tiled visibility applies
	## to every selection.
	Selection := {
		layers : [All, WithRole(Host.TilemapDrawRole), Only(TilemapLayer)] ?? All,
		within : [EntireMap, View(Math.Rect)] ?? EntireMap,
	}

	## Empty configured tilemap, useful when an optional map fails to load.
	##
	## It is also the resource-free value for pure tests, and needs no separate
	## `stub`: a tilemap holds its textures in `render_tilesets`, and this one
	## has none. Put it in a model to test the app's real `update!` from an
	## `expect`. Drawing it draws nothing, which is what having no layers means.
	empty : Tilemap
	empty = {
		raw: empty_tilemap_source,
		object_roles: [],
		origin: Math.zero,
		render_layers: [],
		render_tilesets: [],
	}

	## Bind tileset textures and assign roles once before drawing.
	build : TilemapSource, TilemapBuildProps -> Try(Tilemap, TilemapBuildError)
	build = |TilemapSource.(raw), props| {
		render_tilesets = resolve_tilesets(raw.tilesets, props.tilesets)?
		validate_layer_names(raw.layers)?
		validate_layer_role_rules(raw.layers, props.layer_roles)?
		validate_object_role_rules(raw.objects, props.object_roles)?
		Ok({
			raw,
			object_roles: props.object_roles,
			origin: props.origin,
			render_layers: make_render_layers(raw.layers, props.layer_roles),
			render_tilesets,
		})
	}

	## World-space bounds of the complete map grid.
	world_bounds : Tilemap -> Math.Rect
	world_bounds = |map| Math.rect(map.origin.x, map.origin.y, U64.to_f32(map.raw.width) * map.raw.tile_width, U64.to_f32(map.raw.height) * map.raw.tile_height)

	## Resolve a layer name on this map. Retain the result for drawing and
	## tile queries that use this map.
	layer : Tilemap, Str -> Try(TilemapLayer, [LayerNotFound])
	layer = |map, name|
		match map.raw.layers.find_first_index(|item| item.name == name) {
			Ok(index) => Ok(TilemapLayer.({ name, index }))
			Err(_) => Err(LayerNotFound)
		}

	## Read the configured role of a resolved layer.
	layer_role_for : Tilemap, TilemapLayer -> Try(Host.TilemapLayerRole, [LayerNotFound])
	layer_role_for = |map, resolved|
		match checked_layer_index(map, resolved) {
			Ok(index) =>
				match map.render_layers.get(index) {
					Ok(render_layer) => Ok(render_layer.role)
					Err(_) => Err(LayerNotFound)
				}
			Err(_) => Err(LayerNotFound)
		}

	## Resolve a configured object role by exact name or type.
	object_role_for : Tilemap, Host.TilemapObject -> Try(TilemapObjectRole, [NoRoleAssigned])
	object_role_for = |map, object|
		match map.object_roles.find_first(|rule| object_matches(object, rule.key)) {
			Ok(rule) => Ok(rule.role)
			Err(_) => Err(NoRoleAssigned)
		}

	## Return every parsed object in source order.
	objects : Tilemap -> List(Host.TilemapObject)
	objects = |map| map.raw.objects

	## Return objects whose Tiled name matches exactly.
	objects_named : Tilemap, Str -> List(Host.TilemapObject)
	objects_named = |map, name| List.keep_if(map.raw.objects, |object| object.name == name)

	## Return objects whose Tiled type matches exactly.
	objects_typed : Tilemap, Str -> List(Host.TilemapObject)
	objects_typed = |map, type_name| List.keep_if(map.raw.objects, |object| object.type_name == type_name)

	## Return objects matching a configured semantic role.
	objects_with_role : Tilemap, TilemapObjectRole -> List(Host.TilemapObject)
	objects_with_role = |map, role| List.keep_if(map.raw.objects, |object| has_object_role(map, object, role))

	## Return the first object matching a configured semantic role.
	first_object : Tilemap, TilemapObjectRole -> Try(Host.TilemapObject, [NotFound])
	first_object = |map, role|
		match map.raw.objects.find_first(|object| has_object_role(map, object, role)) {
			Ok(object) => Ok(object)
			Err(_) => Err(NotFound)
		}

	## Return an object's center in map-local coordinates.
	object_center : Host.TilemapObject -> Math.Vec2
	object_center = |object| {
		if object.width == 0 and object.height == 0 {
			{ x: object.x, y: object.y }
		} else {
			{ x: object.x + object.width * 0.5, y: object.y + object.height * 0.5 }
		}
	}

	## Return an object's bounding rectangle in map-local coordinates.
	object_rect : Host.TilemapObject -> Math.Rect
	object_rect = |object| Math.rect(object.x, object.y, object.width, object.height)

	## Approximate an object as a circle centered in its bounds.
	object_circle : Host.TilemapObject -> Math.Circle
	object_circle = |object| Math.circle(Tilemap.object_center(object), F32.max(object.width, object.height) * 0.5)

	## Return an object's center translated by the tilemap origin.
	object_world_center : Tilemap, Host.TilemapObject -> Math.Vec2
	object_world_center = |map, object| map.origin.add(Tilemap.object_center(object))

	## Return an object's bounds translated by the tilemap origin.
	object_world_rect : Tilemap, Host.TilemapObject -> Math.Rect
	object_world_rect = |map, object| Math.rect(map.origin.x + object.x, map.origin.y + object.y, object.width, object.height)

	## Return an object's circle translated by the tilemap origin.
	object_world_circle : Tilemap, Host.TilemapObject -> Math.Circle
	object_world_circle = |map, object| Math.circle(Tilemap.object_world_center(map, object), F32.max(object.width, object.height) * 0.5)

	## Look up the typed value of an object property by exact name.
	object_property : Tilemap, Host.TilemapObject, Str -> Try(Host.TilemapPropertyValue, [NotFound])
	object_property = |map, object, name|
		property_value(map.raw.properties, object.property_start, object.property_count, name)

	## Look up a property of a resolved layer by exact name.
	layer_property : Tilemap, TilemapLayer, Str -> Try(Host.TilemapPropertyValue, [NotFound])
	layer_property = |map, resolved, name|
		match checked_layer_index(map, resolved) {
			Ok(index) =>
				match map.raw.layers.get(index) {
					Ok(raw_layer) => property_value(map.raw.properties, raw_layer.property_start, raw_layer.property_count, name)
					Err(_) => Err(NotFound)
				}
			Err(_) => Err(NotFound)
		}

	## Look up a map-level property by exact name.
	map_property : Tilemap, Str -> Try(Host.TilemapPropertyValue, [NotFound])
	map_property = |map, name| property_value(map.raw.properties, map.raw.map_property_start, map.raw.map_property_count, name)

	## Read the vertices of an object in map-local coordinates.
	object_points : Tilemap, Host.TilemapObject -> List(Host.TilemapPoint)
	object_points = |map, object| map.raw.points.sublist({ start: object.point_start, len: object.point_count })

	## Convert a world-space position to a map cell, accounting for map origin.
	cell_at_world : Tilemap, Math.Vec2 -> Try(TilemapCell, [OutOfBounds])
	cell_at_world = |map, pos| {
		rel_x = pos.x - map.origin.x
		rel_y = pos.y - map.origin.y
		if map.raw.tile_width <= 0 or map.raw.tile_height <= 0 or rel_x < 0 or rel_y < 0 {
			Err(OutOfBounds)
		} else {
			match F32.floor_to_u64_try(rel_x / map.raw.tile_width) {
				Ok(col) =>
					match F32.floor_to_u64_try(rel_y / map.raw.tile_height) {
						Ok(row) =>
							if col < map.raw.width and row < map.raw.height {
								Ok({ col, row })
							} else {
								Err(OutOfBounds)
							}
						Err(_) => Err(OutOfBounds)
					}
				Err(_) => Err(OutOfBounds)
			}
		}
	}

	## Return the inclusive cell range overlapping a world-space rectangle's
	## half-open area. The arithmetic is O(1), allocation-free, and clamps the
	## range to map bounds.
	cell_range_for_world_rect : Tilemap, Math.Rect -> Try(TilemapCellRange, [OutOfBounds])
	cell_range_for_world_rect = |map, bounds| {
		map_right = map.origin.x + U64.to_f32(map.raw.width) * map.raw.tile_width
		map_bottom = map.origin.y + U64.to_f32(map.raw.height) * map.raw.tile_height
		left = F32.max(bounds.x, map.origin.x)
		top = F32.max(bounds.y, map.origin.y)
		right = F32.min(bounds.right(), map_right)
		bottom = F32.min(bounds.bottom(), map_bottom)

		if map.raw.width == 0 or map.raw.height == 0 or map.raw.tile_width <= 0 or map.raw.tile_height <= 0 or right <= left or bottom <= top {
			Err(OutOfBounds)
		} else {
			match F32.floor_to_u64_try((left - map.origin.x) / map.raw.tile_width) {
				Ok(min_col) =>
					match F32.floor_to_u64_try((top - map.origin.y) / map.raw.tile_height) {
						Ok(min_row) =>
							match F32.ceiling_to_u64_try((right - map.origin.x) / map.raw.tile_width) {
								Ok(max_col_exclusive) =>
									match F32.ceiling_to_u64_try((bottom - map.origin.y) / map.raw.tile_height) {
										Ok(max_row_exclusive) => Ok({ min_col, min_row, max_col: max_col_exclusive - 1, max_row: max_row_exclusive - 1 })
										Err(_) => Err(OutOfBounds)
									}
								Err(_) => Err(OutOfBounds)
							}
						Err(_) => Err(OutOfBounds)
					}
				Err(_) => Err(OutOfBounds)
			}
		}
	}

	## Return the world-space rectangle covered by a map cell.
	world_rect_for_cell : Tilemap, TilemapCell -> Math.Rect
	world_rect_for_cell = |map, cell| {
		x: map.origin.x + U64.to_f32(cell.col) * map.raw.tile_width,
		y: map.origin.y + U64.to_f32(cell.row) * map.raw.tile_height,
		width: map.raw.tile_width,
		height: map.raw.tile_height,
	}

	## Read the packed GID, including its transform flags, from a resolved layer.
	gid_at : Tilemap, TilemapLayer, TilemapCell -> Try(PackedGid, [NotFound, OutOfBounds])
	gid_at = |map, resolved, cell|
		match checked_layer_index(map, resolved) {
			Ok(index) =>
				match map.render_layers.get(index) {
					Ok(render_layer) => gid_at_layer(map.raw.gids, render_layer, cell)
					Err(_) => Err(NotFound)
				}
			Err(_) => Err(NotFound)
		}

	## Whether any layer configured as solid contains a tile in this cell.
	is_solid_cell : Tilemap, TilemapCell -> Bool
	is_solid_cell = |map, cell|
		map.render_layers.any(|render_layer| render_layer.role == Solid and has_tile(map.raw.gids, render_layer, cell))

	## Classify a point against the solid layers and the map bounds.
	tile_at_world : Tilemap, Math.Vec2 -> [Solid, Open, OutOfBounds]
	tile_at_world = |map, position|
		match map.cell_at_world(position) {
			Ok(cell) => if (map.is_solid_cell(cell)) Solid else Open
			Err(OutOfBounds) => OutOfBounds
		}

	## Whether a world-space circle overlaps any configured solid tile.
	is_circle_touching_solid : Tilemap, Math.Circle -> Bool
	is_circle_touching_solid = |map, circle| {
		# Include exact tangencies despite the culling range's half-open bounds.
		extent = circle.radius + 0.0001
		bounds = Math.rect(circle.center.x - extent, circle.center.y - extent, extent * 2, extent * 2)
		match map.cell_range_for_world_rect(bounds) {
			Ok(range) => map.render_layers.any(|render_layer| render_layer.role == Solid and circle_overlaps_layer(map, render_layer, circle, range))
			Err(_) => Bool.False
		}
	}

	## Draw the selected layers in source order in one hosted call. Use a
	## world-space view to cull cells without allocating a temporary list.
	## Legal in `render!` only.
	draw! : Tilemap, Draw.Frame, Selection => {}
	draw! = |map, _frame, selection| {
		layers_selected = match selection.layers {
			All => All
			WithRole(role) => WithRole(role)
			Only(resolved) =>
				match checked_layer_index(map, resolved) {
					Ok(index) => Only(index)
					Err(_) => crash "Tilemap.draw!: Only requires a layer resolved on this tilemap"
				}
		}
		within = match selection.within {
			EntireMap => EntireMap
			View(bounds) =>
				match map.cell_range_for_world_rect(bounds) {
					Ok(range) => Cells(range)
					Err(_) => return {}
				}
		}
		Host.tilemap_draw!({
			gids: map.raw.gids,
			layers: map.render_layers,
			tilesets: map.render_tilesets,
			origin_x: map.origin.x,
			origin_y: map.origin.y,
			map_tile_width: map.raw.tile_width,
			map_tile_height: map.raw.tile_height,
			layers_selected,
			within,
		})
	}

	## Decode the horizontal, vertical, and diagonal Tiled transforms.
	flip_for_gid : PackedGid -> TilemapFlip
	flip_for_gid = |PackedGid.(gid)| {
		horizontal: U64.bitwise_and(gid, flip_horizontal) != 0,
		vertical: U64.bitwise_and(gid, flip_vertical) != 0,
		diagonal: U64.bitwise_and(gid, flip_diagonal) != 0,
	}

	## Remove Tiled transform flags from the global tile ID.
	clean_gid : PackedGid -> TileId
	clean_gid = |PackedGid.(gid)| TileId.(U64.bitwise_and(gid, tile_id_mask))

	## Parse a Tiled TMX map from an asset store.
	##
	## The returned data is an allocation-efficient set of flat lists with index
	## ranges for nested properties, objects, and tile data.
	##
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks
	## the task; refused in `update!` and `render!`. A map is more than one
	## file: an external tileset is read from the same store, so a map spread
	## across several files parks once per file and parses in between. A
	## reference that would leave the store is `PathInvalid`.
	load_tmx! : Assets.Store, Files.RelativePath => Try(TilemapSource, [PathInvalid, NotFound, ReadFailed, ParseFailed, Unsupported])
	load_tmx! = |store, path| perform_load_tmx!(store, path)

}

checked_layer_index : Tilemap, TilemapLayer -> Try(U64, [LayerNotFound])
checked_layer_index = |map, TilemapLayer.(layer)|
	match map.raw.layers.get(layer.index) {
		Ok(raw) if raw.name == layer.name => Ok(layer.index)
		_ => Err(LayerNotFound)
	}

object_matches : Host.TilemapObject, Str -> Bool
object_matches = |object, key| object.name == key or object.type_name == key

has_object_role : Tilemap, Host.TilemapObject, TilemapObjectRole -> Bool
has_object_role = |map, object, role|
	match map.object_role_for(object) {
		Ok(assigned) => assigned == role
		Err(_) => False
	}

make_render_layers : List(Host.TilemapLayer), List(TilemapLayerRoleRule) -> List(Host.TilemapRenderLayer)
make_render_layers = |layers, rules|
	layers.map(
		|layer| {
			role = match rules.find_first(|rule| rule.name == layer.name) {
				Ok(rule) => rule.role
				Err(_) => Drawn
			}
			{
				width: layer.width,
				height: layer.height,
				gid_start: layer.gid_start,
				gid_count: layer.gid_count,
				visible: layer.visible,
				role,
			}
		},
	)

resolve_tilesets : List(Host.TilemapTileset), List(TilemapTextureBinding) -> Try(List(Host.TilemapRenderTileset), TilemapBuildError)
resolve_tilesets = |tilesets, bindings| {
	resolved = tilesets.fold_try(
		[],
		|accumulated, tileset| {
			if tileset.columns == 0 {
				Err(ZeroTilesetColumns(tileset.first_gid))
			} else {
				match bindings.keep_if(|binding| binding.first_gid == tileset.first_gid) {
					[] => Err(MissingTilesetBinding(tileset.first_gid))
					[binding] => Ok(
						accumulated.append({
							first_gid: tileset.first_gid,
							tile_width: tileset.tile_width,
							tile_height: tileset.tile_height,
							columns: tileset.columns,
							texture: binding.texture,
						}),
					)
					_ => Err(DuplicateTilesetBinding(tileset.first_gid))
				}
			}
		},
	)?
	match bindings.find_first(|binding| !tilesets.any(|tileset| tileset.first_gid == binding.first_gid)) {
		Ok(binding) => Err(UnusedTilesetBinding(binding.first_gid))
		Err(_) => Ok(resolved)
	}
}

validate_layer_names : List(Host.TilemapLayer) -> Try({}, TilemapBuildError)
validate_layer_names = |layers| {
	_ = layers.fold_try(
		Set.empty(),
		|seen, layer|
			if seen.contains(layer.name) {
				Err(DuplicateLayerName(layer.name))
			} else {
				Ok(seen.insert(layer.name))
			},
	)?
	Ok({})
}

validate_layer_role_rules : List(Host.TilemapLayer), List(TilemapLayerRoleRule) -> Try({}, TilemapBuildError)
validate_layer_role_rules = |layers, rules| {
	_ = rules.fold_try(
		Set.empty(),
		|seen, rule|
			if seen.contains(rule.name) {
				Err(DuplicateLayerRole(rule.name))
			} else if !layers.any(|layer| layer.name == rule.name) {
				Err(UnknownLayerRole(rule.name))
			} else {
				Ok(seen.insert(rule.name))
			},
	)?
	Ok({})
}

validate_object_role_rules : List(Host.TilemapObject), List(TilemapObjectRoleRule) -> Try({}, TilemapBuildError)
validate_object_role_rules = |objects, rules| {
	_ = rules.fold_try(
		Set.empty(),
		|seen, rule|
			if seen.contains(rule.key) {
				Err(DuplicateObjectRole(rule.key))
			} else if !objects.any(|object| object_matches(object, rule.key)) {
				Err(UnknownObjectRole(rule.key))
			} else {
				Ok(seen.insert(rule.key))
			},
	)?
	match objects.find_first(
		|object| {
			matches = rules.fold(0.U64, |count, rule| if (object_matches(object, rule.key)) count + 1 else count)
			matches > 1
		},
	) {
		Ok(object) => Err(AmbiguousObjectRole(if (Str.is_empty(object.name)) object.type_name else object.name))
		Err(_) => Ok({})
	}
}

property_value : List(Host.TilemapProperty), U64, U64, Str -> Try(Host.TilemapPropertyValue, [NotFound])
property_value = |properties, start, len, name|
	match properties.sublist({ start, len }).find_first(|property| property.name == name) {
		Ok(property) => Ok(property.value)
		Err(_) => Err(NotFound)
	}

gid_at_layer : List(U64), Host.TilemapRenderLayer, TilemapCell -> Try(PackedGid, [NotFound, OutOfBounds])
gid_at_layer = |gids, layer, cell| {
	if cell.col >= layer.width or cell.row >= layer.height {
		Err(OutOfBounds)
	} else {
		offset = cell.row * layer.width + cell.col
		if offset >= layer.gid_count {
			Err(NotFound)
		} else {
			match gids.get(layer.gid_start + offset) {
				Ok(gid) => Ok(PackedGid.(gid))
				Err(_) => Err(NotFound)
			}
		}
	}
}

has_tile : List(U64), Host.TilemapRenderLayer, TilemapCell -> Bool
has_tile = |gids, layer, cell|
	match gid_at_layer(gids, layer, cell) {
		Ok(gid) => Tilemap.clean_gid(gid) != TileId.(0)
		Err(_) => False
	}

circle_overlaps_layer : Tilemap, Host.TilemapRenderLayer, Math.Circle, TilemapCellRange -> Bool
circle_overlaps_layer = |map, layer, circle, range| {
	for row in range.min_row..=range.max_row {
		for col in range.min_col..=range.max_col {
			cell = { col, row }
			if has_tile(map.raw.gids, layer, cell) and circle.overlaps_rect(map.world_rect_for_cell(cell)) {
				return True
			}
		}
	}
	False
}

## Private authority-taking implementations.
perform_load_tmx! : Assets.Store, Files.RelativePath => Try(TilemapSource, [PathInvalid, NotFound, ReadFailed, ParseFailed, Unsupported])
perform_load_tmx! = |store, path|
	# closed error union to open error union
	match Host.tilemap_load_tmx!({ store: store.for_host(), path: path.to_str() }) {
		Ok(map) => Ok(TilemapSource.(map))
		Err(PathInvalid) => Err(PathInvalid)
		Err(NotFound) => Err(NotFound)
		Err(ReadFailed) => Err(ReadFailed)
		Err(ParseFailed) => Err(ParseFailed)
		Err(Unsupported) => Err(Unsupported)
	}

test_tileset : Host.TilemapTileset
test_tileset = {
	first_gid: 1,
	name: "test",
	tile_width: 16,
	tile_height: 16,
	tile_count: 4,
	columns: 2,
	image_source: "tiles.png",
	image_width: 32,
	image_height: 32,
	property_start: 0,
	property_count: 0,
}

test_ground : Host.TilemapLayer
test_ground = {
	name: "Ground",
	width: 3,
	height: 2,
	gid_start: 0,
	gid_count: 6,
	property_start: 0,
	property_count: 0,
	visible: True,
	opacity: 1,
}

test_walls : Host.TilemapLayer
test_walls = { ..test_ground, name: "Walls", gid_start: 6 }

test_spawn : Host.TilemapObject
test_spawn = {
	id: 1,
	name: "spawn-a",
	type_name: "spawn",
	x: 8,
	y: 8,
	width: 0,
	height: 0,
	rotation: 0,
	shape: Point,
	point_start: 0,
	point_count: 0,
	property_start: 0,
	property_count: 4,
}

test_raw : Host.TilemapMap
test_raw = {
	..empty_tilemap_source,
	width: 3,
	height: 2,
	tile_width: 16,
	tile_height: 16,
	layers: [test_ground, test_walls],
	gids: [1, 1, 1, 1, 1, 1, 0, flip_horizontal + 2, 0, 0, 0, 0],
	objects: [test_spawn],
	properties: [
		{ name: "speed", value: Number(12.5) },
		{ name: "label", value: Text("start") },
		{ name: "order", value: Integer(9) },
		{ name: "active", value: Flag(True) },
	],
}

test_source : TilemapSource
test_source = TilemapSource.(test_raw)

test_map : Tilemap
test_map = Tilemap.build(
	test_source,
	{
		tilesets: [],
		layer_roles: [{ name: "Walls", role: Solid }],
		object_roles: [{ key: "spawn", role: Spawn }],
	},
) ?? crash "Tilemap tests: expected the fixture to build"

## A resolved layer gives its configured role and returns the original packed GID.
expect match test_map.layer("Walls") {
	Ok(walls) => {
		actual = { role: test_map.layer_role_for(walls), gid: test_map.gid_at(walls, { col: 1, row: 0 }) }
		expected = { role: Ok(Solid), gid: Ok(PackedGid.(flip_horizontal + 2)) }
		actual == expected
	}
	Err(_) => False
}

## A missing layer is reported when resolving its name.
expect match test_map.layer("Missing") {
	Err(LayerNotFound) => True
	_ => False
}

## A layer resolved on a different map cannot select a mismatched layer.
expect match test_map.layer("Walls") {
	Ok(walls) => Tilemap.empty.layer_role_for(walls) == Err(LayerNotFound)
	Err(_) => False
}

## The object type selects its role. Unmatched objects have no assigned role.
expect {
	actual = {
		assigned: test_map.object_role_for(test_spawn),
		unassigned: test_map.object_role_for({ ..test_spawn, name: "", type_name: "hazard" }),
	}
	expected = { assigned: Ok(Spawn), unassigned: Err(NoRoleAssigned) }
	actual == expected
}

## Object properties keep their types and report missing names.
expect {
	actual = {
		number: test_map.object_property(test_spawn, "speed"),
		text: test_map.object_property(test_spawn, "label"),
		integer: test_map.object_property(test_spawn, "order"),
		flag: test_map.object_property(test_spawn, "active"),
		missing: test_map.object_property(test_spawn, "missing"),
	}
	expected = { number: Ok(Number(12.5)), text: Ok(Text("start")), integer: Ok(Integer(9)), flag: Ok(Flag(True)), missing: Err(NotFound) }
	actual == expected
}

## Point classification distinguishes empty map cells from positions outside the map.
expect {
	actual = {
		cell_is_solid: test_map.is_solid_cell({ col: 1, row: 0 }),
		solid: test_map.tile_at_world({ x: 20, y: 4 }),
		open: test_map.tile_at_world({ x: 4, y: 4 }),
		outside: test_map.tile_at_world({ x: -0.01, y: 0 }),
	}
	actual == { cell_is_solid: True, solid: Solid, open: Open, outside: OutOfBounds }
}

## Circle collision detects overlap and tangency but excludes a separated circle.
expect {
	actual = {
		overlap: test_map.is_circle_touching_solid(Math.circle({ x: 24, y: 8 }, 7)),
		tangency: test_map.is_circle_touching_solid(Math.circle({ x: 8, y: 8 }, 8)),
		separated: test_map.is_circle_touching_solid(Math.circle({ x: 8, y: 8 }, 7)),
	}
	actual == { overlap: True, tangency: True, separated: False }
}

## World geometry uses the configured map origin and tile dimensions.
expect match Tilemap.build(test_source, { tilesets: [], origin: { x: 100, y: 200 } }) {
	Ok(map) => {
		actual = {
			world: map.world_bounds(),
			object: map.object_world_center(test_spawn),
			cell: map.world_rect_for_cell({ col: 2, row: 1 }),
			point: map.cell_at_world({ x: 134, y: 218 }),
			range: map.cell_range_for_world_rect(Math.rect(115, 200, 18, 17)),
		}
		expected = {
			world: Math.rect(100, 200, 48, 32),
			object: { x: 108, y: 208 },
			cell: Math.rect(132, 216, 16, 16),
			point: Ok({ col: 2, row: 1 }),
			range: Ok({ min_col: 0, min_row: 0, max_col: 2, max_row: 1 }),
		}
		actual == expected
	}
	Err(_) => False
}

## Cleaning a packed GID removes all transform flags, including Tiled's hex rotation bit.
expect Tilemap.clean_gid(PackedGid.(0xf000_0011)) == TileId.(17)

## All three orthogonal Tiled transform bits are recognized.
expect {
	actual = {
		none: Tilemap.flip_for_gid(PackedGid.(1)),
		h: Tilemap.flip_for_gid(PackedGid.(flip_horizontal + 1)),
		v: Tilemap.flip_for_gid(PackedGid.(flip_vertical + 1)),
		d: Tilemap.flip_for_gid(PackedGid.(flip_diagonal + 1)),
	}
	expected = {
		none: { horizontal: False, vertical: False, diagonal: False },
		h: { horizontal: True, vertical: False, diagonal: False },
		v: { horizontal: False, vertical: True, diagonal: False },
		d: { horizontal: False, vertical: False, diagonal: True },
	}
	actual == expected
}

test_binding : TilemapTextureBinding
test_binding = { first_gid: 1, texture: Texture.stub }

## A declared tileset needs a texture binding.
expect match Tilemap.build(TilemapSource.({ ..test_raw, tilesets: [test_tileset] }), { tilesets: [] }) {
	Err(MissingTilesetBinding(1)) => True
	_ => False
}

## A texture binding must refer to a declared tileset.
expect match Tilemap.build(test_source, { tilesets: [test_binding] }) {
	Err(UnusedTilesetBinding(1)) => True
	_ => False
}

## A tileset cannot have more than one texture binding.
expect match Tilemap.build(TilemapSource.({ ..test_raw, tilesets: [test_tileset] }), { tilesets: [test_binding, test_binding] }) {
	Err(DuplicateTilesetBinding(1)) => True
	_ => False
}

## A valid texture binding builds a map with the declared tileset.
expect match Tilemap.build(TilemapSource.({ ..test_raw, tilesets: [test_tileset] }), { tilesets: [test_binding] }) {
	Ok(_) => True
	Err(_) => False
}

## A zero-column tileset is never repaired to a one-column atlas.
expect match Tilemap.build(TilemapSource.({ ..test_raw, tilesets: [{ ..test_tileset, columns: 0 }] }), { tilesets: [test_binding] }) {
	Err(ZeroTilesetColumns(1)) => True
	_ => False
}

## A map cannot contain two layers with an identical name.
expect match Tilemap.build(TilemapSource.({ ..test_raw, layers: [test_ground, test_ground] }), { tilesets: [] }) {
	Err(DuplicateLayerName("Ground")) => True
	_ => False
}

## Layer role assignments require a known layer.
expect match Tilemap.build(test_source, { tilesets: [], layer_roles: [{ name: "Missing", role: Solid }] }) {
	Err(UnknownLayerRole("Missing")) => True
	_ => False
}

## A layer cannot have two role assignments.
expect match Tilemap.build(test_source, { tilesets: [], layer_roles: [{ name: "Walls", role: Solid }, { name: "Walls", role: Hidden }] }) {
	Err(DuplicateLayerRole("Walls")) => True
	_ => False
}

## Object role assignments require a known object.
expect match Tilemap.build(test_source, { tilesets: [], object_roles: [{ key: "missing", role: Hazard }] }) {
	Err(UnknownObjectRole("missing")) => True
	_ => False
}

## An object selector cannot have two role assignments.
expect match Tilemap.build(test_source, { tilesets: [], object_roles: [{ key: "spawn", role: Spawn }, { key: "spawn", role: Checkpoint }] }) {
	Err(DuplicateObjectRole("spawn")) => True
	_ => False
}

## Overlapping object selectors report the ambiguous object.
expect match Tilemap.build(test_source, { tilesets: [], object_roles: [{ key: "spawn", role: Spawn }, { key: "spawn-a", role: Hazard }] }) {
	Err(AmbiguousObjectRole("spawn-a")) => True
	_ => False
}
