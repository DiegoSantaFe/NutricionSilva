alter table public.ns_bookings add column is_combined boolean not null default false;
update public.ns_bookings b set is_combined=true
where exists(select 1 from public.ns_bookings child where child.linked_booking_id=b.id);

CREATE OR REPLACE FUNCTION public.ns_reserve_public_transfer(p_receipt_hash text, p_site text, p_service text, p_start timestamp with time zone, p_full boolean, p_method text, p_name text, p_email text, p_phone text, p_age integer, p_notes text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare loc jsonb; svc jsonb; appointment_site text; appointment_finish timestamptz; online jsonb; total int; due int; b public.ns_bookings;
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
appointment_site:=p_site;
if p_service='Consulta nutricional' then
  select x into online from public.ns_settings s cross join lateral jsonb_array_elements(s.config) x
  where s.id=1 and x->>'name'='Online' and coalesce((x->>'enabled')::boolean,true) and not coalesce((x->>'archived')::boolean,false);
  loc:=jsonb_set(online,'{services}',(
    select jsonb_agg(case when x->>'name'='Consulta nutricional' then x||'{"enabled":true}'::jsonb else x end)
    from jsonb_array_elements(online->'services') x
  ));
  appointment_site:='Online';
end if;
appointment_finish:=ns_transfer_private.appointment_end(loc,p_service,p_start);
total:=(svc->>'price')::integer;
due:=case when p_full then total when svc->>'kind'='percent' then round(total*(svc->>'deposit')::numeric/100)::int else (svc->>'deposit')::int end;
update public.ns_bookings set status='expired' where status='hold' and expires_at<=now();
if exists(select 1 from public.ns_bookings where lower(patient_email)=lower(trim(p_email)) and status='hold' and expires_at>now()) then raise exception 'Ya existe una reserva pendiente para ese correo'; end if;
insert into public.ns_bookings(patient_name,patient_email,patient_phone,patient_age,notes,site,service,starts_at,ends_at,price,initial_due,payment_method,is_test) values(trim(p_name),lower(trim(p_email)),trim(p_phone),p_age,coalesce(p_notes,''),appointment_site,p_service,p_start,appointment_finish,total,due,p_method,false) returning * into b;
if appointment_site is distinct from p_site then
  update public.ns_bookings set referral_site=p_site,
    commission_percent=case when p_site='Particular' then 0 else coalesce((svc->>'commission')::numeric,0) end,
    original_deposit=case when svc->>'kind'='percent' then round(total*(svc->>'deposit')::numeric/100)::int else (svc->>'deposit')::int end
  where id=b.id;
end if;
insert into ns_transfer_private.receipt_keys(booking_id,receipt_hash) values (b.id,p_receipt_hash);
return jsonb_build_object('id',b.id,'code',b.code,'expires_at',b.expires_at,'price',total,'initial_due',due);
exception when exclusion_violation then raise exception 'El horario ya está ocupado';
end $function$;

CREATE OR REPLACE FUNCTION public.ns_reserve_combined_transfer(p_receipt_hash text, p_site text, p_start timestamp with time zone, p_anthropometry_start timestamp with time zone, p_full boolean, p_method text, p_name text, p_email text, p_phone text, p_age integer, p_notes text)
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
online_end := ns_transfer_private.appointment_end(jsonb_set(online,'{services}',(
    select jsonb_agg(case when x->>'name'='Consulta nutricional' then x||'{"enabled":true}'::jsonb else x end)
    from jsonb_array_elements(online->'services') x
  )), 'Consulta nutricional', p_start);
-- The standalone listing flag does not disable the appointment inside a package.
anthropometry_end := ns_transfer_private.appointment_end(
  jsonb_set(loc,'{services}',(
    select jsonb_agg(case when x->>'name'='Antropometría' then x||'{"enabled":true}'::jsonb else x end)
    from jsonb_array_elements(loc->'services') x
  )), 'Antropometría', p_anthropometry_start
);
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
  starts_at, ends_at, price, initial_due, payment_method, is_test, referral_site, is_combined
)
values (
  trim(p_name), lower(trim(p_email)), trim(p_phone), p_age, coalesce(p_notes,''), 'Online', 'Consulta nutricional',
  p_start, online_end, total, due, p_method, false, p_site, true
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
