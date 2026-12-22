-- Vyapar Stock -> Product Box Size: LIVE stock push.
--
-- Ye file Vyapar Stock ke apne Supabase project (cagfbzziahdeonkqstrp) me
-- chalti hai, app ke project me nahi. Wahan har entry par app_changes.seq
-- badhta hai (trg_bump_changes). Har 30 second ek cron job seq dekhta hai;
-- badla ho to sirf jin items ka stock badla hai unhe app ke
-- pbs_vyapar_items me upsert karta hai.
--
-- Sirf current_stock / synced_at / source_at bheje jate hain. is_active ko
-- haath nahi lagta -- wo Sandip dashboard ka apna hisaab hai aur roz 11 baje
-- wala push (vyapar_cron.sql) use sambhalta hai. Wo push 9 baje ka data
-- bhejta hai, isliye har ghante :32 par yahan se poora stock dobara jata hai
-- taaki purana number live wale ko dhak na sake.
--
-- Lagaya: 22 Dec 2026.

create extension if not exists pg_cron;
create extension if not exists http with schema extensions;

create table if not exists public.pbs_live_sent (
  item_name text primary key,
  stock     numeric not null,
  sent_at   timestamptz not null default now()
);

create table if not exists public.pbs_live_state (
  id        int primary key check (id = 1),
  last_seq  bigint not null default -1,
  last_run  timestamptz,
  last_rows int
);
insert into public.pbs_live_state (id) values (1) on conflict do nothing;

alter table public.pbs_live_sent  enable row level security;
alter table public.pbs_live_state enable row level security;
revoke all on table public.pbs_live_sent  from anon, authenticated;
revoke all on table public.pbs_live_state from anon, authenticated;

create or replace function public.push_stock_live(force boolean default false)
returns text
language plpgsql
security definer
set search_path = public, extensions
as $fn$
declare
  app_url constant text := 'https://genlxypyehcpxatcsiut.supabase.co/rest/v1/pbs_vyapar_items';
  -- Publishable key -- wahi jo app ke index.html me ship hoti hai.
  app_key constant text := 'sb_publishable_pxE-irYl9twtYkk2UDi38g_NWkaW4jP';
  batch_n constant int  := 300;
  cur_seq bigint;
  old_seq bigint;
  ts      text;
  batch   jsonb;
  resp    http_response;
  cur_off int := 0;
  n       int;
begin
  select seq into cur_seq from app_changes where id = 1;
  select last_seq into old_seq from pbs_live_state where id = 1;
  if not force and cur_seq is not distinct from old_seq then
    return 'no change';
  end if;

  ts := to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');

  drop table if exists _pbs_delta;
  create temp table _pbs_delta on commit drop as
    select c.item_name, c.stock
      from (select distinct on (i.name)
                   i.name as item_name, coalesce(s.stock, 0) as stock
              from items i
              left join item_stock s on s.item_id = i.id
             -- ek hi naam do baar ho (delete karke dobara banaya) to chalu wala lo
             order by i.name, (i.deleted_at is not null), i.id desc) c
      left join pbs_live_sent p on p.item_name = c.item_name
     where force or p.item_name is null or p.stock is distinct from c.stock;

  select count(*) into n from _pbs_delta;

  if n > 0 then
    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '15000');
    loop
      select jsonb_agg(jsonb_build_object(
               'item_name',     t.item_name,
               'current_stock', round(t.stock)::bigint,  -- app me ye column integer hai
               'synced_at',     ts,
               'source_at',     ts))
        into batch
        from (select * from _pbs_delta order by item_name
              offset cur_off limit batch_n) t;

      exit when batch is null;

      select * into resp from http((
        'post', app_url,
        array[http_header('apikey', app_key),
              http_header('Authorization', 'Bearer ' || app_key),
              http_header('Prefer', 'resolution=merge-duplicates,return=minimal')],
        'application/json', batch::text)::http_request);

      -- Fail hua to poora kaam rollback: agla tick dobara koshish karega.
      if resp.status < 200 or resp.status > 299 then
        raise exception 'live push fail (offset %): HTTP % -- %',
          cur_off, resp.status, left(coalesce(resp.content, ''), 300);
      end if;

      cur_off := cur_off + batch_n;
    end loop;

    insert into pbs_live_sent (item_name, stock, sent_at)
         select item_name, stock, now() from _pbs_delta
    on conflict (item_name) do update
            set stock = excluded.stock, sent_at = excluded.sent_at;
  end if;

  update pbs_live_state
     set last_seq = cur_seq, last_run = now(), last_rows = n
   where id = 1;

  return format('pushed %s items (seq %s)', n, cur_seq);
end;
$fn$;

revoke all on function public.push_stock_live(boolean) from public;
revoke all on function public.push_stock_live(boolean) from anon;
revoke all on function public.push_stock_live(boolean) from authenticated;

-- Dobara chalane par purane job pehle hatao, warna do baar chalenge.
select cron.unschedule(jobid) from cron.job
 where jobname in ('pbs_live_stock', 'pbs_live_stock_full', 'pbs_live_cron_cleanup');

select cron.schedule('pbs_live_stock', '30 seconds',
                     'select public.push_stock_live()');
select cron.schedule('pbs_live_stock_full', '32 * * * *',
                     'select public.push_stock_live(true)');
-- Har 30 second ki run ka record jama na ho.
select cron.schedule('pbs_live_cron_cleanup', '15 3 * * *',
                     $$delete from cron.job_run_details where end_time < now() - interval '1 day'$$);

-- Haal dekhne ke liye:
--   select * from public.pbs_live_state;
--   select * from cron.job_run_details where status <> 'succeeded' order by start_time desc limit 10;
-- Band karne ke liye:
--   select cron.unschedule(jobid) from cron.job where jobname like 'pbs_live%';
