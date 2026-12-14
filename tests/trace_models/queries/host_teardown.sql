-- The teardown records of one capture, in order, as the rows `decode` in
-- host_teardown.roc reads. Record the run with --host-stats-detail=debug.
--
-- `lost` counts the records lost anywhere in the run, because the filter
-- hides gaps in `seq`. `backend` says whether the run had a window.
SELECT seq,
       name,
       coalesce(payload ->> 'ending', '') AS ending,
       (SELECT lost FROM trace_completeness) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'detail') AS detail_level,
       (SELECT value FROM metadata WHERE key = 'backend') AS backend
FROM trace
WHERE scope = 'host'
  AND (name GLOB 'teardown.*' OR name = 'run.end')
ORDER BY seq;
