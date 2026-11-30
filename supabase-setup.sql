-- =====================================================================
-- WMS GUDANG SPARE PART (IPE-SPT-WMS) - SETUP DATABASE SUPABASE
-- Disalin dari skema database PRODUCTION per 30 Nov 2026.
--
-- * Database production yang sudah berjalan TIDAK perlu menjalankan file ini.
-- * Untuk project Supabase baru: jalankan SEKALI di SQL Editor.
--   Aman bila terjalankan dua kali (idempoten). File ini menggantikan
--   supabase-tambah-tutupbulan.sql dan supabase-tambah-stockorder.sql.
--
-- Peran (kolom profiles.role):
--   staff   = Warehouseman: akses penuh, kelola pengguna
--   admin   = PO: buat/ubah PO, tambah spare part
--   pssr    = ubah Database Customer, buat/ubah PO, tambah spare part
--   manager = Branch Manager: lihat semua, hanya boleh mengubah target
--   viewer  = hanya lihat
--   pending = akun baru, belum diberi akses
-- Pengguna pertama yang mendaftar otomatis menjadi staff.
-- =====================================================================

-- ---------- 1. Profil pengguna ----------
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  email      text,
  full_name  text default '',
  role       text not null default 'pending',
  created_at timestamptz not null default now()
);
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('admin','staff','viewer','pssr','manager','pending'));

create or replace function public.my_role()
returns text language sql stable security definer set search_path to 'public' as $$
  select role from public.profiles where id = auth.uid()
$$;

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  insert into public.profiles (id, email, full_name, role)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name',''),
          case when not exists (select 1 from public.profiles) then 'staff' else 'pending' end);
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Dipakai halaman login untuk membedakan "email tidak terdaftar" dan "password salah".
create or replace function public.email_terdaftar(p_email text)
returns boolean language sql stable security definer set search_path to 'public', 'auth' as $$
  select exists (select 1 from auth.users where lower(email) = lower(trim(p_email)));
$$;

-- ---------- 2. Tabel data (semua isi disimpan di kolom JSONB "data") ----------
do $$
declare t text;
begin
  foreach t in array array['parts','movements','customers','suppliers','pos','stockorders','settings'] loop
    execute format('create table if not exists public.%I (
      id uuid primary key default gen_random_uuid(),
      data jsonb not null default ''{}''::jsonb,
      created_at timestamptz not null default now(),
      updated_at timestamptz not null default now())', t);
  end loop;
end $$;

create table if not exists public.app_migrations (name text primary key);

-- ---------- 3. Row Level Security ----------
alter table public.profiles       enable row level security;
alter table public.app_migrations enable row level security;   -- tanpa policy: tertutup bagi aplikasi

drop policy if exists "profiles_select" on public.profiles;
create policy "profiles_select" on public.profiles for select to authenticated
  using (id = auth.uid() or public.my_role() in ('staff','admin','viewer','pssr','manager'));
drop policy if exists "profiles_update_staff" on public.profiles;
create policy "profiles_update_staff" on public.profiles for update to authenticated
  using (public.my_role() = 'staff') with check (public.my_role() = 'staff');

-- Siapa yang boleh menambah (insert) dan mengubah (update) per tabel.
-- Membaca: semua peran kecuali pending. Menghapus: hanya staff.
do $$
declare
  r record;
  rd constant text := 'public.my_role() in (''staff'',''admin'',''viewer'',''pssr'',''manager'')';
begin
  for r in select * from (values
      ('parts',       'public.my_role() in (''staff'',''admin'',''pssr'')', 'public.my_role() = ''staff'''),
      ('movements',   'public.my_role() = ''staff''',                       'public.my_role() = ''staff'''),
      ('customers',   'public.my_role() in (''staff'',''pssr'')',           'public.my_role() in (''staff'',''pssr'')'),
      ('suppliers',   'public.my_role() = ''staff''',                       'public.my_role() = ''staff'''),
      ('pos',         'public.my_role() in (''staff'',''admin'',''pssr'')', 'public.my_role() in (''staff'',''admin'',''pssr'')'),
      ('stockorders', 'public.my_role() = ''staff''',                       'public.my_role() = ''staff'''),
      ('settings',    'public.my_role() = ''staff'' or (public.my_role() = ''manager'' and data->>''key'' = ''target'')',
                      'public.my_role() = ''staff'' or (public.my_role() = ''manager'' and data->>''key'' = ''target'')')
    ) v(tbl, ins, upd)
  loop
    execute format('alter table public.%I enable row level security', r.tbl);
    execute format('drop policy if exists %I on public.%I', r.tbl || '_select', r.tbl);
    execute format('create policy %I on public.%I for select to authenticated using (%s)', r.tbl || '_select', r.tbl, rd);
    execute format('drop policy if exists %I on public.%I', r.tbl || '_insert', r.tbl);
    execute format('create policy %I on public.%I for insert to authenticated with check (%s)', r.tbl || '_insert', r.tbl, r.ins);
    execute format('drop policy if exists %I on public.%I', r.tbl || '_update', r.tbl);
    execute format('create policy %I on public.%I for update to authenticated using (%s) with check (%s)', r.tbl || '_update', r.tbl, r.upd, r.upd);
    execute format('drop policy if exists %I on public.%I', r.tbl || '_delete', r.tbl);
    execute format('create policy %I on public.%I for delete to authenticated using (public.my_role() = ''staff'')', r.tbl || '_delete', r.tbl);
  end loop;
end $$;

-- ---------- 4. Tutup bulan: transaksi di bulan yang ditutup tidak bisa ditambah/diubah/dihapus ----------
create or replace function public.block_closed_month()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare closed jsonb; d_new text; d_old text;
begin
  select data->'months' into closed from public.settings where data->>'key' = 'closed' limit 1;
  if closed is null then
    return case when tg_op = 'DELETE' then old else new end;
  end if;
  if tg_op in ('INSERT','UPDATE') then d_new := substr(new.data->>'date', 1, 7); end if;
  if tg_op in ('UPDATE','DELETE') then d_old := substr(old.data->>'date', 1, 7); end if;
  if (d_new is not null and closed ? d_new) or (d_old is not null and closed ? d_old) then
    raise exception 'Bulan % sudah ditutup. Buka kembali di menu Tutup Bulan untuk mengubah transaksi.', coalesce(d_new, d_old);
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists movements_closed_guard on public.movements;
create trigger movements_closed_guard before insert or update or delete on public.movements
  for each row execute function public.block_closed_month();

-- ---------- 5. Realtime (perubahan langsung tampil di semua perangkat) ----------
do $$
declare t text;
begin
  foreach t in array array['parts','movements','customers','suppliers','pos','stockorders','settings'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
