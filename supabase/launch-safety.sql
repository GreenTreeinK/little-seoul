-- Little Seoul: additive catalogue and checkout safety upgrade. No existing orders deleted.
alter table public.little_seoul_products
  add column if not exists category text not null default 'home' check (category in ('wear','out','home','pet')),
  add column if not exists description_zh text not null default '',
  add column if not exists description_en text not null default '',
  add column if not exists image_path text not null default '',
  add column if not exists sample boolean not null default true;
update public.little_seoul_products p set category=v.cat, description_zh=v.zh, description_en=v.en
from (values ('bib','wear','日常配搭的簡約款式','A simple everyday accessory'),('pouch','out','整理外出時的小物件','Keep little essentials together'),('socks','wear','柔和色系的日常配搭','Soft colours for everyday outfits'),('shirt','wear','簡約色調，方便配搭','A neutral style for easy layering'),('bag','out','收納外出所需用品','Room for outing essentials'),('basket','home','整理家中的小物件','Keep little things organised')) v(id,cat,zh,en) where p.id=v.id and p.description_zh='';
alter table public.little_seoul_settings add column if not exists launch_ready boolean not null default false;
alter table public.little_seoul_orders
  add column if not exists is_test boolean,
  add column if not exists request_hash text,
  add column if not exists payment_snapshot jsonb,
  add column if not exists arrival_date date;
-- The one previously confirmed test order (preserve it, label it).
update public.little_seoul_orders set is_test=true where id='LS-202612-83A54DDABFA3' and is_test is null;
-- Keep launch OFF until policies and payment details are approved.
alter table public.little_seoul_settings add constraint little_seoul_launch_guard check (
  not real_orders or (launch_ready and btrim(account_holder)<>'' and btrim(payment_contact)<>'' and
  ((btrim(bank_name)<>'' and btrim(account_number)<>'') or btrim(fps_id)<>'')));
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values ('little-seoul-product-images','little-seoul-product-images',true,1500000,array['image/jpeg'])
on conflict (id) do nothing;
-- No browser write policy: only the authenticated admin endpoint can upload.
create or replace function public.little_seoul_create_order(
 p_order_id text,p_month text,p_revision integer,p_name text,p_phone text,p_address text,
 p_method text,p_items jsonb
) returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
 s public.little_seoul_settings%rowtype;
 existing public.little_seoul_orders%rowtype;
 prod public.little_seoul_products%rowtype;
 elem jsonb; q integer; v_total integer:=0; v_grams integer:=0; v_used bigint:=0;
 v_ids text[]:=array[]::text[]; v_items jsonb:='[]'::jsonb; v_payment jsonb;
 v_hash text; v_created timestamptz:=now(); v_status text:='pending'; v_test boolean;
 v_month text; v_arrival date; v_revision integer;
begin
 if p_order_id is null or p_order_id !~ '^LS-[0-9]{6}-[A-Z0-9]{6,24}$' then raise exception 'Invalid order id'; end if;
 if char_length(btrim(coalesce(p_name,''))) not between 1 and 80
 or char_length(btrim(coalesce(p_phone,''))) not between 5 and 40
 or char_length(btrim(coalesce(p_address,''))) not between 5 and 350 then raise exception 'Invalid recipient details'; end if;
 if p_method is null or p_method not in ('bank','fps') then raise exception 'Invalid payment method'; end if;
 if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items) not between 1 and 30 then raise exception 'Invalid items'; end if;
 v_hash:=encode(sha256(convert_to(jsonb_build_array(p_month,p_revision,btrim(p_name),btrim(p_phone),btrim(p_address),p_method,p_items)::text,'UTF8')),'hex');
 -- All catalogue, settings and order writes serialize on this row.
 select * into s from public.little_seoul_settings where id=1 for update;
 if not found then raise exception 'Store settings not found'; end if;
 select * into existing from public.little_seoul_orders where id=p_order_id;
 if found then
   if existing.request_hash is distinct from v_hash then raise exception 'ORDER_ID_CONFLICT'; end if;
   select coalesce(jsonb_agg(jsonb_build_object('id',product_id,'name',name_zh,'name_en',name_en,'price',price_hkd,'grams',grams_each,'qty',qty) order by product_id),'[]'::jsonb) into v_items from public.little_seoul_order_items where order_id=p_order_id;
   v_total:=existing.total_hkd; v_grams:=existing.grams; v_payment:=case when existing.status='pending' then existing.payment_snapshot else null end;
   v_status:=existing.status; v_created:=existing.created_at; v_test:=existing.is_test;
   v_month:=existing.month; v_arrival:=existing.arrival_date; v_revision:=existing.revision;
 else
   if p_month is distinct from s.month or p_revision is distinct from s.revision then raise exception 'ORDER_REFRESH_REQUIRED'; end if;
   if not s.open or (now() at time zone 'Asia/Hong_Kong')::date>s.cutoff then raise exception 'ORDER_CLOSED'; end if;
   v_test:=not s.real_orders; v_month:=s.month; v_arrival:=s.arrival; v_revision:=s.revision;
   if s.real_orders then
     if not s.launch_ready or btrim(s.account_holder)='' or btrim(s.payment_contact)='' then raise exception 'LAUNCH_NOT_READY'; end if;
     if p_method='bank' and (btrim(s.bank_name)='' or btrim(s.account_number)='') then raise exception 'PAYMENT_METHOD_UNAVAILABLE'; end if;
     if p_method='fps' and btrim(s.fps_id)='' then raise exception 'PAYMENT_METHOD_UNAVAILABLE'; end if;
     if p_method='bank' then v_payment:=jsonb_build_object('bank',s.bank_name,'holder',s.account_holder,'account',s.account_number,'contact',s.payment_contact);
     else v_payment:=jsonb_build_object('fps',s.fps_id,'holder',s.account_holder,'contact',s.payment_contact); end if;
     if (select count(*) from public.little_seoul_orders where month=s.month and status='pending' and is_test=false and phone=btrim(p_phone))>=3 then raise exception 'TOO_MANY_PENDING'; end if;
   end if;
   for elem in select value from jsonb_array_elements(p_items) loop
     if elem->>'id' is null or (elem->>'id')=any(v_ids) then raise exception 'Invalid item'; end if;
     v_ids:=array_append(v_ids,elem->>'id');
     if coalesce(elem->>'qty','') !~ '^[0-9]{1,2}$' then raise exception 'Invalid quantity'; end if;
     q:=(elem->>'qty')::integer;
     if q not between 1 and 20 then raise exception 'Invalid quantity'; end if;
     select * into prod from public.little_seoul_products where id=elem->>'id' and active=true;
     if not found or (s.real_orders and prod.sample) then raise exception 'ORDER_REFRESH_REQUIRED'; end if;
     v_total:=v_total+prod.price_hkd*q; v_grams:=v_grams+prod.packed_weight_g*q;
     v_items:=v_items||jsonb_build_array(jsonb_build_object('id',prod.id,'name',prod.name_zh,'name_en',prod.name_en,'price',prod.price_hkd,'grams',prod.packed_weight_g,'qty',q));
   end loop;
   v_total:=v_total+s.shipping_hkd;
   select coalesce(sum(grams),0) into v_used from public.little_seoul_orders where month=s.month and status<>'cancelled' and (not s.real_orders or is_test is distinct from true);
   if v_used+v_grams>s.limit_grams then raise exception 'CAPACITY_FULL'; end if;
   insert into public.little_seoul_orders(id,month,revision,customer_name,phone,address,method,total_hkd,grams,status,is_test,request_hash,payment_snapshot,arrival_date)
   values(p_order_id,s.month,s.revision,case when v_test then 'DEMO CUSTOMER' else btrim(p_name) end,case when v_test then 'DEMO' else btrim(p_phone) end,case when v_test then 'DEMO ADDRESS' else btrim(p_address) end,p_method,v_total,v_grams,'pending',v_test,v_hash,v_payment,v_arrival);
   insert into public.little_seoul_order_items(order_id,product_id,name_zh,name_en,price_hkd,grams_each,qty)
   select p_order_id,x->>'id',x->>'name',x->>'name_en',(x->>'price')::integer,(x->>'grams')::integer,(x->>'qty')::integer from jsonb_array_elements(v_items) x;
 end if;
 return jsonb_build_object('id',p_order_id,'month',v_month,'revision',v_revision,'items',v_items,'grams',v_grams,'total',v_total,'status',v_status,'method',p_method,'created',v_created,'payment',v_payment,'test',v_test,'arrival',v_arrival);
end $$;
create or replace function public.little_seoul_save_product(p jsonb) returns void
language plpgsql security invoker set search_path = '' as $$
declare s public.little_seoul_settings%rowtype;
begin
 select * into s from public.little_seoul_settings where id=1 for update;
 if (p->>'revision')::integer is distinct from s.revision then raise exception 'ORDER_REFRESH_REQUIRED'; end if;
 -- Real products require a real product photo and complete bilingual listing.
 if (p->>'sample')::boolean=false and (btrim(p->>'image_path')='' or btrim(p->>'description_zh')='' or btrim(p->>'description_en')='') then raise exception 'PRODUCT_DETAILS_REQUIRED'; end if;
 if s.real_orders and (p->>'active')::boolean and (p->>'sample')::boolean then raise exception 'SAMPLE_NOT_FOR_SALE'; end if;
 insert into public.little_seoul_products(id,name_zh,name_en,price_hkd,packed_weight_g,active,category,description_zh,description_en,image_path,sample)
 values(p->>'id',p->>'name_zh',p->>'name_en',(p->>'price_hkd')::integer,(p->>'packed_weight_g')::integer,(p->>'active')::boolean,p->>'category',p->>'description_zh',p->>'description_en',p->>'image_path',(p->>'sample')::boolean)
 on conflict(id) do update set name_zh=excluded.name_zh,name_en=excluded.name_en,price_hkd=excluded.price_hkd,packed_weight_g=excluded.packed_weight_g,active=excluded.active,category=excluded.category,description_zh=excluded.description_zh,description_en=excluded.description_en,image_path=excluded.image_path,sample=excluded.sample,updated_at=now();
 update public.little_seoul_settings set revision=revision+1,updated_at=now() where id=1;
end $$;
create or replace function public.little_seoul_save_settings(p jsonb) returns void
language plpgsql security invoker set search_path = '' as $$
declare s public.little_seoul_settings%rowtype; v_used bigint; w record;
begin
 select * into s from public.little_seoul_settings where id=1 for update;
 if (p->>'revision')::integer is distinct from s.revision then raise exception 'ORDER_REFRESH_REQUIRED'; end if;
 if (p->>'real')::boolean and (not s.launch_ready or not exists(select 1 from public.little_seoul_products where active and not sample) or exists(select 1 from public.little_seoul_products where active and sample)) then raise exception 'LAUNCH_NOT_READY'; end if;
 if (p->>'real')::boolean and (btrim(p->>'holder')='' or btrim(p->>'contact')='' or not ((btrim(p->>'bank')<>'' and btrim(p->>'account')<>'') or btrim(p->>'fps')<>'')) then raise exception 'PAYMENT_DETAILS_REQUIRED'; end if;
 select coalesce(sum(grams),0) into v_used from public.little_seoul_orders where month=p->>'month' and status<>'cancelled' and (not (p->>'real')::boolean or is_test is distinct from true);
 if (p->>'limit')::integer<v_used then raise exception 'CAPACITY_FULL'; end if;
 for w in select key,value from jsonb_each(coalesce(p->'weights','{}'::jsonb)) loop
   update public.little_seoul_products set packed_weight_g=(w.value::text)::integer,updated_at=now() where id=w.key;
 end loop;
 update public.little_seoul_settings set month=p->>'month',cutoff=(p->>'cutoff')::date,arrival=(p->>'arrival')::date,limit_grams=(p->>'limit')::integer,shipping_hkd=(p->>'shipping')::integer,open=(p->>'open')::boolean,real_orders=(p->>'real')::boolean,bank_name=p->>'bank',account_holder=p->>'holder',account_number=p->>'account',fps_id=p->>'fps',payment_contact=p->>'contact',revision=revision+1,updated_at=now() where id=1;
end $$;
revoke all on function public.little_seoul_create_order(text,text,integer,text,text,text,text,jsonb),public.little_seoul_save_product(jsonb),public.little_seoul_save_settings(jsonb) from public,anon,authenticated;
grant execute on function public.little_seoul_create_order(text,text,integer,text,text,text,text,jsonb),public.little_seoul_save_product(jsonb),public.little_seoul_save_settings(jsonb) to service_role;
revoke all on public.little_seoul_settings,public.little_seoul_products,public.little_seoul_orders,public.little_seoul_order_items from anon,authenticated;
create or replace function public.little_seoul_get_core() returns jsonb
language sql stable security invoker set search_path = '' as $$
select jsonb_build_object(
 's',to_jsonb(s),
 'products',(select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]'::jsonb) from public.little_seoul_products p),
 'used',(select coalesce(sum(o.grams),0) from public.little_seoul_orders o where o.month=s.month and o.status<>'cancelled' and (not s.real_orders or o.is_test is distinct from true))
) from public.little_seoul_settings s where id=1
$$;
revoke all on function public.little_seoul_get_core() from public,anon,authenticated;
grant execute on function public.little_seoul_get_core() to service_role;
