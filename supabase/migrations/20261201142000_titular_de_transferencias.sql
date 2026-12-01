alter table public.ns_payment_settings add column account_holder text;
update public.ns_payment_settings set account_holder = 'Francisco Silva de Olazabal' where id = 1 and alias = 'nutricion.silva';
