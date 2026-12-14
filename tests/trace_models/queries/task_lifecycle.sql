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
       -- How the record's subject ended, or where the frame loop stopped.
       coalesce(payload ->> 'outcome', payload ->> 'stage', payload ->> 'ending', payload ->> 'at', '') AS detail,
       coalesce(payload ->> 'reason', '') AS reason,
       -- Only the end of a waiting effect called on a task names a task.
       coalesce(payload ->> 'task', 0) AS task,
       coalesce(dur_ns, 0) AS dur_ns,
       -- A sleep's `end` row carries what its `begin` row asked for, which a
       -- capture keeps only with --host-stats-payloads=full.
       coalesce(payload ->> 'amount', (SELECT asked.payload ->> 'millis' FROM trace AS asked WHERE asked.seq = trace.span), 0) AS amount,
       (SELECT lost FROM trace_integrity) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'detail') AS detail_level
FROM trace
WHERE scope = 'host'
  -- GLOB, because LIKE ignores case and would take `Task.spawn!` as well.
  AND (name GLOB 'task.*'
       OR (phase = 'end' AND payload ->> 'task' IS NOT NULL)
       OR (name = 'queue.release' AND payload ->> 'queue' = 'task_pending')
       OR name IN ('teardown.begin', 'teardown.sqlite_interrupted', 'teardown.children_ended', 'teardown.tasks_joined', 'run.end'))
ORDER BY seq;
