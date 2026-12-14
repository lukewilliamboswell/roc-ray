-- The task records of one capture, in order, as the rows `decode` in
-- task_lifecycle.roc reads. Record the run with --host-stats-detail=debug.
--
-- The filter leaves out most of the run, so the rows cannot show a lost
-- record by a gap in `seq`. `lost` counts the records lost anywhere in the
-- run instead, and `detail_level` says whether the host-internal steps this
-- model needs were recorded at all.
SELECT seq,
       phase,
       name,
       coalesce(subject, 0) AS subject,
       coalesce(payload ->> 'outcome', payload ->> 'stage', payload ->> 'ending', '') AS detail,
       coalesce(dur_ns, 0) AS dur_ns,
       -- A sleep's `end` row carries what its `begin` row asked for.
       coalesce(payload ->> 'amount', (SELECT asked.payload ->> 'millis' FROM trace AS asked WHERE asked.seq = trace.span), 0) AS amount,
       (SELECT lost FROM trace_completeness) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'detail') AS detail_level
FROM trace
WHERE scope = 'host'
  -- GLOB, because LIKE ignores case and would take `Task.spawn!` as well.
  AND (name GLOB 'task.*'
       OR (name = 'Task.sleep!' AND phase = 'end')
       OR (name = 'queue.release' AND payload ->> 'queue' = 'task_pending')
       OR name IN ('teardown.begin', 'teardown.sqlite_interrupted', 'teardown.children_ended', 'teardown.tasks_joined', 'run.end'))
ORDER BY seq;
