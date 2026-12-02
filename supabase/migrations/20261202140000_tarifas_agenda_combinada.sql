alter table public.ns_bookings
  add column component_price integer check (component_price >= 0);

create function ns_private.snapshot_component_price()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.referral_site is not null and (
    new.linked_booking_id is not null
    or (new.site='Online' and new.service='Consulta nutricional')
  ) then
    select (service->>'price')::integer into new.component_price
    from public.ns_settings settings
    cross join lateral jsonb_array_elements(settings.config) location
    cross join lateral jsonb_array_elements(location->'services') service
    where settings.id=1 and location->>'name'=new.referral_site and service->>'name'=new.service;
  end if;
  return new;
end $$;

revoke all on function ns_private.snapshot_component_price() from public, anon, authenticated;

create trigger ns_snapshot_component_price
before insert on public.ns_bookings
for each row execute function ns_private.snapshot_component_price();
