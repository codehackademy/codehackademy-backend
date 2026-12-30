\set ON_ERROR_STOP on
-- Phase 3 slice A: peer and moderator judging, overrides, invalidation, suspension, notifications (spec 9, 10, 16, vectors 14, 25, 26).
-- Reuses the fixtures and helpers of 40_submissions_scoring.test.sql (students c4..01 and c4..02 in cohort A, c4..03 in cohort B,
-- Moderator A on cohort A only, Moderator B on cohort B only, one admin). Every block is rolled back.

reset role;
create function test.throws_msg(p_sql text, p_state text, p_message text, p_msg text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlstate = p_state and sqlerrm = p_message then raise notice 'ok - %', p_msg; return; end if;
    raise exception 'FAIL: % (expected % %, got % %)', p_msg, p_state, p_message, sqlstate, sqlerrm;
  end;
  raise exception 'FAIL: % (statement succeeded but should have failed)', p_msg;
end $$;

-- A project whose tasks use p_mode and a two-criterion rubric: Correctness (weight 1) and Style (weight 3).
create function test.mk_human(p_cc uuid, p_mode public.judging_mode, p_ntasks int default 1) returns uuid language plpgsql as $$
declare v_cp uuid; t record;
begin
  v_cp := test.mk_cp(p_cc, 1, p_ntasks);
  update public.tasks set judging_mode = p_mode where project_id = (select project_id from public.cohort_projects where id = v_cp);
  for t in select id from public.tasks where project_id = (select project_id from public.cohort_projects where id = v_cp) loop
    insert into public.rubric_criteria (task_id, label, weight, sort_order) values (t.id, 'Correctness', 1, 1), (t.id, 'Style', 3, 2);
  end loop;
  return v_cp;
end $$;
-- Helpers that read tables run with owner rights, so they return the same thing whichever role a block is impersonating.
create or replace function test.task(p_cp uuid, p_n int) returns uuid language sql stable security definer as $$
  select t.id from public.tasks t join public.cohort_projects cp on cp.project_id = t.project_id where cp.id = p_cp and t.sequence_no = p_n $$;
create function test.scores(p_task uuid, v1 numeric, v2 numeric) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('criterion_id', id, 'value', case sort_order when 1 then v1 else v2 end, 'comment', 'c') order by sort_order)
  from public.rubric_criteria where task_id = p_task $$;
-- Submit a human-judged task and move it to the review queue (the fetch step that does this arrives with slice B).
create function test.submit_human(p_student uuid, p_task uuid) returns uuid language plpgsql as $$
declare v_id uuid;
begin
  v_id := public.create_submission(p_student, p_task, 'https://github.com/stu/repo', test.sha());
  update public.submissions set status = 'AWAITING_REVIEW' where id = v_id;
  return v_id;
end $$;
grant execute on all functions in schema test to public;

------------------------------------------------------------------ peer review: link, access, scoring (spec 9.1 to 9.3)
begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.eq((select phase from public.submissions where id = :'sub'), null::smallint, 'a peer submission has no phase until its review is submitted');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.my_review_link(:'sub'), null::text, 'before a link is created there is nothing to show');
reset role;

select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$select public.create_review_link('$$ || :'sub' || $$')$$, 'TS404', 'only the author can create the link');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.create_review_link('$$ || :'sub' || $$')$$, 'TS404', 'a moderator cannot create the author''s link');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
reset role;
select test.eq(:'tok' ~ '^[0-9a-f]{64}$', true, 'the token is 256 bits of randomness');
select test.eq((select count(*) from public.review_links where submission_id = :'sub' and token_hash = sha256(convert_to(:'tok', 'UTF8'))), 1::bigint, 'only the SHA-256 hash is stored');
select test.eq((select token from public.review_links where submission_id = :'sub'), :'tok', 'the token is kept so the author can see their link again');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.create_review_link(:'sub'), :'tok', 'asking again returns the same link: it is generated once and stays the same');
select test.eq(public.my_review_link(:'sub'), :'tok', 'the author can read it back on any visit');
select test.eq((select count(*) from public.review_links where submission_id = :'sub'), 1::bigint, 'and there is still exactly one link');
select test.throws($$select token from public.review_links$$, '42501', 'but no browser role can select the token column, even the author');
select test.throws($$select * from public.review_links$$, '42501', 'nor read the whole row');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$select public.my_review_link('$$ || :'sub' || $$')$$, 'TS404', 'another student cannot read the author''s link');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.my_review_link('$$ || :'sub' || $$')$$, 'TS404', 'nor can a moderator');
select test.throws($$select token from public.review_links$$, '42501', 'or select the column');
select test.as_anon();
select test.throws($$select public.my_review_link('$$ || :'sub' || $$')$$, '42501', 'a signed-out visitor cannot ask for it');
reset role;

-- who may open it
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws_msg($$select public.open_review_link('$$ || :'tok' || $$')$$, 'TS403', 'SELF_REVIEW_NOT_ALLOWED', 'the author cannot review their own work');
select test.as_user('c4000000-0000-0000-0000-000000000003');
select test.throws_msg($$select public.open_review_link('$$ || :'tok' || $$')$$, 'TS403', 'FORBIDDEN_COHORT', 'a student of another cohort cannot review');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws_msg($$select public.open_review_link('$$ || :'tok' || $$')$$, 'TS403', 'FORBIDDEN', 'a moderator is not a peer reviewer');
select test.as_anon();
select test.throws($$select public.open_review_link('$$ || :'tok' || $$')$$, '42501', 'a signed-out visitor cannot open the link');
reset role;
update public.profiles set status = 'SUSPENDED', suspension_reason = 'test' where id = 'c4000000-0000-0000-0000-000000000002';
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws_msg($$select public.open_review_link('$$ || :'tok' || $$')$$, 'TS403', 'ACCOUNT_SUSPENDED', 'a suspended student cannot review');
reset role;
update public.profiles set status = 'ACTIVE', suspension_reason = null where id = 'c4000000-0000-0000-0000-000000000002';
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws_msg($$select public.open_review_link('not-a-token')$$, 'TS404', 'NOT_FOUND', 'a malformed token is simply not found');
select test.throws_msg($$select public.open_review_link('$$ || repeat('a', 64) || $$')$$, 'TS404', 'NOT_FOUND', 'an unknown token is simply not found');

select test.eq(public.open_review_link(:'tok') ->> 'author_name', 'X Student One', 'the reviewer sees the author''s name');
select test.eq(jsonb_array_length(public.open_review_link(:'tok') -> 'criteria'), 2, 'and the rubric');
select test.eq((public.open_review_link(:'tok') ->> 'phase_now')::int, 1, 'and the phase that applies right now');
reset role;

-- what a valid review needs
select test.scores(test.task(:'cp', 1), 100, 50) as ok \gset
select test.scores(test.task(:'cp', 1), 101, 50) as high \gset
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$select public.submit_peer_review('$$ || :'tok' || $$', '$$ || :'ok' || $$', 'too short')$$, 'TS400', 'the overall comment needs at least 20 characters');
select test.throws($$select public.submit_peer_review('$$ || :'tok' || $$', '$$ || :'high' || $$', 'A long enough comment for this review.')$$, 'TS400', 'slider values stop at 100');
select test.throws($$select public.submit_peer_review('$$ || :'tok' || $$', '[]', 'A long enough comment for this review.')$$, 'TS400', 'every criterion needs a value');
select test.throws($$select public.submit_peer_review('$$ || :'tok' || $$', '{"x": 1}', 'A long enough comment for this review.')$$, 'TS400', 'scores must be a list');
select test.throws($$select public.submit_peer_review('$$ || :'tok' || $$', '[{"criterion_id": "not-a-uuid", "value": 5}]', 'A long enough comment for this review.')$$, 'TS400', 'malformed scores are a validation error');
reset role;
select test.eq((select status::text from public.submissions where id = :'sub'), 'AWAITING_REVIEW', 'rejected reviews change nothing');

select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', :'ok', 'Clear structure, but the naming could be tighter.') as review \gset
reset role;
select test.eq((select raw_score from public.submissions where id = :'sub'), 62.5::numeric, 'raw = (100 x 1 + 50 x 3) / 4 = 62.5');
select test.eq((select phase::text || ' ' || final_score from public.submissions where id = :'sub'), '1 62.50', 'a review in Phase 1 gives the full mark');
select test.eq((select status::text || ' ' || judged_by_kind::text from public.submissions where id = :'sub'), 'REVIEWED PEER', 'the submission is reviewed by a peer');
select test.eq((select judged_by_user_id from public.submissions where id = :'sub'), 'c4000000-0000-0000-0000-000000000002'::uuid, 'and the reviewer is recorded by name');
select test.eq((select count(*) from public.review_scores where review_id = :'review'::uuid), 2::bigint, 'one score per criterion is stored');
select test.eq((select used_at is not null and closed_at is not null from public.review_links where submission_id = :'sub'), true, 'the link is used and closed');
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 125::numeric, 'the review counts towards the live score');
select test.eq((select count(*) from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'PEER_REVIEW_RECEIVED'), 1::bigint, 'the author is notified');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.my_review_link(:'sub'), null::text, 'once the review is submitted the author is no longer shown a link');
select test.throws($$select public.create_review_link('$$ || :'sub' || $$')$$, 'TS409', 'and cannot create another');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws_msg($$select public.open_review_link('$$ || :'tok' || $$')$$, 'TS410', 'REVIEW_LINK_CLOSED', 'vector 26: a link opened again after the review is closed');
select test.throws_msg($$select public.submit_peer_review('$$ || :'tok' || $$', '$$ || :'ok' || $$', 'A second attempt at the same review.')$$, 'TS410', 'REVIEW_LINK_CLOSED', 'and a second review cannot be submitted');
rollback;

------------------------------------------------------------------ vector 25 and the Phase 3 multiplier
begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.scores(test.task(:'cp', 1), 100, 100) as full \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
reset role;
select test.phase(:'cp', 2);                                       -- submitted in Phase 1, reviewed in Phase 2
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', :'full', 'Everything works and the code reads well.');
reset role;
select test.eq((select phase::text || ' ' || final_score from public.submissions where id = :'sub'), '2 90.00', 'vector 25: queued in Phase 1, reviewed in Phase 2 with raw 100 gives phase 2 and final 90');
rollback;

begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.scores(test.task(:'cp', 1), 100, 100) as full \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
reset role;
select test.phase(:'cp', 3);
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', :'full', 'Everything works and the code reads well.');
reset role;
select test.eq((select phase::text || ' ' || final_score from public.submissions where id = :'sub'), '3 75.00', 'a review in Phase 3 is scaled by 0.75');
rollback;

------------------------------------------------------------------ resubmitting replaces an unreviewed peer submission (spec 9.2)
begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as old \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'old') as tok \gset
reset role;
select public.create_submission('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 'https://github.com/stu/repo', test.sha()) as new \gset
select test.eq((select status::text from public.submissions where id = :'old'), 'CANCELLED', 'the old submission is cancelled');
select test.eq((select closed_at is not null from public.review_links where submission_id = :'old'), true, 'and its link is revoked');
select test.eq((select status::text from public.submissions where id = :'new'), 'SUBMITTED', 'the new submission starts afresh');
select test.eq((select attempt_no from public.submissions where id = :'new'), 1, 'a cancelled attempt does not use up an attempt');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.my_review_link(:'old'), null::text, 'a revoked link is no longer shown');
reset role;
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws_msg($$select public.open_review_link('$$ || :'tok' || $$')$$, 'TS410', 'REVIEW_LINK_CLOSED', 'a revoked link can no longer be opened');
rollback;

------------------------------------------------------------------ spot checks and reviewer reliability (spec 9.3)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
update public.settings set value = '1' where key = 'spot_check_rate';
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER', 2) as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as a \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 2)) as b \gset
select test.scores(test.task(:'cp', 1), 100, 100) as peer \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'a') as ta \gset
select public.create_review_link(:'b') as tb \gset
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'ta', :'peer', 'Everything works and the code reads well.');
reset role;
select test.eq((select spot_check from public.submissions where id = :'a'), true, 'with a sample rate of 1 the submission is sampled');
select test.eq((select count(*) from public.notifications where user_id = 'b4000000-0000-0000-0000-000000000001' and type = 'PENDING_QUEUE_ITEM'), 1::bigint, 'Moderator A is told about the spot check');
select test.eq((select count(*) from public.notifications where user_id = 'b4000000-0000-0000-0000-000000000002'), 0::bigint, 'Moderator B (another cohort) is not');

-- moderator says 20 where the peer said 100
select test.scores(test.task(:'cp', 1), 20, 20) as low \gset
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.submit_spot_check('$$ || :'a' || $$', '$$ || :'low' || $$', 'Much weaker than rated.')$$, 'TS404', 'a moderator of another cohort cannot spot check it');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.submit_spot_check('$$ || :'a' || $$', '$$ || :'low' || $$', 'I am the author.')$$, 'TS404', 'a student cannot spot check');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.submit_spot_check(:'a', :'low', 'Much weaker than rated.');
reset role;
select test.eq((select final_score from public.submissions where id = :'a'), 100::numeric, 'a spot check never changes the grade (overrides do)');
select test.eq((select difference from public.reviewer_reliability where submission_id = :'a'), 80::numeric, 'a gap above 25 points is recorded');
select test.eq((select peer_reviewer_id from public.reviewer_reliability where submission_id = :'a'), 'c4000000-0000-0000-0000-000000000002'::uuid, 'against the peer reviewer');

select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tb', test.scores(test.task(:'cp', 2), 100, 100), 'Everything works and the code reads well.');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.submit_spot_check(:'b', test.scores(test.task(:'cp', 2), 90, 90), 'Close to the peer''s view.');
reset role;
select test.eq((select count(*) from public.reviewer_reliability), 1::bigint, 'a gap of 10 points is not recorded');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.submit_spot_check('$$ || :'a' || $$', '$$ || :'low' || $$', 'Again.')$$, 'TS409', 'the same moderator cannot spot check twice');
reset role;
rollback;

begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', test.scores(test.task(:'cp', 1), 80, 80), 'Everything works and the code reads well.');
reset role;
select test.eq((select spot_check from public.submissions where id = :'sub'), false, 'with a sample rate of 0 nothing is sampled');
select test.eq((select count(*) from public.notifications where type = 'PENDING_QUEUE_ITEM'), 0::bigint, 'and no moderator is notified');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.submit_spot_check('$$ || :'sub' || $$', '[]', 'Not sampled.')$$, 'TS409', 'only sampled peer reviews can be spot checked');
rollback;

------------------------------------------------------------------ moderator queue, claim and review (spec 10.1, 10.3, vector 14)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'MODERATOR') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.eq((select count(*) from public.notifications where user_id = 'b4000000-0000-0000-0000-000000000001' and type = 'PENDING_QUEUE_ITEM'), 1::bigint, 'the assigned moderator is told about a new queue item');
select test.eq((select count(*) from public.notifications where user_id = 'b4000000-0000-0000-0000-000000000002' and type = 'PENDING_QUEUE_ITEM'), 0::bigint, 'a moderator of another cohort is not');

select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.submissions where status = 'AWAITING_REVIEW'$$), 1::bigint, 'it appears in the assigned moderator''s queue');
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.eq(test.count($$select 1 from public.submissions where status = 'AWAITING_REVIEW'$$), 0::bigint, 'and not in another cohort''s queue');
select test.throws($$select public.claim_submission('$$ || :'sub' || $$')$$, 'TS404', 'a moderator of another cohort cannot claim it (404, not 403)');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$select public.claim_submission('$$ || :'sub' || $$')$$, 'TS404', 'a student cannot claim it');

select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.claim_submission(:'sub');
reset role;
select test.eq((select status::text || ' ' || (claim_expires_at = now() + interval '15 minutes') from public.submissions where id = :'sub'), 'IN_REVIEW true', 'a claim is a 15 minute soft lock');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.throws($$select public.claim_submission('$$ || :'sub' || $$')$$, 'TS409', 'a second reviewer cannot claim an item that is locked');
select test.throws($$select public.submit_moderator_review('$$ || :'sub' || $$', '[]', 'x')$$, 'TS409', 'nor review it while the lock is held');
reset role;
update public.submissions set claim_expires_at = now() - interval '1 minute' where id = :'sub';
select test.eq(public.release_expired_claims(), 1, 'an expired lock is released automatically');
select test.eq((select status::text || ' ' || coalesce(claimed_by::text, 'nobody') from public.submissions where id = :'sub'), 'AWAITING_REVIEW nobody', 'back in the queue');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.claim_submission(:'sub');
select public.release_claim(:'sub');
reset role;
select test.eq((select status::text from public.submissions where id = :'sub'), 'AWAITING_REVIEW', 'a claimant can give the item back');

select test.scores(test.task(:'cp', 1), 80, 60) as sc \gset
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.submit_moderator_review('$$ || :'sub' || $$', '$$ || :'sc' || $$', 'Reviewing someone else''s cohort.')$$, 'TS404', 'a moderator of another cohort cannot review');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.submit_moderator_review('$$ || :'sub' || $$', '[]', 'No scores at all.')$$, 'TS400', 'a review needs every criterion');
select public.submit_moderator_review(:'sub', :'sc', 'Solid work and well structured.');
reset role;
select test.eq((select raw_score::text || ' ' || final_score || ' ' || status::text || ' ' || judged_by_kind::text from public.submissions where id = :'sub'), '65.00 65.00 REVIEWED MODERATOR', 'the moderator''s rubric sets the score: (80 + 3 x 60) / 4 = 65');
select test.eq((select judged_by_user_id from public.submissions where id = :'sub'), 'b4000000-0000-0000-0000-000000000001'::uuid, 'and who judged it is recorded');
select test.eq((select count(*) from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'GRADING_FINISHED'), 1::bigint, 'the student is told grading finished');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.throws($$select public.submit_moderator_review('$$ || :'sub' || $$', '$$ || :'sc' || $$', 'A second final review.')$$, 'TS409', 'the first final review stands');
rollback;

begin; reset role;
-- Vector 14: a Phase 1 moderator task reviewed after the Phase 1 deadline.
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'MODERATOR') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.phase(:'cp', 2);
select public.run_deadline_counting();
select test.eq((select counted_score::text || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '0.00 PHASE1', 'the deadline counts 0 while the review is pending');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.submit_moderator_review(:'sub', test.scores(test.task(:'cp', 1), 100, 100), 'Excellent, submitted in time.');
reset role;
select test.eq((select phase::text || ' ' || final_score from public.submissions where id = :'sub'), '1 100.00', 'the moderator task keeps its submission-time phase');
select test.eq((select counted_score::text || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '200.00 PHASE1', 'vector 14: counted score recomputed at stage PHASE1');
rollback;

------------------------------------------------------------------ overrides (spec 10.3)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.phase(:'cp', 2);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4) as sub \gset
select test.eq((select final_score from public.submissions where id = :'sub'), 90::numeric, 'a perfect Phase 2 submission scores 90');
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.override_grade('$$ || :'sub' || $$', 50, 'A moderator from another cohort.')$$, 'TS404', 'a moderator of another cohort cannot override');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.override_grade('$$ || :'sub' || $$', 100, 'Giving myself full marks.')$$, 'TS404', 'a student cannot override their own grade');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.override_grade('$$ || :'sub' || $$', 50, 'short')$$, 'TS400', 'a written reason is required');
select test.throws($$select public.override_grade('$$ || :'sub' || $$', 101, 'Out of range on purpose.')$$, 'TS400', 'a raw score stops at 100');
select public.override_grade(:'sub', 50, 'Rubric applied again after review.');
reset role;
select test.eq((select raw_score::text || ' ' || final_score from public.submissions where id = :'sub'), '50.00 45.00', 'the phase multiplier still applies: 50 raw in Phase 2 gives 45');
select test.eq((select previous_score::text || ' ' || new_score || ' ' || moderator_id::text from public.grade_overrides where submission_id = :'sub'), '100.00 50.00 b4000000-0000-0000-0000-000000000001', 'previous score, new score and moderator are stored');
select test.eq((select count(*) from public.audit_logs where action = 'GRADE_OVERRIDE' and entity_id = :'sub'), 1::bigint, 'the override is in the audit log');
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 90::numeric, 'the live score follows');
select test.eq((select count(*) from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'GRADE_OVERRIDDEN'), 1::bigint, 'the student is notified');
select test.throws($$update public.grade_overrides set new_score = 100$$, '42501', 'overrides cannot be edited');
select test.throws($$delete from public.grade_overrides$$, '42501', 'or deleted');
rollback;

begin; reset role;
-- A correction re-counts a project already counted at PHASE1, but never pulls Phase 3 work into one counted at ALL.
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4) as sub \gset
select test.phase(:'cp', 2);
select public.run_deadline_counting();
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 200::numeric, 'counted 200 at the Phase 1 deadline');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.override_grade(:'sub', 50, 'Marked down after a plagiarism check.');
reset role;
select test.eq((select counted_score::text || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '100.00 PHASE1', 'the counted score is recomputed at its current stage');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4) as sub \gset
select test.phase(:'cp', 3);
select public.run_deadline_counting();
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.refresh_cumulative_score(:'cp');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.override_grade(:'sub', 50, 'Marked down after a plagiarism check.');
reset role;
select test.eq((select live_score::text || ' ' || counted_score || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '100.00 200.00 ALL', 'a project counted at ALL waits for the student''s own Refresh');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as pending \gset
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.override_grade('$$ || :'pending' || $$', 50, 'Not graded yet at all.')$$, 'TS409', 'an ungraded submission cannot be overridden');
rollback;

------------------------------------------------------------------ invalidation (spec 10.3)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4) as earlier \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 2) as latest \gset
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 100::numeric, 'the later 2/4 submission replaces 4/4');
select test.eq((select current_submission_id from public.task_scores where cohort_project_id=:'cp'
 and student_id='c4000000-0000-0000-0000-000000000001' and task_id=test.task(:'cp',1)), :'latest'::uuid, 'latest valid submission is current');
savepoint invalidate_latest;
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.invalidate_submission(:'latest', 'Invalidating the latest grade.');
reset role;
select test.eq((select current_submission_id from public.task_scores where cohort_project_id=:'cp'
 and student_id='c4000000-0000-0000-0000-000000000001' and task_id=test.task(:'cp',1)), :'earlier'::uuid, 'invalidating current restores previous valid submission');
select test.eq((select live_score from public.project_scores where student_id='c4000000-0000-0000-0000-000000000001'
 and cohort_project_id=:'cp'),200::numeric,'previous 4/4 returns after current invalidation');
rollback to invalidate_latest;
release savepoint invalidate_latest;
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.invalidate_submission('$$ || :'earlier' || $$', 'Another cohort''s moderator.')$$, 'TS404', 'a moderator of another cohort cannot invalidate');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.invalidate_submission('$$ || :'earlier' || $$', 'short')$$, 'TS400', 'a reason is required');
select public.invalidate_submission(:'earlier', 'Copied from another student.');
reset role;
select test.eq((select status::text || ' ' || error_code from public.submissions where id = :'earlier'), 'CANCELLED INVALIDATED', 'the submission is cancelled');
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 100::numeric, 'invalidating an older grade leaves the current score intact');
select test.eq((select current_submission_id from public.task_scores where cohort_project_id=:'cp'
 and student_id='c4000000-0000-0000-0000-000000000001' and task_id=test.task(:'cp',1)), :'latest'::uuid, 'current submission survives older invalidation');
select test.eq((select count(*) from public.audit_logs where action = 'SUBMISSION_INVALIDATED' and entity_id = :'earlier'), 1::bigint, 'the invalidation is audited');
select test.eq((select count(*) from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'SUBMISSION_INVALIDATED'), 1::bigint, 'the student is told');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.override_grade('$$ || :'earlier' || $$', 100, 'Trying to revive it.')$$, 'TS409', 'an invalidated submission cannot be overridden');
reset role;
select test.eq((select public.create_submission('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 'https://github.com/stu/repo', test.sha()) is not null), true, 'the student can submit again');
select test.start('c4000000-0000-0000-0000-000000000002', test.task(:'cp', 1)) as running \gset
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.invalidate_submission('$$ || :'running' || $$', 'A worker is testing this right now.')$$, 'TS409', 'a submission a worker is testing cannot be invalidated until it finishes');
reset role;
select test.finish(:'running', 4);
select public.create_submission('c4000000-0000-0000-0000-000000000002', test.task(:'cp', 1), 'https://github.com/stu/repo', test.sha()) as queued \gset
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.invalidate_submission(:'queued', 'Submitted by mistake on a team account.');
reset role;
select test.eq((select status::text from public.submissions where id = :'queued'), 'CANCELLED', 'a queued item can be invalidated');
rollback;

begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', test.scores(test.task(:'cp', 1), 100, 100), 'A biased review that should be discarded.');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.invalidate_submission(:'sub', 'Biased peer review, discarded.');
reset role;
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 0::numeric, 'a discarded peer review no longer counts');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select public.create_submission('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 'https://github.com/stu/repo', test.sha()) as sub \gset
update public.submissions set status = 'FETCHING' where id = :'sub';
update public.submissions set status = 'FETCH_FAILED' where id = :'sub';
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.invalidate_submission('$$ || :'sub' || $$', 'Already failed anyway.')$$, 'TS409', 'a failed fetch is already out of play');
rollback;

------------------------------------------------------------------ suspension (spec 10.4)
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.set_student_suspension('c4000000-0000-0000-0000-000000000001', true, 'Not my cohort.')$$, 'TS404', 'a moderator of another cohort cannot suspend');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.set_student_suspension('c4000000-0000-0000-0000-000000000003', true, 'Cohort B student.')$$, 'TS404', 'a moderator cannot suspend a student outside their courses');
select test.throws($$select public.set_student_suspension('b4000000-0000-0000-0000-000000000002', true, 'A moderator is not a student.')$$, 'TS404', 'only students can be suspended this way');
select test.throws($$select public.set_student_suspension('c4000000-0000-0000-0000-000000000001', true, '  ')$$, 'TS400', 'a reason is mandatory');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$select public.set_student_suspension('c4000000-0000-0000-0000-000000000001', true, 'A classmate.')$$, 'TS404', 'a student cannot suspend anyone');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.set_student_suspension('c4000000-0000-0000-0000-000000000001', true, 'Repeated plagiarism.');
reset role;
select test.eq((select status::text || ' ' || suspension_reason from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'SUSPENDED Repeated plagiarism.', 'the student is suspended with the reason');
select test.eq((select count(*) from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'SUSPENDED'), 1::bigint, 'and notified');
select test.eq((select count(*) from public.audit_logs where entity_type = 'profiles' and entity_id = 'c4000000-0000-0000-0000-000000000001' and actor_id = 'b4000000-0000-0000-0000-000000000001'), 1::bigint, 'the suspension is audited with the moderator as actor');
select test.throws($$select public.create_submission('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$', 'https://github.com/a/b', '$$ || test.sha() || $$')$$, 'TS403', 'a suspended student cannot submit');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.set_student_suspension('c4000000-0000-0000-0000-000000000001', false, null);
reset role;
select test.eq((select status::text || ' ' || coalesce(suspension_reason, 'no reason') from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'ACTIVE no reason', 'reinstating clears the reason');
select test.eq((select count(*) from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'REINSTATED'), 1::bigint, 'and notifies');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select public.set_student_suspension('c4000000-0000-0000-0000-000000000003', true, 'An admin decision.');
reset role;
select test.eq((select status::text from public.profiles where id = 'c4000000-0000-0000-0000-000000000003'), 'SUSPENDED', 'an admin can suspend any student');
rollback;

------------------------------------------------------------------ isolation and privacy (RLS)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
update public.settings set value = '1' where key = 'spot_check_rate';
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', test.scores(test.task(:'cp', 1), 100, 100), 'Everything works and the code reads well.');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.submit_spot_check(:'sub', test.scores(test.task(:'cp', 1), 20, 20), 'Much weaker than rated.');
select public.override_grade(:'sub', 70, 'Adjusted after the spot check.');
reset role;

select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.reviews'), 1::bigint, 'the author sees the peer review, not the moderator''s spot check');
select test.eq(test.count('select 1 from public.review_links'), 1::bigint, 'and the link''s state');
select test.throws($$select token_hash from public.review_links$$, '42501', 'but never the token hash');
select test.eq(test.count('select 1 from public.grade_overrides'), 1::bigint, 'and the override with its reason');
select test.eq(public.my_submission_review(:'sub') -> 'review' ->> 'reviewer_name', 'X Student Two', 'reviews are never anonymous: the author sees who judged');
select test.eq(public.my_submission_review(:'sub') -> 'review' ->> 'reviewer_type', 'PEER', 'it is the peer''s review that is shown');
select test.eq(jsonb_array_length(public.my_submission_review(:'sub') -> 'review' -> 'scores'), 2, 'with the score for each criterion');
select test.eq(public.my_submission_review(:'sub') -> 'override' ->> 'reason', 'Adjusted after the spot check.', 'and "Adjusted by a moderator" with the reason');
select test.eq(test.count('select 1 from public.reviewer_reliability'), 0::bigint, 'the reliability metric is for moderators only');
select test.eq(test.count('select 1 from public.notifications where user_id <> auth.uid()'), 0::bigint, 'a student reads only their own notifications');

select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.eq(test.count('select 1 from public.reviews'), 1::bigint, 'the reviewer sees their own review');
select test.eq(test.count('select 1 from public.review_links'), 0::bigint, 'but not the author''s link');
select test.eq(test.count('select 1 from public.grade_overrides'), 0::bigint, 'nor the author''s override');

select test.as_user('c4000000-0000-0000-0000-000000000003');
select test.eq(test.count('select 1 from public.reviews'), 0::bigint, 'a student of another cohort sees no reviews');
select test.eq(test.count('select 1 from public.review_scores'), 0::bigint, 'no review scores');
select test.eq(test.count('select 1 from public.grade_overrides'), 0::bigint, 'no overrides');
select test.throws($$select public.my_submission_review('$$ || :'sub' || $$')$$, 'TS404', 'and cannot ask for a judgement');

select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.reviews'), 2::bigint, 'Moderator A sees both reviews, the peer''s and their own');
select test.eq(test.count('select 1 from public.reviewer_reliability'), 1::bigint, 'and the reliability metric');
select test.eq(test.count('select 1 from public.grade_overrides'), 1::bigint, 'and the override');

select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.eq(test.count('select 1 from public.reviews'), 0::bigint, 'Moderator B sees nothing of cohort A');
select test.eq(test.count('select 1 from public.reviewer_reliability'), 0::bigint, 'no reliability rows');
select test.throws($$select public.my_submission_review('$$ || :'sub' || $$')$$, 'TS404', 'and gets 404 for its judgement');

select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.reviews'), 2::bigint, 'an admin sees every review');

-- nobody writes these tables from a browser, and service-only functions stay out of reach
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$insert into public.reviews (submission_id, reviewer_id, reviewer_type, computed_score) values (gen_random_uuid(), auth.uid(), 'PEER', 100)$$, '42501', 'a student cannot write reviews directly');
select test.throws($$update public.reviews set computed_score = 100$$, '42501', 'or edit them');
select test.throws($$insert into public.notifications (user_id, type) values (auth.uid(), 'FAKE')$$, '42501', 'or invent notifications');
select test.throws($$select public.notify(auth.uid(), 'FAKE', '{}')$$, '42501', 'or call notify');
select test.throws($$select public.release_expired_claims()$$, '42501', 'or run the lock sweeper');
select test.throws($$select public.rubric_raw(gen_random_uuid(), '[]')$$, '42501', 'or the scoring helper');
select test.throws($$select public.check_review_access('x')$$, '42501', 'or the access check');
select test.throws($$select public.apply_late_grading(gen_random_uuid())$$, '42501', 'or the late-grading helper');

select test.as_user('c4000000-0000-0000-0000-000000000001');
update public.notifications set read_at = now();
select test.eq((select count(*) from public.notifications where read_at is null), 0::bigint, 'a student can mark their own notifications read');
select test.eq(test.count('select 1 from public.notifications where user_id <> auth.uid()'), 0::bigint, 'and only their own');
select test.throws($$update public.notifications set type = 'OTHER'$$, '42501', 'but change nothing else about them');

select test.as_anon();
select test.throws($$select 1 from public.reviews$$, '42501', 'anonymous users cannot read reviews');
select test.throws($$select 1 from public.notifications$$, '42501', 'or notifications');
select test.throws($$select public.submit_peer_review('x', '[]', 'x')$$, '42501', 'or submit a review');
reset role;
select test.throws($$update public.reviews set computed_score = 1$$, '42501', 'reviews are append-only even for the owner');
select test.throws($$delete from public.review_scores$$, '42501', 'review scores too');
select test.throws($$delete from public.reviewer_reliability$$, '42501', 'and the reliability record');
rollback;

------------------------------------------------------------------ links created before tokens were kept
begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as old \gset
reset role;
update public.review_links set token = null;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.my_review_link(:'sub'), null::text, 'a legacy link with no stored token shows nothing');
select public.create_review_link(:'sub') as fresh \gset
select test.eq(:'fresh' <> :'old', true, 'asking again replaces it with a new link');
select test.eq(public.my_review_link(:'sub'), :'fresh', 'which is then shown on every visit');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws_msg($$select public.open_review_link('$$ || :'old' || $$')$$, 'TS404', 'NOT_FOUND', 'the old URL stops working');
select test.eq(public.open_review_link(:'fresh') ->> 'author_name', 'X Student One', 'and the new one works');
reset role;
rollback;

------------------------------------------------------------------ what the moderator screens read (admin app)
reset role;
-- The admin app embeds profiles through these foreign keys; renaming them would break the queue page.
select test.eq((select count(*) from pg_constraint where conname in ('submissions_student_id_fkey', 'submissions_claimed_by_fkey')), 2::bigint, 'the foreign keys the queue embeds exist under their expected names');

begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'MODERATOR') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'$$), 1::bigint, 'a moderator reads the names of students in their cohort course');
select test.eq(test.count($$select 1 from public.profiles where id = 'c4000000-0000-0000-0000-000000000003'$$), 0::bigint, 'but not students of a cohort they do not moderate');
select test.eq(test.count($$select 1 from public.rubric_criteria where task_id = test.task('$$ || :'cp' || $$', 1)$$), 2::bigint, 'a moderator reads the rubric they score against');
select test.eq(test.count($$select 1 from public.tasks where id = test.task('$$ || :'cp' || $$', 1)$$), 1::bigint, 'and the task');
select test.eq(test.count($$select 1 from public.submissions s where s.claimed_by is null and s.status = 'AWAITING_REVIEW'$$), 1::bigint, 'the claim columns are readable for the queue');
rollback;

select 'ALL HUMAN JUDGING DATABASE TESTS PASSED' as result;
