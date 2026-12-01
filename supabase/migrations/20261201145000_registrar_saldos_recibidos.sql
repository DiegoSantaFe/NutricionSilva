CREATE OR REPLACE FUNCTION public.ns_public_transfer_action(p_booking uuid, p_receipt_hash text, p_action text, p_amount integer DEFAULT 0, p_payment uuid DEFAULT NULL::uuid, p_reference text DEFAULT NULL::text, p_receipt text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.ns_bookings%rowtype; p public.ns_payments%rowtype; balance_method text;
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
