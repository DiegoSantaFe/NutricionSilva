create function public.ns_invited_receipt_amount(p_booking uuid, p_hash text)
returns integer
language sql
set search_path to ''
as $function$
select b.initial_due
from ns_transfer_private.invites i
join public.ns_bookings b on b.id=i.booking_id
where b.id=p_booking and i.receipt_hash=p_hash and b.status='hold'
  and b.expires_at>now() and not b.is_test;
$function$;
revoke all on function public.ns_invited_receipt_amount(uuid,text) from public, anon, authenticated;
grant execute on function public.ns_invited_receipt_amount(uuid,text) to service_role;

create function public.ns_transfer_invitation_available(p_hash text,p_recipient text)
returns boolean
language sql
set search_path to ''
as $function$
select exists(select 1 from ns_transfer_private.invites
where token_hash=p_hash and recipient=lower(trim(p_recipient)) and expires_at>now() and booking_id is null);
$function$;
revoke all on function public.ns_transfer_invitation_available(text,text) from public, anon, authenticated;
grant execute on function public.ns_transfer_invitation_available(text,text) to service_role;
