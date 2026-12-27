-- Test cluster only. Stand-in for transactional send, read with visibility, archive.
create schema pgmq;
create table pgmq.test_messages(id bigserial primary key,queue text,body jsonb,visible timestamptz,archived boolean default false);
create function pgmq.create(text) returns void language plpgsql as $$begin return; end$$;
create function pgmq.send(text,jsonb,integer default 0) returns bigint language sql as $$
 insert into pgmq.test_messages(queue,body,visible) values($1,$2,clock_timestamp()+make_interval(secs=>$3)) returning id $$;
create function pgmq.read(text,integer,integer) returns table(msg_id bigint,message jsonb) language sql as $$
 update pgmq.test_messages set visible=clock_timestamp()+make_interval(secs=>$2)
 where id in (select id from pgmq.test_messages where queue=$1 and not archived and visible<=clock_timestamp()
 order by id limit $3 for update skip locked) returning id,body $$;
create function pgmq.archive(text,bigint) returns boolean language sql as $$
 update pgmq.test_messages set archived=true where queue=$1 and id=$2 returning true $$;
