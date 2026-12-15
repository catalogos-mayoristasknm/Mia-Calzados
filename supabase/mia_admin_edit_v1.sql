begin;
alter table public.mia_variants add column if not exists available boolean not null default true;

-- Un mismo commit para producto y combinaciones. No toca stock/SKU
-- ni borra opciones (un calce agotado puede volver al catálogo).
create or replace function public.mia_admin_save_product_v1(
 p_product_id uuid, p_product jsonb, p_variants jsonb
)
returns uuid
language plpgsql security invoker set search_path=''
as $fn$
declare
 current_product public.mia_products%rowtype;
 product_fields public.mia_products%rowtype;
 row_input jsonb;
 saved_id uuid;
begin
 if auth.uid() is null or not exists (
  select 1 from public.mia_admins a where a.user_id=auth.uid()
 ) then
  raise exception 'No tenés permiso para editar el catálogo.' using errcode='42501';
 end if;
 if p_product is null or jsonb_typeof(p_product) <> 'object'
  or p_variants is null or jsonb_typeof(p_variants) <> 'array'
  or octet_length(p_product::text) > 32768 or octet_length(p_variants::text) > 1048576 then
  raise exception 'Los datos del producto no son válidos.' using errcode='22023';
 end if;
 if p_product_id is not null then
  select * into current_product from public.mia_products p where p.id=p_product_id for update;
  if not found then raise exception 'El producto ya no existe.' using errcode='22023'; end if;
 else
  current_product := jsonb_populate_record(null::public.mia_products,
   '{"description":"","category":"Calzados","audience":"Todos","active":true,"sold_out":false,"sort_order":0}'::jsonb);
 end if;

 -- Populate only editable fields, preserving those omitted by the editor.
 select * into product_fields from jsonb_populate_record(current_product, p_product);
 if nullif(btrim(product_fields.name),'') is null or length(product_fields.name)>240
  or product_fields.price is null or product_fields.price <= 0
  or product_fields.price::text in ('NaN','Infinity','-Infinity')
  or (product_fields.price_from_3 is not null and
      (product_fields.price_from_3 <= 0 or product_fields.price_from_3 > product_fields.price))
  or (product_fields.price_dozen is not null and
      (product_fields.price_dozen <= 0 or product_fields.price_dozen > coalesce(product_fields.price_from_3,product_fields.price)*12))
  or product_fields.description is null or length(product_fields.description)>5000
  or nullif(btrim(product_fields.category),'') is null or length(product_fields.category)>120
  or nullif(btrim(product_fields.audience),'') is null or length(product_fields.audience)>120
  or product_fields.active is null or product_fields.sold_out is null
  or product_fields.sort_order is null
  or (product_fields.image_url is not null and
      (length(product_fields.image_url)>4096 or product_fields.image_url !~* '^https?://[^[:space:]]+$')) then
  raise exception 'Revisá el nombre, la foto y los precios del modelo.' using errcode='22023';
 end if;

 if p_product_id is null then
  insert into public.mia_products(name,description,category,audience,price,image_url,active,sort_order,price_from_3,price_dozen,sold_out)
  values(product_fields.name,product_fields.description,product_fields.category,product_fields.audience,
   product_fields.price,product_fields.image_url,product_fields.active,product_fields.sort_order,
   product_fields.price_from_3,product_fields.price_dozen,product_fields.sold_out) returning id into saved_id;
 else
  saved_id:=p_product_id;
  if p_product <> '{}'::jsonb then
   update public.mia_products set name=product_fields.name,description=product_fields.description,
    category=product_fields.category,audience=product_fields.audience,price=product_fields.price,image_url=product_fields.image_url,
    active=product_fields.active,sort_order=product_fields.sort_order,price_from_3=product_fields.price_from_3,
    price_dozen=product_fields.price_dozen,sold_out=product_fields.sold_out where id=p_product_id;
  end if;
 end if;

 for row_input in select value from jsonb_array_elements(p_variants) loop
  if jsonb_typeof(row_input)<>'object' or jsonb_typeof(row_input->'size') is distinct from 'string'
   or jsonb_typeof(row_input->'color') is distinct from 'string'
   or jsonb_typeof(row_input->'available') is distinct from 'boolean'
   or length(btrim(row_input->>'size')) not between 1 and 120
   or length(btrim(row_input->>'color')) not between 1 and 120 then
   raise exception 'Revisá los calces y colores del modelo.' using errcode='22023';
  end if;
  insert into public.mia_variants(product_id,size,color,available)
  values(saved_id,btrim(row_input->>'size'),btrim(row_input->>'color'),(row_input->>'available')::boolean)
  on conflict(product_id,size,color) do update set available=excluded.available;
 end loop;
 return saved_id;
end;
$fn$;
revoke all on function public.mia_admin_save_product_v1(uuid,jsonb,jsonb) from public, anon, authenticated;
grant execute on function public.mia_admin_save_product_v1(uuid,jsonb,jsonb) to authenticated;
notify pgrst, 'reload schema';
commit;
