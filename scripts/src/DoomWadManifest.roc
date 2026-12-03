package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import DoomMidi
import DoomWadAtlas
import DoomWadBsp
import DoomWadInput
import DoomWadJson
import DoomWadMap
import DoomWadThings

## Render the pinned content manifest using the established key order.
DoomWadManifest := [].{
	Sound : { name : Str, lump : Str, path : Str, sample_rate : U64, sample_count : U64, source_sha256 : Str, wav_sha256 : Str }
	Music : { midi_sha256 : Str, wav_sha256 : Str, requirements : DoomMidi.Requirements }
	Metadata : {
		map : DoomWadMap.Map,
		cells : DoomWadBsp.Cells,
		names : DoomWadMap.Names,
		coverage : List(DoomWadThings.Coverage),
		sprites : List(DoomWadAtlas.Entry),
		prefixes : List(Str),
		sounds : List(Sound),
		music : Music,
	}

	render : Metadata -> Str
	render = |info| {
		map = info.map
		sizes = info.cells.polygons.map(|polygon| polygon.points.len())
		graphics = info.sprites.count_if(|entry| entry.metadata == Graphic)
		stats = obj([
			("vertices", num(map.vertices.len())),
			("linedefs", num(map.linedefs.len())),
			("sidedefs", num(map.sidedefs.len())),
			("sectors", num(map.sectors.len())),
			("things", num(map.things.len())),
			("segs", num(map.segs.len())),
			("subsectors", num(map.subsectors.len())),
			("nodes", num(map.nodes.len())),
		])
		DoomWadJson.render(
			obj([
				("project", text("Freedoom: Phase 1")),
				("version", text(DoomWadInput.version)),
				("release_url", text(DoomWadInput.url)),
				("release_zip_sha256", text(DoomWadInput.zip_sha256)),
				("wad_member", text(DoomWadInput.member)),
				("wad_sha256", text(DoomWadInput.wad_sha256)),
				("map", text("E1M1")),
				("map_stats", stats),
				("thing_type_counts", obj(info.coverage.map(|{ kind, count }| (kind.editor_type.to_str(), num(count))))),
				("thing_coverage_path", text("thing_coverage.json")),
				("thing_coverage_markdown_path", text("THING_COVERAGE.md")),
				("subsector_polygon_count", num(sizes.len())),
				("subsector_polygon_point_count", num(sizes.fold(0.U64, |sum, count| sum + count))),
				("subsector_polygon_min_points", num(sizes.fold(sizes.first() ?? 0, |smallest, count| smallest.min(count)))),
				("subsector_polygon_max_points", num(sizes.fold(0.U64, |largest, count| largest.max(count)))),
				("texture_count", num(info.names.textures.len())),
				("flat_count", num(info.names.flats.len())),
				("sprite_prefixes", strs(info.prefixes)),
				("sprite_lump_count", num(info.sprites.len())),
				("presentation_sprite_prefixes", strs(DoomWadAtlas.presentation)),
				("hud_graphic_prefixes", strs(DoomWadAtlas.hud)),
				("hud_graphic_lump_count", num(graphics)),
				("gameplay_sounds", DoomWadJson.array(info.sounds.map(sound))),
				("gameplay_sound_count", num(info.sounds.len())),
				("music_lump", text("D_E1M1")),
				("music_path", text("music/e1m1.mid")),
				("music_sha256", text(info.music.midi_sha256)),
				("music_render_path", text("music/e1m1.wav")),
				("music_render_sha256", text(info.music.wav_sha256)),
				("music_requirements", requirements(info.music.requirements)),
			]),
		)
	}
}

obj = DoomWadJson.object

text = DoomWadJson.text

num : U64 -> DoomWadJson.Value
num = |value| DoomWadJson.number(value.to_str())

strs : List(Str) -> DoomWadJson.Value
strs = |values| DoomWadJson.array(values.map(text))

sound : DoomWadManifest.Sound -> DoomWadJson.Value
sound = |item| obj([
	("name", text(item.name)),
	("lump", text(item.lump)),
	("path", text(item.path)),
	("sample_rate", num(item.sample_rate)),
	("sample_count", num(item.sample_count)),
	("source_sha256", text(item.source_sha256)),
	("wav_sha256", text(item.wav_sha256)),
])

requirements : DoomMidi.Requirements -> DoomWadJson.Value
requirements = |item| obj([
	(
		"programs",
		DoomWadJson.array(
			item.programs.map(
				|program| obj([
					("midi_program", num(program.midi_program)),
					("program_index", num(program.program_index)),
					("name", text(program.name)),
				]),
			),
		),
	),
	(
		"percussion",
		DoomWadJson.array(
			item.percussion.map(
				|drum| obj([
					("midi_note", num(drum.midi_note)),
					("name", text(drum.name)),
				]),
			),
		),
	),
	("renderer", text(item.renderer)),
	("sample_rate", num(item.sample_rate.to_u64())),
])
