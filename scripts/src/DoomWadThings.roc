## Describe the thing types present in the pinned Freedoom E1M1 map.
DoomWadThings := [].{
	Kind : { editor_type : I64, semantic_kind : Str, classification : Str, sprite_prefix : Str, implementation_status : Str }
	Coverage : { kind : Kind, count : U64 }

	lookup : I64 -> Try(Kind, Str)
	lookup = |editor_type|
		kinds.find_first(|kind| kind.editor_type == editor_type).map_err(|_| "no sprite mapping for E1M1 thing type ${editor_type.to_str()}")

	coverage : List(I64) -> Try(List(Coverage), Str)
	coverage = |types| {
		var $counts = Dict.empty()
		for editor_type in types {
			_ = lookup(editor_type)?
			count = $counts.get(editor_type) ?? 0
			$counts = $counts.insert(editor_type, count + 1)
		}
		absent = kinds.keep_if(|kind| !$counts.contains(kind.editor_type))
		if !absent.is_empty() {
			numbers = absent.map(|kind| kind.editor_type.to_str())
			return Err("pinned E1M1 thing inventory changed: unknown=[], absent=[${Str.join_with(numbers, ", ")}]")
		}
		if types.len() != 292 {
			return Err("pinned E1M1 no longer contains exactly 292 things")
		}
		Ok(kinds.map(|kind| { kind, count: $counts.get(kind.editor_type) ?? 0 }))
	}
}

kind : I64, Str, Str, Str, Str -> DoomWadThings.Kind
kind = |editor_type, semantic_kind, classification, sprite_prefix, implementation_status|
	{ editor_type, semantic_kind, classification, sprite_prefix, implementation_status }

kinds : List(DoomWadThings.Kind)
kinds = [
	kind(1, "Player 1 start", "start", "", "start_consumed"),
	kind(2, "Player 2 start", "start", "", "start_ignored"),
	kind(3, "Player 3 start", "start", "", "start_ignored"),
	kind(4, "Player 4 start", "start", "", "start_ignored"),
	kind(5, "Blue keycard", "gameplay", "BKEY", "implemented_pickup"),
	kind(8, "Backpack", "gameplay", "BPAK", "implemented_pickup"),
	kind(9, "Shotgun guy", "gameplay", "SPOS", "implemented_actor"),
	kind(10, "Bloody mess 1", "decorative", "PLAY", "implemented_decoration"),
	kind(11, "Deathmatch start", "start", "", "start_ignored"),
	kind(12, "Bloody mess 2", "decorative", "PLAY", "implemented_decoration"),
	kind(15, "Dead player", "decorative", "PLAY", "implemented_decoration"),
	kind(17, "Cell charge pack", "gameplay", "CELP", "implemented_pickup"),
	kind(18, "Dead former human", "decorative", "POSS", "implemented_decoration"),
	kind(19, "Dead shotgun guy", "decorative", "SPOS", "implemented_decoration"),
	kind(20, "Dead imp", "decorative", "TROO", "implemented_decoration"),
	kind(21, "Dead demon", "decorative", "SARG", "implemented_decoration"),
	kind(24, "Pool of blood and flesh", "decorative", "POL5", "implemented_decoration"),
	kind(26, "Candle", "decorative", "CAND", "implemented_decoration"),
	kind(43, "Burnt tree", "decorative", "TRE1", "implemented_decoration"),
	kind(47, "Stalagmite", "decorative", "SMIT", "implemented_decoration"),
	kind(48, "Tech pillar", "decorative", "ELEC", "implemented_decoration"),
	kind(54, "Large brown tree", "decorative", "TRE2", "implemented_decoration"),
	kind(58, "Spectre", "gameplay", "SARG", "implemented_actor"),
	kind(60, "Hanging victim, arms out", "decorative", "GOR4", "implemented_decoration"),
	kind(2001, "Shotgun", "gameplay", "SHOT", "implemented_pickup"),
	kind(2002, "Chaingun", "gameplay", "MGUN", "implemented_pickup"),
	kind(2003, "Rocket launcher", "gameplay", "LAUN", "implemented_pickup"),
	kind(2004, "Plasma rifle", "gameplay", "PLAS", "implemented_pickup"),
	kind(2005, "Chainsaw", "gameplay", "CSAW", "implemented_pickup"),
	kind(2007, "Ammo clip", "gameplay", "CLIP", "implemented_pickup"),
	kind(2008, "Shotgun shells", "gameplay", "SHEL", "implemented_pickup"),
	kind(2010, "Rocket", "gameplay", "ROCK", "implemented_pickup"),
	kind(2011, "Stimpack", "gameplay", "STIM", "implemented_pickup"),
	kind(2012, "Medikit", "gameplay", "MEDI", "implemented_pickup"),
	kind(2013, "Soul sphere", "gameplay", "SOUL", "implemented_pickup"),
	kind(2014, "Health bonus", "gameplay", "BON1", "implemented_pickup"),
	kind(2015, "Armor bonus", "gameplay", "BON2", "implemented_pickup"),
	kind(2018, "Green armor", "gameplay", "ARM1", "implemented_pickup"),
	kind(2019, "Blue armor", "gameplay", "ARM2", "implemented_pickup"),
	kind(2023, "Berserk", "gameplay", "PSTR", "implemented_pickup"),
	kind(2028, "Floor lamp", "decorative", "COLU", "implemented_decoration"),
	kind(2035, "Explosive barrel", "gameplay", "BAR1", "implemented_actor"),
	kind(2046, "Computer map", "gameplay", "PMAP", "implemented_pickup"),
	kind(2047, "Light amplification visor", "gameplay", "PVIS", "implemented_pickup"),
	kind(2048, "Box of bullets", "gameplay", "AMMO", "implemented_pickup"),
	kind(2049, "Box of shells", "gameplay", "SBOX", "implemented_pickup"),
	kind(3001, "Imp", "gameplay", "TROO", "implemented_actor"),
	kind(3002, "Demon", "gameplay", "SARG", "implemented_actor"),
	kind(3004, "Former human", "gameplay", "POSS", "implemented_actor"),
]
