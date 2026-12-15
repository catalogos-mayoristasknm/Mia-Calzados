create schema if not exists mia_stats_internal;
revoke all on schema mia_stats_internal from public, anon, authenticated;
grant usage on schema mia_stats_internal to anon, authenticated;

create table if not exists mia_stats_internal.signals (
  day date not null,
  browser_id uuid not null,
  signal smallint not null check (signal between 0 and 3),
  product_id uuid not null,
  product_name text,
  primary key (day, browser_id, signal, product_id)
);
create table if not exists mia_stats_internal.intake (
  day date primary key,
  accepted integer not null check (accepted >= 0)
);
alter table mia_stats_internal.signals enable row level security;
alter table mia_stats_internal.intake enable row level security;
revoke all on mia_stats_internal.signals, mia_stats_internal.intake from public, anon, authenticated;

create or replace function mia_stats_internal.record_signals(
  p_browser uuid, p_signals jsonb
) returns boolean
language plpgsql security definer set search_path = ''
as $body$
declare
  local_day date := (pg_catalog.now() at time zone 'America/Argentina/Cordoba')::date;
  none_id constant uuid := '00000000-0000-0000-0000-000000000000';
  signal_count integer;
begin
  if p_browser is null or p_browser = none_id or p_signals is null
    or pg_catalog.jsonb_typeof(p_signals) is distinct from 'array' then return false; end if;
  signal_count := pg_catalog.jsonb_array_length(p_signals);
  if signal_count not between 1 and 120
    or pg_catalog.octet_length(p_signals::text) > 12288 then return false; end if;
  if exists(select 1 from pg_catalog.jsonb_array_elements(p_signals) as x(e)
    where pg_catalog.jsonb_typeof(e) is distinct from 'array') then return false; end if;
  if exists(select 1 from pg_catalog.jsonb_array_elements(p_signals) as x(e)
    where not ((e = '[0]'::jsonb) or
      (pg_catalog.jsonb_array_length(e)=2 and (e->0) in ('1','2','3')
       and pg_catalog.jsonb_typeof(e->1)='string'
       and (e->>1) ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'))) then return false; end if;

  insert into mia_stats_internal.intake as i values(local_day,signal_count+1)
  on conflict(day) do update set accepted=i.accepted+excluded.accepted
  where i.accepted+excluded.accepted <= 24999;
  if not found then return false; end if;

  insert into mia_stats_internal.signals values(local_day,p_browser,0,none_id,null)
  on conflict do nothing;
  insert into mia_stats_internal.signals(day,browser_id,signal,product_id,product_name)
  select distinct local_day,p_browser,(e->>0)::smallint,p.id,p.name
    from pg_catalog.jsonb_array_elements(p_signals) as x(e)
    join public.mia_products p on p.id=(e->>1)::uuid and p.active
    where (e->0) in ('1','2','3')
  on conflict do nothing;
  if pg_catalog.random()<0.01 then
    delete from mia_stats_internal.signals where day < local_day-89;
    delete from mia_stats_internal.intake where day < local_day-1;
  end if;
  return true;
end;
$body$;

create or replace function mia_stats_internal.dashboard(p_days integer)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $body$
declare
  local_day date := (pg_catalog.now() at time zone 'America/Argentina/Cordoba')::date;
  day_start date;
  report jsonb;
begin
  if auth.uid() is null or not exists(select 1 from public.mia_admins a where a.user_id=auth.uid()) then
    raise exception 'No autorizado' using errcode='42501';
  end if;
  if p_days is null or p_days not in (7,30,90) then
    raise exception 'Período inválido' using errcode='22023';
  end if;
  day_start := local_day - (p_days-1);
  with selected as materialized (
    select * from mia_stats_internal.signals where day between day_start and local_day
  ), series as (
    select (day_start+s.n) as local_date, count(v.browser_id) as visits
     from pg_catalog.generate_series(0,p_days-1) s(n)
     left join selected v on v.signal=0 and v.day=day_start+s.n
     group by s.n
  ), ranking as (
    select x.product_id,
      coalesce(p.name,max(x.product_name),'Modelo eliminado') as name,
      count(*) filter(where x.signal=1) as opens,
      count(*) filter(where x.signal=2) as cart,
      count(*) filter(where x.signal=3) as inquiries,
      count(distinct x.browser_id) as interested
    from selected x left join public.mia_products p on p.id=x.product_id
    where x.signal>0 group by x.product_id,p.name
  )
  select pg_catalog.jsonb_build_object(
    'visitors',(select count(distinct browser_id) from selected where signal=0),
    'visits',(select count(*) from selected where signal=0),
    'opens',(select count(*) from selected where signal=1),
    'cart',(select count(*) from selected where signal=2),
    'inquiries',(select count(distinct browser_id) from selected where signal=3),
    'daily',(select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('date',local_date,'visits',visits) order by local_date) from series),
    'products',coalesce((select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id',product_id,'name',name,'opens',opens,'cart',cart,'inquiries',inquiries,'interested',interested)
       order by interested desc,inquiries desc,cart desc,opens desc,name) from ranking),'[]'::jsonb))
  into report;
  return report;
end;
$body$;

create or replace function public.mia_record_signals_v1(p_browser uuid,p_signals jsonb)
returns boolean language sql security invoker set search_path = ''
as $body$ select mia_stats_internal.record_signals(p_browser,p_signals); $body$;
create or replace function public.mia_stats_dashboard_v1(p_days integer)
returns jsonb language sql stable security invoker set search_path = ''
as $body$ select mia_stats_internal.dashboard(p_days); $body$;

revoke all on function mia_stats_internal.record_signals(uuid,jsonb),public.mia_record_signals_v1(uuid,jsonb) from public,anon,authenticated;
grant execute on function mia_stats_internal.record_signals(uuid,jsonb),public.mia_record_signals_v1(uuid,jsonb) to anon,authenticated;
revoke all on function mia_stats_internal.dashboard(integer),public.mia_stats_dashboard_v1(integer) from public,anon,authenticated;
grant execute on function mia_stats_internal.dashboard(integer),public.mia_stats_dashboard_v1(integer) to authenticated;
notify pgrst, 'reload schema';
