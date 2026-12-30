-- Run with psql -X on staging. Expected values come from independent observations.
-- Calculator only. The failure case requires a prior graded submission.
\set ON_ERROR_STOP on
begin isolation level repeatable read read only;
select exists (
  select 1 from public.evaluation_bindings v
  join public.submissions s on s.id=v.submission_id
  join public.arbiter_runs r on r.evaluation_id=v.evaluation_id
  join public.arbiter_completions a on a.evaluation_id=v.evaluation_id
  join public.task_scores t on t.student_id=s.student_id and t.task_id=s.task_id
    and t.cohort_project_id=s.cohort_project_id
  join lateral (
    select h.id,h.final_score from public.submissions h
    where h.student_id=s.student_id and h.task_id=s.task_id and h.cohort_project_id=s.cohort_project_id
      and h.status in ('COMPLETED','REVIEWED') and h.final_score is not null
    order by h.queued_at desc,h.attempt_no desc,h.id desc limit 1
  ) latest on latest.id=t.current_submission_id and latest.final_score=t.final_score
  join public.project_scores p on p.student_id=s.student_id and p.cohort_project_id=s.cohort_project_id
  join public.cohort_projects cp on cp.id=p.cohort_project_id
  left join public.cumulative_scores c on c.student_id=s.student_id and c.cohort_course_id=cp.cohort_course_id
  where v.evaluation_id=:'evaluation'::uuid and s.id=:'submission'::uuid and s.commit_sha=:'sha'
    and v.runner=:'runner'::int and r.run_id=:'run_id' and r.attempt=:'attempt'
    and r.binding @> (to_jsonb(v)-'state'-'runner')
    and r.binding->>'runner'='codehackademy/arbiter-runner-'||v.runner
    and r.binding->>'run_id'=r.run_id and r.binding->>'attempt'=r.attempt
    and r.binding->>'workflow_id'=r.workflow_id and r.binding->>'runner_id'=r.runner_id
    and r.started_at is not null and a.delivery_id=:'delivery'::uuid and a.processed_at is not null
    and t.current_submission_id=:'current_id'::uuid and t.final_score=:'mark'::numeric
    and p.live_score=:'live'::numeric
    and p.counted_score is not distinct from nullif(:'counted','none')::numeric
    and c.score_out_of_200 is not distinct from nullif(:'course','none')::numeric
    and c.percentage is not distinct from round(nullif(:'course','none')::numeric/2,2)
    and case when :'passed'='failure' then
      v.state in ('failed','cancelled') and s.status='SYSTEM_ERROR' and s.error_code='WORKFLOW_FAILED'
      and s.final_score is null and a.conclusion<>'success' and a.artifact_id is null
      and :'artifact'='none' and :'digest'='none'
    else
      v.state='completed' and s.status='COMPLETED' and a.conclusion='success'
      and a.artifact_id=:'artifact' and a.artifact_digest=:'digest'
      and s.tests_total=16 and s.tests_passed=nullif(:'passed','failure')::int
      and s.raw_score=6.25*s.tests_passed and s.final_score=nullif(:'result','none')::numeric
    end
) as verified \gset
rollback;
\if :verified
  \echo Staging receipt and committed scores match.
\else
  \echo Verification failed. Check the receipt and expected scores privately.
  do $$begin raise exception 'STAGING_MISMATCH'; end$$;
\endif
