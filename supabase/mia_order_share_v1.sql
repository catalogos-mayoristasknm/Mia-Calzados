begin;
create schema if not exists mia_order_internal;
revoke all on schema mia_order_internal from public, anon, authenticated;
grant usage on schema mia_order_internal to anon, authenticated;

create table if not exists mia_order_internal.share (
  token uuid primary key default pg_catalog.gen_random_uuid(),
  created_at timestamptz not null default pg_catalog.now(),
  rows jsonb not null,
  payload_bytes integer not null check (payload_bytes > 0)
);
create index if not exists mia_order_share_created_idx on mia_order_internal.share(created_at);
alter table mia_order_internal.share enable row level security;
revoke all on table mia_order_internal.share from public, anon, authenticated;

create or replace function mia_order_internal.create_share(p_items jsonb)
returns uuid
language plpgsql security definer set search_path = ''
as $fn$
declare
  item jsonb;
  qty numeric;
  total_rows integer;
  snapshot jsonb;
  new_token uuid;
  bytes integer;
  recent_count bigint;
  recent_bytes bigint;
  retained_bytes bigint;
begin
  if p_items is null or pg_catalog.jsonb_typeof(p_items) is distinct from 'array'
     or pg_catalog.octet_length(p_items::text) > 2097152 then
    raise exception 'Detalle de pedido inválido' using errcode = '22023';
  end if;
  total_rows := pg_catalog.jsonb_array_length(p_items);
  if total_rows = 0 then
    raise exception 'Pedido vacío' using errcode = '22023';
  end if;

  for item in select value from pg_catalog.jsonb_array_elements(p_items) loop
    if pg_catalog.jsonb_typeof(item) is distinct from 'array' then
      raise exception 'Renglón inválido' using errcode = '22023';
    end if;
    if pg_catalog.jsonb_array_length(item) not in (2, 4)
       or pg_catalog.jsonb_typeof(item->0) is distinct from 'string'
       or (item->>0) !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
       or pg_catalog.jsonb_typeof(item->1) is distinct from 'number' then
      raise exception 'Renglón inválido' using errcode = '22023';
    end if;
    qty := (item->>1)::numeric;
    if qty < 1 or qty > 9007199254740991 or qty <> pg_catalog.trunc(qty) then
      raise exception 'Cantidad inválida' using errcode = '22023';
    end if;
    if pg_catalog.jsonb_array_length(item) = 2 then
      if pg_catalog.mod(qty, 12) <> 0 then
        raise exception 'Docena inválida' using errcode = '22023';
      end if;
    elsif pg_catalog.jsonb_typeof(item->2) is distinct from 'string'
       or pg_catalog.jsonb_typeof(item->3) is distinct from 'string'
       or pg_catalog.length(item->>2) not between 1 and 256
       or pg_catalog.length(item->>3) not between 1 and 256 then
      raise exception 'Talle o color inválido' using errcode = '22023';
    end if;
  end loop;

  select pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_array(p.id::text, p.name, (r.item->>1)::numeric,
      r.item->>2, r.item->>3, p.image_url) order by r.ord)
  into snapshot
  from pg_catalog.jsonb_array_elements(p_items) with ordinality r(item, ord)
  join public.mia_products p on p.id = (r.item->>0)::uuid
  where p.active is true and coalesce(p.sold_out, false) is false;

  if snapshot is null or pg_catalog.jsonb_array_length(snapshot) is distinct from total_rows then
    raise exception 'Un modelo ya no está disponible' using errcode = '22023';
  end if;
  bytes := pg_catalog.octet_length(snapshot::text);
  if bytes > 8388608 then
    raise exception 'El detalle supera el tamaño máximo' using errcode = '22023';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(1562843413, 807512);
  delete from mia_order_internal.share
    where created_at <= pg_catalog.now() - interval '90 days';
  select count(*), coalesce(sum(payload_bytes), 0)
    into recent_count, recent_bytes
    from mia_order_internal.share where created_at > pg_catalog.now() - interval '1 hour';
  select coalesce(sum(payload_bytes), 0) into retained_bytes from mia_order_internal.share;
  if recent_count >= 300 or recent_bytes + bytes > 16777216 or retained_bytes + bytes > 201326592 then
    raise exception 'Demasiadas solicitudes. Reintentá más tarde.' using errcode = 'P0001';
  end if;

  insert into mia_order_internal.share(rows, payload_bytes) values (snapshot, bytes) returning token into new_token;
  return new_token;
end;
$fn$;

create or replace function mia_order_internal.read_share(p_token uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $fn$
  select rows from mia_order_internal.share
  where token = p_token and created_at > pg_catalog.now() - interval '90 days';
$fn$;

-- The Data API exposes only these invoker wrappers. The token itself is the read capability.
create or replace function public.mia_create_order_share_v1(p_items jsonb)
returns uuid
language sql security invoker set search_path = ''
as $fn$ select mia_order_internal.create_share(p_items); $fn$;

create or replace function public.mia_get_order_share_v1(p_token uuid)
returns jsonb
language sql stable security invoker set search_path = ''
as $fn$ select mia_order_internal.read_share(p_token); $fn$;

revoke all on function mia_order_internal.create_share(jsonb) from public, anon, authenticated;
revoke all on function mia_order_internal.read_share(uuid) from public, anon, authenticated;
grant execute on function mia_order_internal.create_share(jsonb) to anon, authenticated;
grant execute on function mia_order_internal.read_share(uuid) to anon, authenticated;

revoke all on function public.mia_create_order_share_v1(jsonb) from public, anon, authenticated;
revoke all on function public.mia_get_order_share_v1(uuid) from public, anon, authenticated;
grant execute on function public.mia_create_order_share_v1(jsonb) to anon, authenticated;
grant execute on function public.mia_get_order_share_v1(uuid) to anon, authenticated;
notify pgrst, 'reload schema';
commit;
