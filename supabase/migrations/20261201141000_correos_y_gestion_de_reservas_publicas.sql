CREATE OR REPLACE FUNCTION ns_internal.ns_enqueue_booking_mail()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare k text; cfg public.ns_mail_settings%rowtype; event_key text;
begin
select * into cfg from public.ns_mail_settings where id=1;
if not coalesce(cfg.automatic_enabled,false) then return new; end if;
if new.status is distinct from old.status then
k:=case when new.status='pending_review' then 'receipt' when new.status='confirmed' then 'confirmed' when old.status='pending_review' and new.status in ('hold','expired') then 'rejected' when new.status='cancelled' then 'cancelled' end;
elsif new.status='confirmed' and new.starts_at is distinct from old.starts_at then k:='rescheduled'; end if;
if k is not null then
event_key:='booking:'||new.id||':'||k||':'||txid_current();
insert into public.ns_mail_queue(booking_id,kind,dedupe_key,is_test,booking_start,event_status) select new.id,k,event_key,new.is_test,new.starts_at,new.status where exists(select 1 from public.ns_mail_templates t where t.kind=k and t.enabled) on conflict(dedupe_key) do nothing;
end if;
if new.status is distinct from old.status or new.starts_at is distinct from old.starts_at then
update public.ns_mail_queue set state='skipped',last_error='Cambio de turno' where booking_id=new.id and kind in ('reminder','balance') and state='pending';
if new.status='confirmed' and new.starts_at>now()+make_interval(mins=>cfg.reminder_minutes) then
insert into public.ns_mail_queue(booking_id,kind,dedupe_key,is_test,booking_start,event_status,scheduled_at) select new.id,'reminder','reminder:'||new.id||':'||new.reschedule_count,new.is_test,new.starts_at,new.status,new.starts_at-make_interval(mins=>cfg.reminder_minutes) where exists(select 1 from public.ns_mail_templates where kind='reminder' and enabled) on conflict(dedupe_key) do nothing;
end if;
if new.status='attended' and new.price>new.paid and new.balance_due_at is not null then
insert into public.ns_mail_queue(booking_id,kind,dedupe_key,is_test,booking_start,event_status,scheduled_at) select new.id,'balance','balance:'||new.id,new.is_test,new.starts_at,new.status,new.balance_due_at where exists(select 1 from public.ns_mail_templates where kind='balance' and enabled) on conflict(dedupe_key) do nothing;
end if;
end if;
return new;
end $function$;

CREATE OR REPLACE FUNCTION public.ns_mail_claim()
 RETURNS SETOF ns_mail_queue
 LANGUAGE sql
 SET search_path TO ''
AS $function$
update public.ns_mail_queue q set state='sending',claimed_at=now() where q.id in (select j.id from public.ns_mail_queue j where j.state='pending' and j.scheduled_at<=now() and j.booking_id is not null and exists(select 1 from public.ns_mail_settings where id=1 and automatic_enabled) order by j.scheduled_at limit 3 for update skip locked) returning q.*;
$function$;

CREATE OR REPLACE FUNCTION ns_internal.ns_enqueue_professional_receipt()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
if new.status='pending_review' and old.status is distinct from new.status and exists(select 1 from public.ns_mail_settings where id=1 and automatic_enabled) and exists(select 1 from public.ns_mail_templates where kind='professional_receipt' and enabled) then
insert into public.ns_mail_queue(booking_id,kind,dedupe_key,is_test,booking_start,event_status) values(new.id,'professional_receipt','professional:'||new.id||':'||txid_current(),new.is_test,new.starts_at,new.status) on conflict(dedupe_key) do nothing;
end if;
return new;
end $function$;

CREATE OR REPLACE FUNCTION public.ns_mail_register_manage_hash(p_booking uuid, p_hash text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare h text;
begin
if current_user <> 'service_role' then raise exception 'Acceso restringido'; end if;
if p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then return false; end if;
perform 1 from public.ns_bookings where id=p_booking and status='confirmed' for update;
if not found then return false; end if;
insert into public.ns_booking_manage_keys(booking_id,token_hash) values(p_booking,p_hash) on conflict(booking_id) do nothing;
select token_hash into h from public.ns_booking_manage_keys where booking_id=p_booking;
return coalesce(h=p_hash,false);
end $function$;

CREATE OR REPLACE FUNCTION public.ns_manage_test_booking(p_hash text, p_action text, p_start timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.ns_bookings%rowtype; loc jsonb; svc jsonb; ts timestamp; mins int; dur int; dep int;
begin
if current_user<>'service_role' then raise exception 'restricted'; end if;
perform pg_advisory_xact_lock(728140);
select bookings.* into b from public.ns_bookings bookings join public.ns_booking_manage_keys k on k.booking_id=bookings.id where k.token_hash=p_hash for update of bookings;
if not found then raise exception 'Reserva no disponible'; end if;
if p_action not in ('read','cancel','reschedule') then raise exception 'Operación inválida'; end if;
if p_action<>'read' then
if b.status<>'confirmed' or b.starts_at<now()+make_interval(hours=>case when p_action='cancel' then b.cancel_hours else b.reschedule_hours end) then raise exception 'No se puede gestionar este turno automáticamente'; end if;
if p_action='cancel' then
if b.original_deposit is null then raise exception 'La cancelación requiere revisión profesional'; end if;
dep:=b.original_deposit;
dep:=least(b.paid,greatest(0,dep));
update public.ns_bookings set status='cancelled',cancelled_at=now(),retained_deposit=dep,refund_due=greatest(0,paid-dep) where id=b.id returning * into b;
else
if b.reschedule_count>=b.max_reschedules then raise exception 'Ya utilizaste la reprogramación'; end if;
select x into loc from public.ns_settings s cross join lateral jsonb_array_elements(s.config) x where s.id=1 and x->>'name'=b.site and coalesce((x->>'enabled')::boolean,true) and not coalesce((x->>'archived')::boolean,false);
select x into svc from jsonb_array_elements(loc->'services') x where x->>'name'=b.service and coalesce((x->>'enabled')::boolean,true);
dur:=extract(epoch from b.ends_at-b.starts_at)::int/60;
ts:=p_start at time zone 'America/Argentina/Cordoba'; mins:=extract(hour from ts)::int*60+extract(minute from ts)::int;
if svc is null or p_start is null or p_start<now()+make_interval(hours=>b.reschedule_hours) or p_start>now()+make_interval(days=>b.max_advance_days) or p_start=b.starts_at or extract(second from ts)<>0 or dur<=0 or not coalesce(loc->'days' @> jsonb_build_array(extract(dow from ts)::int),false) or coalesce(loc->'blocked','[]'::jsonb) @> jsonb_build_array(ts::date::text) or not exists(select 1 from jsonb_array_elements(loc->'blocks') k where mins>=(k->>0)::int and mins+dur<=(k->>1)::int and mod(mins-(k->>0)::int,dur)=0) then raise exception 'Horario no disponible'; end if;
update public.ns_bookings set status='expired' where status='hold' and expires_at<=now() and paid=0;
update public.ns_bookings set starts_at=p_start,ends_at=p_start+make_interval(mins=>dur),reschedule_count=b.reschedule_count+1 where id=b.id returning * into b;
end if;
end if;
return jsonb_build_object('site',b.site,'service',b.service,'starts_at',b.starts_at,'ends_at',b.ends_at,'status',b.status,'price',b.price,'paid',b.paid,'reschedule_count',b.reschedule_count,'refund_due',b.refund_due,'retained_deposit',b.retained_deposit,'can_cancel',b.status='confirmed' and b.starts_at>=now()+make_interval(hours=>b.cancel_hours) and b.original_deposit is not null,'can_reschedule',b.status='confirmed' and b.starts_at>=now()+make_interval(hours=>b.reschedule_hours) and b.reschedule_count<b.max_reschedules,'calendar_uid',b.id);
exception when exclusion_violation then raise exception 'Horario ocupado';
end $function$;

CREATE FUNCTION public.ns_mark_public_attended(p_booking uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.ns_bookings%rowtype;
begin
if (select auth.uid()) is null or (select auth.jwt()->>'email') is distinct from 'francisco.silva.sfe@gmail.com' then raise exception 'Acceso restringido'; end if;
update public.ns_bookings set status='attended' where id=p_booking and is_test=false and status='confirmed' and starts_at<=now() returning * into b;
if not found then raise exception 'Solo se puede registrar asistencia de un turno confirmado que ya comenzó'; end if;
return jsonb_build_object('status',b.status,'balance_due_at',b.balance_due_at,'balance',b.price-b.paid);
end $function$;
revoke all on function public.ns_mark_public_attended(uuid) from public,anon,authenticated;
grant execute on function public.ns_mark_public_attended(uuid) to authenticated;
