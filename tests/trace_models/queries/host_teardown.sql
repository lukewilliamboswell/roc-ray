-- The teardown records of one capture, in order, as the rows `decode` in
-- host_teardown.roc reads. Record the run with --host-stats-detail=debug.
--
-- `lost` counts the records lost anywhere in the run, because the filter
-- hides gaps in `seq`. The one `spec.step` row a run can have here is the
-- harness saying that the run has no window.
SELECT seq,
       name,
       coalesce(payload ->> 'ending', payload ->> 'step', '') AS detail,
       (SELECT lost FROM trace_integrity) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'detail') AS detail_level
FROM trace
WHERE scope = 'host'
  AND (name GLOB 'teardown.*'
       OR name = 'run.end'
       OR (name = 'spec.step' AND payload ->> 'step' = 'headless'))
ORDER BY seq;
