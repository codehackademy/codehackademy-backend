-- Opt in only after hosted acceptance. Execute as database owner.
-- Store the canonical Supabase project URL (no trailing slash) and a matching
-- random worker secret as Vault entries named below. No plaintext secret in cron.
do $$
begin
  if not exists(select 1 from vault.decrypted_secrets where name='arbiter_worker_secret' and length(decrypted_secret)>=32)
    or not exists(select 1 from vault.decrypted_secrets where name='arbiter_project_url'
      and decrypted_secret ~ '^https://[a-z0-9]+[.]supabase[.]co$') then
    raise exception 'Check the worker Vault configuration';
  end if;
  perform cron.schedule('arbiter-evaluation-worker','5 seconds',$job$
    select net.http_post(
      url:=u.decrypted_secret||'/functions/v1/dispatch-evaluations',
      headers:=jsonb_build_object('Authorization','Bearer '||s.decrypted_secret,'Content-Type','application/json'),
      body:='{}'::jsonb,timeout_milliseconds:=20000)
    from vault.decrypted_secrets u cross join vault.decrypted_secrets s
    where u.name='arbiter_project_url' and u.decrypted_secret ~ '^https://[a-z0-9]+[.]supabase[.]co$'
      and s.name='arbiter_worker_secret' and length(s.decrypted_secret)>=32
      and exists(select 1 from pgmq.q_arbiter_jobs where vt<=clock_timestamp());
  $job$);
end $$;
