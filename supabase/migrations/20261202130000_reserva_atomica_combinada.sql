alter table public.ns_bookings
  drop constraint ns_bookings_price_check,
  add constraint ns_bookings_price_check check (
    (linked_booking_id is null and price > 0)
    or (linked_booking_id is not null and price = 0)
  );

create unique index ns_bookings_single_companion
  on public.ns_bookings (linked_booking_id) where linked_booking_id is not null;

create function ns_transfer_private.appointment_end(
  location jsonb, service_name text, starts_at timestamptz
)
returns timestamptz
language plpgsql
set search_path = ''
as $$
declare
  local_start timestamp := starts_at at time zone 'America/Argentina/Cordoba';
  slot_minute integer := extract(hour from local_start)::integer * 60 + extract(minute from local_start)::integer;
  duration integer;
  advance_days integer;
begin
  select (service->>'duration')::integer into duration
  from jsonb_array_elements(location->'services') service
  where service->>'name'=service_name and coalesce((service->>'enabled')::boolean,true);
  select max_advance_days into advance_days from public.ns_rules where id=1;
  if duration is null or duration <= 0 or starts_at is null or starts_at <= now()
     or advance_days is null or starts_at > now()+make_interval(days=>advance_days)
     or local_start <> date_trunc('minute',local_start)
     or not coalesce(location->'days' @> jsonb_build_array(extract(dow from local_start)::integer),false)
     or coalesce(location->'blocked','[]'::jsonb) @> jsonb_build_array(local_start::date::text)
     or not exists (
       select 1 from jsonb_array_elements(location->'blocks') block
       where slot_minute >= (block->>0)::integer
         and slot_minute+duration <= (block->>1)::integer
         and mod(slot_minute-(block->>0)::integer,nullif(duration,0))=0
     ) then
    raise exception 'Horario no disponible';
  end if;
  return starts_at+make_interval(mins=>duration);
end $$;

revoke all on function ns_transfer_private.appointment_end(jsonb,text,timestamptz) from public, anon, authenticated;
grant execute on function ns_transfer_private.appointment_end(jsonb,text,timestamptz) to service_role;

CREATE FUNCTION public.ns_reserve_combined_transfer(p_receipt_hash text, p_site text, p_start timestamp with time zone, p_anthropometry_start timestamp with time zone, p_full boolean, p_method text, p_name text, p_email text, p_phone text, p_age integer, p_notes text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  loc jsonb;
  online jsonb;
  svc jsonb;
  online_end timestamptz;
  anthropometry_end timestamptz;
  total integer;
  due integer;
  deposit integer;
  b public.ns_bookings;
  anthropometry_id uuid;
begin
if current_user <> 'service_role' then raise exception 'Acceso restringido'; end if;
if p_receipt_hash is null or p_receipt_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Datos inválidos';
end if;
if p_name is null or length(trim(p_name)) not between 2 and 120 or p_email is null or length(p_email)>254 or p_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' or p_phone is null or length(trim(p_phone)) not between 6 and 32 or p_age is null or p_age not between 0 and 120 or length(coalesce(p_notes,''))>500 or p_method is null or p_method <> 'transfer' or p_full is null or p_start is null then raise exception 'Datos inválidos'; end if;
perform pg_advisory_xact_lock(728140);
if (select count(*) from public.ns_bookings where not is_test and status='hold' and expires_at>now() and linked_booking_id is null) >= 8 then
  raise exception 'Hay demasiadas reservas temporales. Volvé a intentar en unos minutos.';
end if;
if exists (select 1 from public.ns_bookings where not is_test and lower(patient_email)=lower(trim(p_email)) and status='pending_review') then
  raise exception 'Ya existe una reserva pendiente para ese correo';
end if;
select x into loc from public.ns_settings s cross join lateral jsonb_array_elements(s.config) x where s.id=1 and x->>'name'=p_site and coalesce((x->>'enabled')::boolean,true) and not coalesce((x->>'archived')::boolean,false);
select x into online from public.ns_settings s cross join lateral jsonb_array_elements(s.config) x
where s.id=1 and x->>'name'='Online' and coalesce((x->>'enabled')::boolean,true) and not coalesce((x->>'archived')::boolean,false);
select x into svc from jsonb_array_elements(loc->'services') x
where x->>'name'='Consulta nutricional + Antropometría' and coalesce((x->>'enabled')::boolean,true);
if svc is null or p_site='Online' then raise exception 'Servicio no disponible'; end if;
online_end := ns_transfer_private.appointment_end(online, 'Consulta nutricional', p_start);
anthropometry_end := ns_transfer_private.appointment_end(loc, 'Antropometría', p_anthropometry_start);
if tstzrange(p_start,online_end,'[)') && tstzrange(p_anthropometry_start,anthropometry_end,'[)') then
  raise exception 'Los dos horarios se superponen';
end if;
total := (svc->>'price')::integer;
deposit := least(total, greatest(0, case when svc->>'kind'='percent'
  then round(total*(svc->>'deposit')::numeric/100)::integer
  else (svc->>'deposit')::integer end));
due := case when p_full then total else deposit end;
update public.ns_bookings set status='expired' where status='hold' and expires_at<=now();
if exists(select 1 from public.ns_bookings where lower(patient_email)=lower(trim(p_email)) and status='hold' and expires_at>now()) then raise exception 'Ya existe una reserva pendiente para ese correo'; end if;
insert into public.ns_bookings(
  patient_name, patient_email, patient_phone, patient_age, notes, site, service,
  starts_at, ends_at, price, initial_due, payment_method, is_test, referral_site
)
values (
  trim(p_name), lower(trim(p_email)), trim(p_phone), p_age, coalesce(p_notes,''), 'Online', 'Consulta nutricional',
  p_start, online_end, total, due, p_method, false, p_site
) returning * into b;

update public.ns_bookings
set commission_percent=case when p_site='Particular' then 0 else coalesce((svc->>'commission')::numeric,0) end,
    original_deposit=deposit
where id=b.id;

insert into public.ns_bookings(
  patient_name, patient_email, patient_phone, patient_age, notes, site, service,
  starts_at, ends_at, price, initial_due, payment_method, is_test, referral_site, linked_booking_id
)
values (
  b.patient_name,b.patient_email,b.patient_phone,b.patient_age,b.notes,p_site,'Antropometría',
  p_anthropometry_start,anthropometry_end,0,0,p_method,false,p_site,b.id
) returning id into anthropometry_id;

insert into ns_transfer_private.receipt_keys(booking_id,receipt_hash) values (b.id,p_receipt_hash);
return jsonb_build_object(
  'id',b.id,'anthropometry_id',anthropometry_id,'code',b.code,
  'expires_at',b.expires_at,'price',total,'initial_due',due
);
exception when exclusion_violation then raise exception 'El horario ya está ocupado';
end $function$;
revoke all on function public.ns_reserve_combined_transfer(text,text,timestamptz,timestamptz,boolean,text,text,text,text,integer,text) from public, anon, authenticated;
grant execute on function public.ns_reserve_combined_transfer(text,text,timestamptz,timestamptz,boolean,text,text,text,text,integer,text) to service_role;
