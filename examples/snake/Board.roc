## Snake board geometry and reproducible food placement.
import rr.Math
import rr.Random

Board := [].{
	Cell : { x : I32, y : I32 }

	window : { width : I32, height : I32 }
	window = { width: 800, height: 600 }
	window_width = window.width.to_f32()
	window_height = window.height.to_f32()

	columns = 25.I32
	rows = 18.I32
	columns_count = I32.to_u64_wrap(columns)
	rows_count = I32.to_u64_wrap(rows)
	origin : Math.Vec2
	origin = { x: 75, y: 80 }
	cell_size = 26.F32

	## Reports whether a cell lies inside the playable grid.
	is_inside : Cell -> Bool
	is_inside = |cell| cell.x >= 0 and cell.x < columns and cell.y >= 0 and cell.y < rows

	## Converts a grid cell into its screen-space rectangle.
	cell_rect : Cell -> Math.Rect
	cell_rect = |cell| { x: origin.x + I32.to_f32(cell.x) * cell_size, y: origin.y + I32.to_f32(cell.y) * cell_size, width: cell_size, height: cell_size }

	## Chooses a reproducible unoccupied food cell and advances the random state.
	spawn_food : Random.State, List(Cell) -> { cell : Cell, state : Random.State }
	spawn_food = |state, occupied| {
		column = Random.step(state, Random.bounded_i32(0, columns - 1))
		row = Random.next(column, Random.bounded_i32(0, rows - 1))
		{ cell: find_open_cell({ x: column.value, y: row.value }, occupied), state: row.state }
	}
}

## Walks forward from a candidate until it finds a cell outside the snake.
find_open_cell : Board.Cell, List(Board.Cell) -> Board.Cell
find_open_cell = |seed, occupied| {
	cell_count = Board.columns * Board.rows
	start = seed.y * Board.columns + seed.x
	for offset in 0.I32..<cell_count {
		position = (start + offset) % cell_count
		candidate = { x: position % Board.columns, y: position // Board.columns }
		if !occupied.contains(candidate) {
			return candidate
		}
	}
	seed
}

## Food skips an occupied cell.
expect find_open_cell({ x: 12, y: 9 }, [{ x: 12, y: 9 }, { x: 11, y: 9 }, { x: 10, y: 9 }]) == { x: 13, y: 9 }

## The food search wraps from the last occupied cell back to the board origin.
expect {
	last = { x: Board.columns - 1, y: Board.rows - 1 }
	find_open_cell(last, [last]) == { x: 0, y: 0 }
}
