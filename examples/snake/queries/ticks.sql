-- What one Snake run decided, in order, as the rows `decode` in
-- trace_model.roc reads. Record the run with --host-stats-payloads=full,
-- which a headless or scripted run has by default.
--
-- The app's records are the three `snake.*` events of `main.roc`: the first
-- world, then a `snake.tick` and a `snake.world` for every `update!`. The host's
-- are the entropy the run was given and the record that ends the run.
-- `update_ns` is what the `update!` that made an app record cost: the `end`
-- row of the same call, found by the span the two rows share.
SELECT seq,
       name,
       CASE
           WHEN scope = 'app' THEN coalesce(payload, 'null')
           WHEN name = 'run.end' THEN coalesce(payload ->> 'ending', '')
           ELSE coalesce(payload ->> 'value', '')
       END AS payload,
       coalesce((SELECT cost.dur_ns FROM trace AS cost WHERE cost.span = trace.span AND cost.name = 'update' AND cost.phase = 'end'), 0) AS update_ns,
       (SELECT lost FROM trace_integrity) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'payloads') AS payloads
FROM trace
WHERE (scope = 'app' AND name GLOB 'snake.*')
   OR (scope = 'host' AND name IN ('App.Io.read_entropy!', 'run.end'))
ORDER BY seq;
