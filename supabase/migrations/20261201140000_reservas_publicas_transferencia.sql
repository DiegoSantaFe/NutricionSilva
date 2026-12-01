alter table public.ns_bookings drop constraint ns_bookings_is_test_check;

create schema ns_transfer_private;
revoke all on schema ns_transfer_private from public, anon, authenticated;
grant usage on schema ns_transfer_private to service_role;

create table ns_transfer_private.receipt_keys (
  booking_id uuid primary key references public.ns_bookings(id) on delete cascade,
  receipt_hash text not null check (receipt_hash ~ '^[0-9a-f]{64}$')
);
alter table ns_transfer_private.receipt_keys enable row level security;
revoke all on ns_transfer_private.receipt_keys from public, anon, authenticated;
grant select, insert on ns_transfer_private.receipt_keys to service_role;

CREATE FUNCTION public.ns_reserve_public_transfer(p_receipt_hash text, p_site text, p_service text, p_start timestamp with time zone, p_full boolean, p_method text, p_name text, p_email text, p_phone text, p_age integer, p_notes text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare loc jsonb; svc jsonb; ts timestamp; mins int; dur int; total int; due int; b public.ns_bookings;
begin
if current_user <> 'service_role' then raise exception 'Acceso restringido'; end if;
if p_receipt_hash is null or p_receipt_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Datos inválidos';
end if;
if p_name is null or length(trim(p_name)) not between 2 and 120 or p_email is null or length(p_email)>254 or p_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' or p_phone is null or length(trim(p_phone)) not between 6 and 32 or p_age is null or p_age not between 0 and 120 or length(coalesce(p_notes,''))>500 or p_method is null or p_method <> 'transfer' or p_full is null or p_start is null then raise exception 'Datos inválidos'; end if;
perform pg_advisory_xact_lock(728140);
if (select count(*) from public.ns_bookings where not is_test and status='hold' and expires_at>now()) >= 8 then
  raise exception 'Hay demasiadas reservas temporales. Volvé a intentar en unos minutos.';
end if;
if exists (select 1 from public.ns_bookings where not is_test and lower(patient_email)=lower(trim(p_email)) and status='pending_review') then
  raise exception 'Ya existe una reserva pendiente para ese correo';
end if;
select x into loc from public.ns_settings s cross join lateral jsonb_array_elements(s.config) x where s.id=1 and x->>'name'=p_site and coalesce((x->>'enabled')::boolean,true) and not coalesce((x->>'archived')::boolean,false);
select x into svc from jsonb_array_elements(loc->'services') x where x->>'name'=p_service and coalesce((x->>'enabled')::boolean,true);
if svc is null or (p_site='Online' and p_service<>'Consulta nutricional') then raise exception 'Servicio no disponible'; end if;
ts:=p_start at time zone 'America/Argentina/Cordoba'; mins:=extract(hour from ts)::int*60+extract(minute from ts)::int; dur:=(svc->>'duration')::int; total:=(svc->>'price')::int;
if p_start<=now() or p_start>now()+make_interval(days=>(select max_advance_days from public.ns_rules where id=1)) or extract(second from ts)<>0 or dur<=0 or not (loc->'days' @> jsonb_build_array(extract(dow from ts)::int)) or coalesce(loc->'blocked','[]'::jsonb) @> jsonb_build_array(ts::date::text) or not exists(select 1 from jsonb_array_elements(loc->'blocks') k where mins>=(k->>0)::int and mins+dur<=(k->>1)::int and mod(mins-(k->>0)::int,dur)=0) then raise exception 'Horario no disponible'; end if;
due:=case when p_full then total when svc->>'kind'='percent' then round(total*(svc->>'deposit')::numeric/100)::int else (svc->>'deposit')::int end;
update public.ns_bookings set status='expired' where status='hold' and expires_at<=now();
if exists(select 1 from public.ns_bookings where lower(patient_email)=lower(trim(p_email)) and status='hold' and expires_at>now()) then raise exception 'Ya existe una reserva pendiente para ese correo'; end if;
insert into public.ns_bookings(patient_name,patient_email,patient_phone,patient_age,notes,site,service,starts_at,ends_at,price,initial_due,payment_method,is_test) values(trim(p_name),lower(trim(p_email)),trim(p_phone),p_age,coalesce(p_notes,''),p_site,p_service,p_start,p_start+make_interval(mins=>dur),total,due,p_method,false) returning * into b;
insert into ns_transfer_private.receipt_keys(booking_id,receipt_hash) values (b.id,p_receipt_hash);
return jsonb_build_object('id',b.id,'code',b.code,'expires_at',b.expires_at,'price',total,'initial_due',due);
exception when exclusion_violation then raise exception 'El horario ya está ocupado';
end $function$;
revoke all on function public.ns_reserve_public_transfer(text,text,text,timestamptz,boolean,text,text,text,text,integer,text) from public, anon, authenticated;
grant execute on function public.ns_reserve_public_transfer(text,text,text,timestamptz,boolean,text,text,text,text,integer,text) to service_role;

CREATE FUNCTION public.ns_public_transfer_action(p_booking uuid, p_receipt_hash text, p_action text, p_amount integer DEFAULT 0, p_payment uuid DEFAULT NULL::uuid, p_reference text DEFAULT NULL::text, p_receipt text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.ns_bookings%rowtype; p public.ns_payments%rowtype; total integer;
begin
if current_user <> 'service_role' then raise exception 'restricted'; end if;
select * into b from public.ns_bookings where id=p_booking and is_test=false and payment_method='transfer' for update;
if not found then raise exception 'Reserva no disponible'; end if;
if p_action='submit' then
if p_receipt_hash is null or p_receipt_hash !~ '^[0-9a-f]{64}$' or not exists (
  select 1 from ns_transfer_private.receipt_keys where booking_id=b.id and receipt_hash=p_receipt_hash
) then raise exception 'Acceso restringido'; end if;
if p_receipt is null or p_receipt !~ ('^'||b.id::text||'/[0-9a-f-]{36}$') then
  raise exception 'Comprobante inválido';
end if;
if b.status<>'hold' or b.expires_at<=now() or p_amount<>b.initial_due or p_amount<=0 or p_receipt is null or p_reference is null then raise exception 'invalid submission'; end if;
insert into public.ns_payments(booking_id,amount,method,status,external_reference,receipt_path) values(b.id,p_amount,'transfer','pending',p_reference,p_receipt);
update public.ns_bookings set status='pending_review',expires_at=now()+make_interval(hours=>b.review_hours) where id=b.id;
elsif p_action in ('approve','reject') then
select * into p from public.ns_payments where id=p_payment and booking_id=b.id and status='pending' for update;
if not found or b.status<>'pending_review' then raise exception 'payment not pending'; end if;
if p_action='approve' then
if b.paid+p.amount>b.price then raise exception 'overpayment'; end if;
update public.ns_payments set status='approved',reviewed_at=now() where id=p.id;
update public.ns_bookings set paid=paid+p.amount,status=case when paid+p.amount>=initial_due then 'confirmed' else 'hold' end where id=b.id;
else
update public.ns_payments set status='rejected',reviewed_at=now() where id=p.id;
update public.ns_bookings set status=case when starts_at>now()+make_interval(mins=>b.hold_minutes) then 'hold' else 'expired' end,expires_at=now()+make_interval(mins=>b.hold_minutes) where id=b.id;
end if;
elsif p_action='cash' then
if b.site='Online' or b.status not in ('confirmed','attended') or p_amount<=0 or p_amount>b.price-b.paid or p_reference is null then raise exception 'invalid cash payment'; end if;
insert into public.ns_payments(booking_id,amount,method,status,external_reference,reviewed_at) values(b.id,p_amount,'cash','approved',p_reference,now());
update public.ns_bookings set paid=paid+p_amount where id=b.id;
else raise exception 'invalid action'; end if;
select * into b from public.ns_bookings where id=p_booking;
return jsonb_build_object('status',b.status,'paid',b.paid,'balance',b.price-b.paid,'expires_at',b.expires_at);
end $function$;
revoke all on function public.ns_public_transfer_action(uuid,text,text,integer,uuid,text,text) from public, anon, authenticated;
grant execute on function public.ns_public_transfer_action(uuid,text,text,integer,uuid,text,text) to service_role;


create function public.ns_public_receipt_amount(p_booking uuid, p_hash text)
returns integer
language sql
set search_path to ''
as $function$
select b.initial_due
from ns_transfer_private.receipt_keys i
join public.ns_bookings b on b.id=i.booking_id
where b.id=p_booking and i.receipt_hash=p_hash and b.status='hold'
  and b.expires_at>now() and not b.is_test;
$function$;
revoke all on function public.ns_public_receipt_amount(uuid,text) from public, anon, authenticated;
grant execute on function public.ns_public_receipt_amount(uuid,text) to service_role;

