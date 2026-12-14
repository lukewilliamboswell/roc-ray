-- The task records of one capture, in order, as the rows `decode` in
-- task_lifecycle.roc reads. Record the run with --host-stats-detail=debug.
--
-- A column is NULL on the records that do not carry it.
SELECT seq,
       phase,
       name,
       -- The task the record is about.
       subject,
       -- How the record's subject ended, or where the frame loop stopped.
       coalesce(payload ->> 'outcome', payload ->> 'stage', payload ->> 'ending', payload ->> 'at') AS detail,
       payload ->> 'reason' AS reason,
       -- Only the end of a waiting effect called on a task names a task.
       payload ->> 'task' AS task,
       dur_ns,
       -- A sleep's `end` row carries what its `begin` row asked for, which a
       -- capture keeps only with --host-stats-payloads=full.
       coalesce(payload ->> 'amount', (SELECT asked.payload ->> 'millis' FROM trace AS asked WHERE asked.seq = trace.span)) AS amount
FROM trace
WHERE scope = 'host'
  -- GLOB, because LIKE ignores case and would take `Task.spawn!` as well.
  AND (name GLOB 'task.*'
       OR (phase = 'end' AND payload ->> 'task' IS NOT NULL)
       OR (name = 'queue.release' AND payload ->> 'queue' = 'task_pending')
       OR name IN ('teardown.begin', 'teardown.sqlite_interrupted', 'teardown.children_ended', 'teardown.tasks_joined', 'run.end'))
ORDER BY seq;
