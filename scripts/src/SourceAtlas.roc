## Pinned source selections and placement for the standalone source atlas.
import "freedoom_atlas_selection.json" as selected : Str

SourceAtlas := [].{
	Selection : { images : List(Named), audio : List(Named), notices : List(Named) }
	Named : { name : Str, source : Str }
	Source : { source : Str, width : U64, height : U64, sha256 : Str }
	Receipt : { files : List({ source : Str, sha256 : Str }), images : List(Source) }
	Placement : { name : Str, source : Str, source_sha256 : Str, x : U64, y : U64, width : U64, height : U64 }
	Error : [MissingImage(Str), AtlasTooSmall(Str)]

	version = "0.13.0"
	release = "v${version}"
	root = "freedoom-${version}"
	url = "https://github.com/freedoom/freedoom/archive/refs/tags/${release}.tar.gz"
	sha256 = "860edb005bcf0b2acf29d10fd9130c91025301764a4d0d6dcffc503fdf8d2c77"
	archive_size = 18_520_091.U64
	width = 1024.U64
	height = 576.U64

	selection : Selection
	selection = Json.parse(selected) ?? crash "SourceAtlas.selection: invalid checked-in source selection"

	## Fill shelves in the declared order, leaving two pixels of padding.
	place : { images : List(Named), sources : List(Source), width : U64, height : U64 } -> Try(List(Placement), Error)
	place = |{ images, sources, width: atlas_width, height: atlas_height }| {
		var $x = padding
		var $y = padding
		var $row_height = 0.U64
		var $placed = []
		for { name, source } in images {
			image = sources.find_first(|item| item.source == source) ? |_| MissingImage(source)
			if $x + image.width + padding > atlas_width {
				$x = padding
				$y = $y + $row_height + padding
				$row_height = 0
			}
			if $y + image.height + padding > atlas_height {
				return Err(AtlasTooSmall(name))
			}
			$placed = $placed.append({
				name,
				source,
				source_sha256: image.sha256,
				x: $x,
				y: $y,
				width: image.width,
				height: image.height,
			})
			$x = $x + image.width + padding
			$row_height = U64.max($row_height, image.height)
		}
		Ok($placed)
	}
}

padding = 2.U64

## Multiple named uses of an image remain distinct, and shelves wrap in source order.
expect {
	images = [{ name: "one", source: "tile" }, { name: "two", source: "tile" }, { name: "three", source: "other" }]
	sources = [{ source: "tile", width: 4, height: 5, sha256: "A" }, { source: "other", width: 1, height: 2, sha256: "B" }]
	packed = SourceAtlas.place({ images, sources, width: 14, height: 20 })?
	packed.map(|item| { name: item.name, x: item.x, y: item.y, sha: item.source_sha256 })
		== [{ name: "one", x: 2, y: 2, sha: "A" }, { name: "two", x: 8, y: 2, sha: "A" }, { name: "three", x: 2, y: 9, sha: "B" }]
}

## The missing image and the image that exceeds the final shelf are named.
expect {
	picture = [{ name: "one", source: "tile" }]
	{
		missing: SourceAtlas.place({ images: picture, sources: [], width: 14, height: 7 }),
		overflow: SourceAtlas.place({ images: picture, sources: [{ source: "tile", width: 4, height: 5, sha256: "A" }], width: 14, height: 7 }),
	} == { missing: Err(MissingImage("tile")), overflow: Err(AtlasTooSmall("one")) }
}

## The three source groups preserve the independently documented inventory.
expect {
	{ images, audio, notices } = SourceAtlas.selection
	{ image_count: images.len(), audio_count: audio.len(), notice_count: notices.len() }
		== { image_count: 112, audio_count: 8, notice_count: 3 }
}
