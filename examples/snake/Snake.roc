## Snake body movement and legal direction changes.
import Board

Snake := { cells : List(Board.Cell), direction : Direction, pending_direction : Direction }.{
	is_eq : _

	Direction := [Up, Down, Left, Right].{
		is_eq : _
		encoder_for : _
		parser_for : _
	}

	initial : Snake
	initial = { cells: initial_cells, direction: Right, pending_direction: Right }

	## Returns the leading cell of a non-empty snake.
	head : Snake -> Board.Cell
	head = |snake|
		match snake.cells.first() {
			Ok(cell) => cell
			Err(_) => crash "Snake.head: the body has no head"
		}

	## Queues a direction unless it would reverse into the snake's neck.
	request_turn : Snake, Direction -> Snake
	request_turn = |snake, requested| {
		pending_direction = if (is_legal_turn({ current: snake.direction, requested })) requested else snake.pending_direction
		{ ..snake, pending_direction }
	}

	## Computes the cell the snake will enter on its next simulation step.
	next_head : Snake -> Board.Cell
	next_head = |snake| {
		move = direction_delta(snake.pending_direction)
		head_cell = snake.head()
		{ x: head_cell.x + move.x, y: head_cell.y + move.y }
	}

	## Reports whether entering a cell collides with the body that will remain.
	is_hitting_self : Snake, { next : Board.Cell, growing : Bool } -> Bool
	is_hitting_self = |snake, { next, growing }| {
		body = if (growing) snake.cells else snake.cells.drop_last(1)
		body.contains(next)
	}

	## Moves into a cell, retaining the tail only when food was eaten.
	advance : Snake, { next : Board.Cell, growing : Bool } -> Snake
	advance = |snake, { next, growing }| {
		body = if (growing) snake.cells else snake.cells.drop_last(1)
		{ cells: body.prepend(next), direction: snake.pending_direction, pending_direction: snake.pending_direction }
	}
}

initial_cells : List(Board.Cell)
initial_cells = [{ x: 12, y: 9 }, { x: 11, y: 9 }, { x: 10, y: 9 }]

## Returns the private one-cell displacement for a direction.
direction_delta : Snake.Direction -> Board.Cell
direction_delta = |direction|
	match direction {
		Up => { x: 0, y: -1 }
		Down => { x: 0, y: 1 }
		Left => { x: -1, y: 0 }
		Right => { x: 1, y: 0 }
	}

## Reports whether a requested direction avoids reversing into the neck.
is_legal_turn : { current : Snake.Direction, requested : Snake.Direction } -> Bool
is_legal_turn = |{ current, requested }|
	match current {
		Up => requested != Down
		Down => requested != Up
		Left => requested != Right
		Right => requested != Left
	}
