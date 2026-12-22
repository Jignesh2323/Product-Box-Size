-- Vyapar Stock -> Product Box Size: LIVE stock push. Stock ka yahi ek rasta hai.
--
-- Ye file Vyapar Stock ke apne Supabase project (cagfbzziahdeonkqstrp) me
-- chalti hai, app ke project me nahi. Wahan har entry par app_changes.seq
-- badhta hai (trg_bump_changes). Har 30 second ek cron job seq dekhta hai;
-- badla ho to sirf jin items ka stock ya live/band nishan badla hai unhe app
-- ke pbs_vyapar_items me upsert karta hai.
--
-- is_active = Vyapar Stock me item chalu hai aur delete nahi hua.
-- Har ghante :32 par poora stock dobara jata hai (force); usi run me jo row
-- chhui hi nahi gayi wo Vyapar Stock me hai hi nahi -> band.
--
-- Pehle stock Sandip dashboard ke raste aata tha (roz 11 baje,
-- push_vyapar_to_box_app, project klugcmyhcpyyqyiykvqw). Wo 22 Dec 2026 ko
-- hata diya gaya; ye file uski jagah hai.
--
-- Lagaya: 22 Dec 2026.

create extension if not exists pg_cron;
create extension if not exists http with schema extensions;

create table if not exists public.pbs_live_sent (
  item_name text primary key,
  stock     numeric not null,
  active    boolean,
  sent_at   timestamptz not null default now()
);
alter table public.pbs_live_sent add column if not exists active boolean;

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
  hdrs    http_header[];
  cur_off int := 0;
  n       int;
  total   int;
  gone    int := 0;
begin
  select seq into cur_seq from app_changes where id = 1;
  select last_seq into old_seq from pbs_live_state where id = 1;
  if not force and cur_seq is not distinct from old_seq then
    return 'no change';
  end if;

  ts := to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');

  drop table if exists _pbs_delta;
  create temp table _pbs_delta on commit drop as
    select c.item_name, c.stock, c.active
      from (select distinct on (i.name)
                   i.name as item_name, coalesce(s.stock, 0) as stock,
                   (i.active and i.deleted_at is null) as active
              from items i
              left join item_stock s on s.item_id = i.id
             -- ek hi naam do baar ho (delete karke dobara banaya) to chalu wala lo
             order by i.name, (i.deleted_at is not null), i.id desc) c
      left join pbs_live_sent p on p.item_name = c.item_name
     where force or p.item_name is null
        or p.stock is distinct from c.stock or p.active is distinct from c.active;

  select count(*) into n from _pbs_delta;
  select count(distinct name) into total from items;

  hdrs := array[http_header('apikey', app_key),
                http_header('Authorization', 'Bearer ' || app_key)];

  if n > 0 then
    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '15000');
    loop
      select jsonb_agg(jsonb_build_object(
               'item_name',     t.item_name,
               'current_stock', round(t.stock)::bigint,  -- app me ye column integer hai
               'is_active',     t.active,
               'synced_at',     ts,
               'source_at',     ts))
        into batch
        from (select * from _pbs_delta order by item_name
              offset cur_off limit batch_n) t;

      exit when batch is null;

      select * into resp from http((
        'post', app_url,
        hdrs || http_header('Prefer', 'resolution=merge-duplicates,return=minimal'),
        'application/json', batch::text)::http_request);

      -- Fail hua to poora kaam rollback: agla tick dobara koshish karega.
      if resp.status < 200 or resp.status > 299 then
        raise exception 'live push fail (offset %): HTTP % -- %',
          cur_off, resp.status, left(coalesce(resp.content, ''), 300);
      end if;

      cur_off := cur_off + batch_n;
    end loop;

    insert into pbs_live_sent (item_name, stock, active, sent_at)
         select item_name, stock, active, now() from _pbs_delta
    on conflict (item_name) do update
            set stock = excluded.stock, active = excluded.active, sent_at = excluded.sent_at;
  end if;

  -- Poori list gayi ho tabhi: jo row is run ne chhui nahi wo Vyapar Stock me
  -- nahi hai -> ab live nahi. Chhoti list par ye nahi chalta, warna aadhe
  -- data par sab band ho jaye.
  if force and n = total and total >= 100 then
    select * into resp from http((
      'patch',
      app_url || '?is_active=eq.true&synced_at=lt.' || ts,
      hdrs || http_header('Prefer', 'return=representation'),
      'application/json',
      jsonb_build_object('is_active', false, 'synced_at', ts)::text)::http_request);
    if resp.status < 200 or resp.status > 299 then
      raise exception 'gaayab items mark karne me fail: HTTP % -- %',
        resp.status, left(coalesce(resp.content, ''), 300);
    end if;
    gone := coalesce(jsonb_array_length(resp.content::jsonb), 0);
  end if;

  update pbs_live_state
     set last_seq = cur_seq, last_run = now(), last_rows = n
   where id = 1;

  return format('pushed %s items (seq %s), gone %s', n, cur_seq, gone);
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
