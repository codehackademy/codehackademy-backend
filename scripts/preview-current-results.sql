-- Owner-only psql script. Run on a restored copy after the E migrations.
-- Default is a rollback, including all writes and any triggered notifications.
\set ON_ERROR_STOP on
\if :{?apply_reviewed_history}
\else
\set apply_reviewed_history false
\endif
begin;
lock table public.submissions,public.task_scores,public.project_scores,public.cumulative_scores in share row exclusive mode;
create temp table old_task on commit drop as select * from public.task_scores;
create temp table old_project on commit drop as select * from public.project_scores;
create temp table old_course on commit drop as select * from public.cumulative_scores;
-- Preserve unresolved historical ALL counts. Do not infer an explicit refresh from a later recount.
select p.student_id,p.cohort_project_id,p.counted_at as unresolved_all_snapshot
 from public.project_scores p left join public.phase3_snapshots a using(student_id,cohort_project_id)
 where p.counted_stage='ALL' and a.student_id is null;
do $$
declare x record;
begin
 for x in
  with pairs as (
   select student_id,cohort_project_id from public.project_scores union
   select student_id,cohort_project_id from public.task_scores union
   select student_id,cohort_project_id from public.submissions where status in ('COMPLETED','REVIEWED'))
  select student_id,cohort_project_id,coalesce(counted_stage,'NONE') as stage
  from pairs left join public.project_scores using(student_id,cohort_project_id)
  order by student_id,cohort_project_id
 loop
   if x.stage='NONE' then perform public.recompute_live(x.student_id,x.cohort_project_id);
   else perform public.count_project(x.student_id,x.cohort_project_id,x.stage); end if;
 end loop;
end $$;
select student_id,cohort_project_id,task_id,o.current_submission_id as prior_id,n.current_submission_id as effective_id,
 o.final_score as prior_score,n.final_score as current_score from old_task o full join public.task_scores n using(student_id,cohort_project_id,task_id)
 where (o.current_submission_id,o.final_score) is distinct from (n.current_submission_id,n.final_score);
select student_id,cohort_project_id,o.live_score as prior_live,n.live_score,o.counted_score as prior_counted,n.counted_score
 from old_project o full join public.project_scores n using(student_id,cohort_project_id)
 where (o.live_score,o.counted_score) is distinct from (n.live_score,n.counted_score);
select student_id,cohort_course_id,o.score_out_of_200 as prior,n.score_out_of_200 as revised
 from old_course o full join public.cumulative_scores n using(student_id,cohort_course_id)
 where o.score_out_of_200 is distinct from n.score_out_of_200;
\if :apply_reviewed_history
commit;
\else
rollback;
\endif
