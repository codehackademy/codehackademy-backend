-- Review links stay visible to their author (owner decision, replacing the "shown once, hash only" rule of spec 9.2).
--
-- Trade-off, stated plainly: the token is now stored in the database (previously only its SHA-256). It sits in a column that no
-- browser role may select (the column grant on review_links never included it), and the only way to read it is
-- my_review_link(), which returns it to the author of the submission and nobody else. A database backup or a person with
-- direct database access can therefore see tokens. A token only lets a signed-in student of the same cohort, who is not the
-- author, review one submission once, and it is revoked when the review is submitted, the submission is cancelled or
-- invalidated, or the author submits again. The SHA-256 is kept for lookup.

alter table public.review_links add column token text;

-- Idempotent: asking again returns the same link while it is open. The link is still "generated once" per submission.
create or replace function public.create_review_link(p_submission uuid) returns text language plpgsql security definer set search_path = public, extensions as $$
declare v_me uuid := auth.uid(); s public.submissions; v_mode public.judging_mode; v_link public.review_links; v_token text;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  select * into s from public.submissions where id = p_submission and student_id = v_me for update;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select judging_mode into v_mode from public.tasks where id = s.task_id;
  if v_mode <> 'PEER' or s.status <> 'AWAITING_REVIEW' then raise exception 'CONFLICT' using errcode = 'TS409'; end if;

  select * into v_link from public.review_links where submission_id = p_submission and link_type = 'PEER';
  if found then
    if v_link.closed_at is not null or v_link.used_at is not null then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
    if v_link.token is not null then return v_link.token; end if;
    -- A link created before tokens were kept cannot be recovered from its hash, so it is replaced; the old URL stops working.
    v_token := encode(gen_random_bytes(32), 'hex');
    update public.review_links set token = v_token, token_hash = sha256(convert_to(v_token, 'UTF8')) where id = v_link.id;
    return v_token;
  end if;

  v_token := encode(gen_random_bytes(32), 'hex');                         -- 256 bits
  insert into public.review_links (submission_id, token_hash, token, link_type, created_by)
  values (p_submission, sha256(convert_to(v_token, 'UTF8')), v_token, 'PEER', v_me);
  return v_token;
end $$;

-- The author's open review link, or null when there is none (not created yet, already used, or revoked).
create function public.my_review_link(p_submission uuid) returns text language plpgsql stable security definer set search_path = public as $$
declare v_me uuid := auth.uid(); v_token text;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not exists (select 1 from public.submissions where id = p_submission and student_id = v_me) then
    raise exception 'NOT_FOUND' using errcode = 'TS404';                 -- not the author: indistinguishable from missing
  end if;
  select l.token into v_token from public.review_links l
  where l.submission_id = p_submission and l.link_type = 'PEER' and l.closed_at is null and l.used_at is null;
  return v_token;
end $$;

revoke all on all functions in schema public from public;
grant execute on function public.my_review_link(uuid) to authenticated, service_role;
