-- The teardown records of one capture, in order, as the rows `decode` in
-- host_teardown.roc reads. Record the run with --host-stats-detail=debug.
--
-- The one `spec.step` row a run can have here is the harness saying that the
-- run has no window. `ending` is how the run ended, on its last record only.
SELECT seq,
       name,
       payload ->> 'ending' AS ending
FROM trace
WHERE scope = 'host'
  AND ((name GLOB 'teardown.*' AND name <> 'teardown.begin')
       OR name = 'run.end'
       OR (name = 'spec.step' AND payload ->> 'step' = 'headless'))
ORDER BY seq;
