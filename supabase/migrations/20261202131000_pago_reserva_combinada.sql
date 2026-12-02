create function ns_transfer_private.sync_companion_status()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status in ('hold','pending_review','confirmed') and old.status in ('hold','pending_review') then
    update public.ns_bookings
    set status=new.status, expires_at=new.expires_at
    where linked_booking_id=new.id and status in ('hold','pending_review');
  end if;
  return new;
end $$;

create trigger ns_combined_companion_status
after update of status, expires_at on public.ns_bookings
for each row
when (new.linked_booking_id is null and (old.status is distinct from new.status or old.expires_at is distinct from new.expires_at))
execute function ns_transfer_private.sync_companion_status();

CREATE OR REPLACE FUNCTION public.ns_public_transfer_action(p_booking uuid, p_receipt_hash text, p_action text, p_amount integer DEFAULT 0, p_payment uuid DEFAULT NULL::uuid, p_reference text DEFAULT NULL::text, p_receipt text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.ns_bookings%rowtype; p public.ns_payments%rowtype; balance_method text;
begin
if current_user <> 'service_role' then raise exception 'restricted'; end if;
select * into b from public.ns_bookings where id=p_booking and is_test=false and payment_method='transfer' and linked_booking_id is null for update;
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
update public.ns_bookings set status='expired' where linked_booking_id=b.id and status='pending_review';
update public.ns_bookings set status=case when exists(select 1 from public.ns_bookings where linked_booking_id=b.id) then 'expired' when starts_at>now()+make_interval(mins=>b.hold_minutes) then 'hold' else 'expired' end,expires_at=now()+make_interval(mins=>b.hold_minutes) where id=b.id;
end if;
elsif p_action in ('cash','balance_transfer') then
balance_method:=case p_action when 'cash' then 'cash' else 'transfer' end;
if p_amount is null or p_amount<=0 or p_reference is null or p_reference !~ '^balance-[0-9a-f-]{36}$' then raise exception 'Importe de saldo inválido'; end if;
select * into p from public.ns_payments where booking_id=b.id and external_reference=p_reference;
if found then
  if p.amount<>p_amount or p.method<>balance_method or p.status<>'approved' then raise exception 'El pago ya fue registrado con otros datos'; end if;
else
  if (balance_method='cash' and b.site='Online') or b.status not in ('confirmed','attended') or p_amount>b.price-b.paid then raise exception 'El pago supera el saldo o el turno no admite ese medio de pago'; end if;
  insert into public.ns_payments(booking_id,amount,method,status,external_reference,reviewed_at) values(b.id,p_amount,balance_method,'approved',p_reference,now());
  update public.ns_bookings set paid=paid+p_amount where id=b.id;
end if;
else raise exception 'invalid action'; end if;
select * into b from public.ns_bookings where id=p_booking;
return jsonb_build_object('status',b.status,'paid',b.paid,'balance',b.price-b.paid,'expires_at',b.expires_at);
end $function$;
revoke all on function public.ns_public_transfer_action(uuid,text,text,integer,uuid,text,text) from public, anon, authenticated;
grant execute on function public.ns_public_transfer_action(uuid,text,text,integer,uuid,text,text) to service_role;

CREATE OR REPLACE FUNCTION ns_internal.ns_enqueue_professional_receipt()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
if new.linked_booking_id is null and new.status='pending_review' and old.status is distinct from new.status and exists(select 1 from public.ns_mail_settings where id=1 and automatic_enabled) and exists(select 1 from public.ns_mail_templates where kind='professional_receipt' and enabled) then
insert into public.ns_mail_queue(booking_id,kind,dedupe_key,is_test,booking_start,event_status) values(new.id,'professional_receipt','professional:'||new.id||':'||txid_current(),new.is_test,new.starts_at,new.status) on conflict(dedupe_key) do nothing;
end if;
return new;
end $function$;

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
if k is not null and (new.linked_booking_id is null or k not in ('receipt','rejected')) then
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
