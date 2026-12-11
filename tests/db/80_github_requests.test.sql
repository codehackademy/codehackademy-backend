\set ON_ERROR_STOP on
-- Phase 4 slice C: GitHub username change requests. Reuses the earlier fixtures: students c4..01 (xstudent1) and c4..02 (xstudent2)
-- in cohort A, c4..03 (xstudent3) in cohort B; Moderator A moderates cohort A, Moderator B cohort B; one admin. Every block is rolled back.

reset role;
create function test.note_count(p_user uuid, p_type text) returns bigint language sql stable security definer as $$
  select count(*) from public.notifications where user_id = p_user and type = p_type $$;
grant execute on all functions in schema test to public;

------------------------------------------------------------------ asking
begin; reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.request_github_username_change('new-name-1', 'I renamed my account') as r \gset
reset role;
select test.eq((select status::text || ' ' || old_username || ' -> ' || new_username from public.github_username_requests where id = :'r'), 'PENDING xstudent1 -> new-name-1', 'a student asks to change their username');
select test.eq((select github_username from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'xstudent1', 'and nothing changes until someone approves');
select test.eq((select reason from public.github_username_requests where id = :'r'), 'I renamed my account', 'the reason is kept');
select test.eq(test.note_count('b4000000-0000-0000-0000-000000000001', 'GITHUB_CHANGE_REQUESTED'), 1::bigint, 'the moderator of their course is told');
select test.eq(test.note_count('b4000000-0000-0000-0000-000000000002', 'GITHUB_CHANGE_REQUESTED'), 0::bigint, 'a moderator of another cohort is not');

select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.request_github_username_change('another-name')$$, 'TS409', 'a second request while one is waiting is refused (CONFLICT)');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.eq(public.request_github_username_change('new-name-1') is not null, true, 'two students may both ask for a name that is currently free');
reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.cancel_github_username_request();
reset role;
select test.eq((select status::text from public.github_username_requests where id = :'r'), 'CANCELLED', 'a student can withdraw their request');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.request_github_username_change('after-cancel') is not null, true, 'and ask again afterwards');
rollback;

begin; reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws_msg($$select public.request_github_username_change('xstudent2')$$, 'TS409', 'GITHUB_USERNAME_TAKEN', 'a username already used by another student is refused');
select test.throws_msg($$select public.request_github_username_change('XSTUDENT2')$$, 'TS409', 'GITHUB_USERNAME_TAKEN', 'whatever the letter case');
select test.throws($$select public.request_github_username_change('xstudent1')$$, 'TS400', 'asking for the username you already have is refused');
select test.throws($$select public.request_github_username_change('XStudent1')$$, 'TS400', 'whatever the letter case');
select test.throws($$select public.request_github_username_change('has space')$$, 'TS400', 'a username with a space is refused');
select test.throws($$select public.request_github_username_change('@someone')$$, 'TS400', 'or with an @');
select test.throws($$select public.request_github_username_change('-leading')$$, 'TS400', 'or a leading hyphen');
select test.throws($$select public.request_github_username_change('double--hyphen')$$, 'TS400', 'or a double hyphen');
select test.throws($$select public.request_github_username_change(repeat('a', 40))$$, 'TS400', 'or one longer than 39 characters');
select test.throws($$select public.request_github_username_change('')$$, 'TS400', 'or an empty one');
select test.throws($$select public.request_github_username_change(null)$$, 'TS400', 'or none');
select test.throws($$select public.request_github_username_change('ok-name', repeat('r', 501))$$, 'TS400', 'a reason over 500 characters is refused');
select test.eq(test.count('select 1 from public.github_username_requests'), 0::bigint, 'refused requests leave nothing behind');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.request_github_username_change('mod-name')$$, 'TS403', 'a moderator has no GitHub username to change');
select test.as_anon();
select test.throws($$select public.request_github_username_change('anon-name')$$, '42501', 'a signed-out visitor cannot ask');
reset role;
update public.profiles set status = 'SUSPENDED', suspension_reason = 'test' where id = 'c4000000-0000-0000-0000-000000000001';
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws_msg($$select public.request_github_username_change('fresh-name')$$, 'TS403', 'ACCOUNT_SUSPENDED', 'a suspended student cannot ask');
rollback;

------------------------------------------------------------------ deciding
begin; reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.request_github_username_change('new-name-1') as r \gset
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.decide_github_username_change('$$ || :'r' || $$', true)$$, 'TS404', 'a moderator of another cohort cannot decide (404)');
select test.eq(test.count('select 1 from public.github_username_requests'), 0::bigint, 'nor see the request');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.throws($$select public.decide_github_username_change('$$ || :'r' || $$', true)$$, 'TS404', 'another student cannot decide');
select test.eq(test.count('select 1 from public.github_username_requests'), 0::bigint, 'nor see it');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.decide_github_username_change('$$ || :'r' || $$', true)$$, 'TS404', 'the student cannot approve their own request');
select test.eq(test.count('select 1 from public.github_username_requests'), 1::bigint, 'but sees it');
select test.as_anon();
select test.throws($$select public.decide_github_username_change(gen_random_uuid(), true)$$, '42501', 'a signed-out visitor cannot decide');

select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.github_username_requests'), 1::bigint, 'the moderator of the course sees it');
select test.throws($$select public.decide_github_username_change(gen_random_uuid(), true)$$, 'TS404', 'an unknown request is a 404');
select public.decide_github_username_change(:'r', true, 'Checked the account.');
reset role;
select test.eq((select github_username from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'new-name-1', 'approval changes the username');
select test.eq((select status::text || ' ' || decision_note || ' ' || decided_by::text from public.github_username_requests where id = :'r'), 'APPROVED Checked the account. b4000000-0000-0000-0000-000000000001', 'and records who decided and why');
select test.eq((select decided_at is not null from public.github_username_requests where id = :'r'), true, 'and when');
select test.eq(test.note_count('c4000000-0000-0000-0000-000000000001', 'GITHUB_CHANGE_APPROVED'), 1::bigint, 'the student is told');
select test.eq((select count(*) from public.audit_logs where entity_type = 'profiles' and entity_id = 'c4000000-0000-0000-0000-000000000001' and actor_id = 'b4000000-0000-0000-0000-000000000001'), 1::bigint, 'the change is audited with the moderator as actor');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.decide_github_username_change('$$ || :'r' || $$', false)$$, 'TS409', 'a request already decided cannot be decided again');
rollback;

begin; reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.request_github_username_change('new-name-1') as r \gset
select test.as_user('a4000000-0000-0000-0000-000000000001');
select public.decide_github_username_change(:'r', false, 'That is not your own account.');
reset role;
select test.eq((select github_username from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'xstudent1', 'a rejection leaves the username alone');
select test.eq((select status::text from public.github_username_requests where id = :'r'), 'REJECTED', 'and is recorded');
select test.eq((select payload ->> 'note' from public.notifications where type = 'GITHUB_CHANGE_REJECTED'), 'That is not your own account.', 'the student is told why');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.request_github_username_change('another-try') is not null, true, 'after a rejection the student may ask again');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.throws($$select public.decide_github_username_change('$$ || :'r' || $$', true, repeat('n', 501))$$, 'TS409', 'a decided request stays decided (the note limit is checked only for open ones)');
rollback;

begin; reset role;
-- Someone else takes the name between the request and the approval.
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.request_github_username_change('contested-name') as r \gset
reset role;
update public.profiles set github_username = 'contested-name' where id = 'c4000000-0000-0000-0000-000000000002';
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws_msg($$select public.decide_github_username_change('$$ || :'r' || $$', true)$$, 'TS409', 'GITHUB_USERNAME_TAKEN', 'approval is refused if the name was taken in the meantime');
reset role;
select test.eq((select status::text from public.github_username_requests where id = :'r'), 'PENDING', 'the request stays open, and the username is unchanged');
select test.eq((select github_username from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'xstudent1', 'for the requester');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.decide_github_username_change(:'r', false, 'Already in use.');
reset role;
select test.eq((select status::text from public.github_username_requests where id = :'r'), 'REJECTED', 'it can still be rejected');
rollback;

begin; reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.request_github_username_change('note-test') as r \gset
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.decide_github_username_change('$$ || :'r' || $$', true, repeat('n', 501))$$, 'TS400', 'a decision note over 500 characters is refused');
reset role;
select test.eq((select status::text from public.github_username_requests where id = :'r'), 'PENDING', 'and the request is still waiting');
rollback;

------------------------------------------------------------------ nobody changes it any other way
begin; reset role;
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$update public.profiles set github_username = 'sneaky' where id = auth.uid()$$, '42501', 'a student still cannot change the username directly');
select test.throws($$insert into public.github_username_requests (student_id, new_username, status) values (auth.uid(), 'sneaky', 'APPROVED')$$, '42501', 'nor write an approved request');
select test.throws($$update public.github_username_requests set status = 'APPROVED'$$, '42501', 'nor approve one by editing the table');
select test.throws($$delete from public.github_username_requests$$, '42501', 'nor delete one');
select test.as_user('b4000000-0000-0000-0000-000000000001');
update public.profiles set github_username = 'sneaky' where id = 'c4000000-0000-0000-0000-000000000001';       -- matches no rows for a moderator
reset role;
select test.eq((select github_username from public.profiles where id = 'c4000000-0000-0000-0000-000000000001'), 'xstudent1', 'a moderator cannot edit it directly either: the update changes nothing');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.as_anon();
select test.throws($$select 1 from public.github_username_requests$$, '42501', 'a signed-out visitor cannot read requests');
rollback;

------------------------------------------------------------------ what the moderator screen embeds
reset role;
-- The admin app embeds student and decider names through these foreign keys; renaming them would break the page.
select test.eq((select count(*) from pg_constraint where conname in ('github_username_requests_student_id_fkey', 'github_username_requests_decided_by_fkey')), 2::bigint, 'the foreign keys the requests page embeds exist under their expected names');

select 'ALL GITHUB USERNAME REQUEST DATABASE TESTS PASSED' as result;
