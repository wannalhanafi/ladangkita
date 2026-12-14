-- 14: capital payments you can trace, and renaming cost categories (client feedback, Dec 2026)

-- ---------- capital payments ----------
-- Each sum a partner pays into the pool is one record (date, amount, method, note, bank slip).
-- members.capital is kept as the total of these records by a trigger.
create table if not exists public.capital_payments (
  id uuid primary key default gen_random_uuid(),
  plantation_id uuid not null references public.plantations(id) on delete cascade,
  ref text not null,
  member_id uuid not null references public.members(id) on delete cascade,
  paid_on date not null default current_date,
  amount numeric(14,2) not null check (amount > 0),
  method text,
  note text,
  created_by uuid references public.members(id),
  created_at timestamptz not null default now(),
  unique (plantation_id, ref)
);
create index if not exists capital_payments_member_idx on public.capital_payments (member_id);

alter table public.capital_payments enable row level security;
create policy "partners read" on public.capital_payments for select to authenticated using (public.is_member(plantation_id));
create policy "admin adds" on public.capital_payments for insert to authenticated with check (public.is_admin(plantation_id));
create policy "admin edits" on public.capital_payments for update to authenticated using (public.is_admin(plantation_id)) with check (public.is_admin(plantation_id));
create policy "admin deletes" on public.capital_payments for delete to authenticated using (public.is_admin(plantation_id));
grant select, insert, update, delete on public.capital_payments to authenticated;

-- Capital already entered becomes one opening record per partner, to be edited or split into the real payments.
insert into public.capital_payments (plantation_id, ref, member_id, paid_on, amount, note)
select m.plantation_id,
       'CP-' || lpad((row_number() over (partition by m.plantation_id order by m.created_at))::text, 3, '0'),
       m.id, coalesce(m.joined_on, current_date), m.capital,
       'Jumlah modal yang dimasukkan sebelum rekod bayaran wujud. Ubah atau pecahkan ikut bayaran sebenar.'
from public.members m
where m.capital > 0 and not exists (select 1 from public.capital_payments c where c.member_id = m.id);

-- Keep members.capital = sum of that partner's capital payments.
create or replace function public.sync_member_capital() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform set_config('lk.cap_sync', '1', true);
  for v_id in select distinct x from unnest(array[case when tg_op <> 'INSERT' then old.member_id end, case when tg_op <> 'DELETE' then new.member_id end]) x where x is not null loop
    update public.members set capital = coalesce((select sum(amount) from public.capital_payments where member_id = v_id), 0) where id = v_id;
  end loop;
  perform set_config('lk.cap_sync', '', true);
  return null;
end $$;
drop trigger if exists capital_payments_sync on public.capital_payments;
create trigger capital_payments_sync after insert or update or delete on public.capital_payments
  for each row execute function public.sync_member_capital();

-- Capital now changes only through capital payments.
create or replace function public.guard_member_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.capital is distinct from old.capital and coalesce(current_setting('lk.cap_sync', true), '') <> '1' then
    raise exception 'Capital is the total of the capital payments. Record a capital payment instead.';
  end if;
  if (new.role is distinct from old.role or new.active is distinct from old.active)
     and not public.is_admin(old.plantation_id) then
    raise exception 'Only the admin partner can change role, capital or active status';
  end if;
  return new;
end $$;

revoke execute on function public.sync_member_capital() from public, anon, authenticated;

-- ---------- rename a cost category ----------
-- Costs store the category by name, so a rename also renames it on every job, purchase and contractor.
create or replace function public.rename_cost_category(p_id uuid, p_name text, p_grp text) returns void
language plpgsql security definer set search_path = public as $$
declare c public.cost_categories; v_name text := btrim(p_name); v_used int;
begin
  select * into c from public.cost_categories where id = p_id;
  if c.id is null then raise exception 'Category not found'; end if;
  if not public.is_admin(c.plantation_id) then raise exception 'Only the admin partner can change categories'; end if;
  if v_name is null or v_name = '' then raise exception 'Enter a name'; end if;
  if p_grp not in ('Beli', 'Upah', 'Lain') then raise exception 'Choose Beli, Upah or Lain'; end if;
  if c.name in ('Upah Lain-lain', 'Perbelanjaan Rakan Kongsi') and (v_name <> c.name or p_grp <> c.grp) then
    raise exception '% is used by the app itself and cannot be renamed', c.name;
  end if;
  if exists (select 1 from public.cost_categories where plantation_id = c.plantation_id and id <> c.id and lower(name) = lower(v_name)) then
    raise exception 'That category already exists';
  end if;
  select (select count(*) from public.jobs where plantation_id = c.plantation_id and category = c.name)
       + (select count(*) from public.purchases where plantation_id = c.plantation_id and category = c.name) into v_used;
  if p_grp <> c.grp and v_used > 0 then raise exception 'This category is already used, so its group cannot change. You can still rename it.'; end if;
  update public.cost_categories set name = v_name, grp = p_grp,
    sort = case when p_grp = c.grp then sort else coalesce((select max(sort) + 1 from public.cost_categories where plantation_id = c.plantation_id and grp = p_grp), 1) end
  where id = c.id;
  if v_name <> c.name then
    update public.jobs set category = v_name where plantation_id = c.plantation_id and category = c.name;
    update public.purchases set category = v_name where plantation_id = c.plantation_id and category = c.name;
    update public.contractors set work_types = array_replace(work_types, c.name, v_name) where plantation_id = c.plantation_id and c.name = any(work_types);
  end if;
end $$;
revoke execute on function public.rename_cost_category(uuid, text, text) from public, anon;
grant execute on function public.rename_cost_category(uuid, text, text) to authenticated;
