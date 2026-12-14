-- What one Snake run decided, in order, as the rows `decode` in
-- trace_model.roc reads. Record the run with --host-stats-payloads=full,
-- which a headless or scripted run has by default.
--
-- The app's records are the three `snake.*` events of `main.roc`: the first
-- world, then a `snake.tick` and a `snake.world` for every `update!`. The host's
-- are the entropy the run was given and the record that ends the run.
--
-- `value` is what the app recorded, whole, as the platform encoded it.
-- `entropy` and `ending` are what the host recorded on its two rows; each is
-- NULL on every other row. `update_ns` is what the `update!` that made an app
-- record cost: the `end` row of the same call, found by the span the two rows
-- share. `init!` makes the first app record, so that row has none.
SELECT seq,
       name,
       CASE WHEN scope = 'app' THEN payload END AS value,
       CASE WHEN name = 'App.Io.read_entropy!' THEN payload ->> 'value' END AS entropy,
       CASE WHEN name = 'run.end' THEN payload ->> 'ending' END AS ending,
       (SELECT cost.dur_ns FROM trace AS cost WHERE cost.span = trace.span AND cost.name = 'update' AND cost.phase = 'end') AS update_ns
FROM trace
WHERE (scope = 'app' AND name GLOB 'snake.*')
   OR (scope = 'host' AND name IN ('App.Io.read_entropy!', 'run.end'))
ORDER BY seq;
