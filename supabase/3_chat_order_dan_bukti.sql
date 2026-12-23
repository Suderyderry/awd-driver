-- =====================================================================
-- AWD Driver v1.1 - Chat per pesanan (driver <-> toko / pelanggan) + foto bukti pengiriman WAJIB
-- Jalankan di Supabase > SQL Editor SETELAH 2_pasang_database.sql. Aman dijalankan berulang.
-- (Belum diuji di database Anda: jalankan dulu di project percobaan bila memungkinkan.)
-- =====================================================================

-- ---------------------------------------------------------------------
-- A. FOTO BUKTI: bucket privat + kebijakan akses
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('bukti-antar', 'bukti-antar', false)
on conflict (id) do nothing;
-- Hanya JPEG, maksimal 5 MB (aplikasi mengecilkan foto sebelum mengunggah).
update storage.buckets set file_size_limit = 5242880, allowed_mime_types = array['image/jpeg'] where id = 'bukti-antar';

drop policy if exists "bukti antar unggah driver" on storage.objects;
create policy "bukti antar unggah driver" on storage.objects for insert to authenticated
  with check (bucket_id = 'bukti-antar' and (storage.foldername(name))[1] = auth.uid()::text and public.drv_id() is not null);

-- Driver membaca fotonya sendiri; admin panel membaca semua.
drop policy if exists "bukti antar baca" on storage.objects;
create policy "bukti antar baca" on storage.objects for select to authenticated
  using (bucket_id = 'bukti-antar' and ((storage.foldername(name))[1] = auth.uid()::text or public.peran_admin() is not null));

-- ---------------------------------------------------------------------
-- B. VIEW drv_pesanan + kolom bukti (path foto bukti; kolom baru di urutan terakhir)
-- ---------------------------------------------------------------------
create or replace view drv_pesanan as
select p.urut as id, p.id as kode,
       p.data->>'c' as pelanggan_nama, p.data->>'m' as merchant_nama,
       coalesce(nullif(mm.data->>'adr',''), p.data->>'m') as alamat_ambil,
       case when jsonb_typeof(p.data->'adr') = 'object'
              then coalesce(nullif(concat_ws(', ', nullif(p.data->'adr'->>'street',''), nullif(p.data->'adr'->>'desa',''), nullif(p.data->'adr'->>'kec','')), ''), p.data->'adr'->>'alamat', p.data->'adr'->>'label')
            when jsonb_typeof(p.data->'adr') = 'string' then p.data->>'adr' end as alamat_antar,
       p.data->>'note' as catatan,
       case when (p.data->>'did' = me.id or (coalesce(p.data->>'did','') = '' and coalesce(p.data->>'d','') = me.nama))
            then me.auth_id::text end as driver_id,
       case when p.status in ('Selesai','Dibatalkan','Diantar') then p.status
            when p.status = 'Diproses' and coalesce(p.data->>'d','') = '' and coalesce(p.data->>'did','') = '' then 'Baru'
            else 'Diproses' end as status,
       coalesce(awd_int(p.data->>'fee'), 0)::bigint as ongkir,
       round(coalesce(awd_int(p.data->>'fee'), 0) * ks.kom / 100.0)::bigint as komisi,
       coalesce(p.total, 0)::bigint as total,
       p.data->>'pay' as metode_bayar,
       (awd_ll(mm.data->'x'->>'gps')->>'lat')::float8 as ambil_lat,
       (awd_ll(mm.data->'x'->>'gps')->>'lng')::float8 as ambil_lng,
       case when jsonb_typeof(p.data->'adr') = 'object' and (p.data->'adr'->>'lat') ~ '^-?[0-9.]+$' then (p.data->'adr'->>'lat')::float8 end as antar_lat,
       case when jsonb_typeof(p.data->'adr') = 'object' and (p.data->'adr'->>'lng') ~ '^-?[0-9.]+$' then (p.data->'adr'->>'lng')::float8 end as antar_lng,
       p.diubah_pada as dibuat_pada,
       p.data->>'bukti' as bukti
from pesanan p
join lateral (select d.id, d.nama, d.auth_id, d.status,
                     coalesce((d.data->'x'->>'online') in ('true','1'), false) as online
                from pengguna d where d.tipe = 'driver' and d.auth_id = auth.uid() limit 1) me on true
left join lateral (select m.data from pengguna m where m.tipe = 'merchant'
                    and (m.id = p.data->>'mid' or m.nama = p.data->>'m') limit 1) mm on true
cross join lateral (select coalesce((select case when g.data->>'kom' ~ '^[0-9]+(\.[0-9]+)?$' then (g.data->>'kom')::numeric end
                                       from pengaturan g where g.kunci = 'sistem'), 0) as kom) ks
where (p.status = 'Diproses' and coalesce(p.data->>'d','') = '' and coalesce(p.data->>'did','') = '' and me.status = 'Aktif' and me.online)
   or (p.data->>'did' = me.id)
   or (coalesce(p.data->>'did','') = '' and coalesce(p.data->>'d','') <> '' and p.data->>'d' = me.nama);

revoke all on drv_pesanan from public, anon;
grant select on drv_pesanan to authenticated;

-- ---------------------------------------------------------------------
-- C. PENYELESAIAN PESANAN: wajib foto bukti (dijaga di database, bukan hanya di aplikasi)
-- ---------------------------------------------------------------------
create or replace function selesaikan_pesanan(p_id bigint, p_foto text) returns void
language plpgsql security definer set search_path = public as $$
declare r pengguna%rowtype; o pesanan%rowtype;
begin
  select * into r from pengguna where auth_id = auth.uid() and tipe = 'driver';
  if not found then raise exception 'Akun driver tidak ditemukan'; end if;
  if coalesce(p_foto, '') = '' then raise exception 'Foto bukti pengiriman wajib diambil'; end if;
  if p_foto not like auth.uid()::text || '/%' then raise exception 'Foto bukti tidak valid'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'bukti-antar' and name = p_foto) then
    raise exception 'Foto bukti belum terunggah, coba lagi'; end if;
  select * into o from pesanan where urut = p_id
     and (data->>'did' = r.id or (coalesce(data->>'did','') = '' and coalesce(data->>'d','') <> '' and data->>'d' = r.nama)) for update;
  if not found then raise exception 'Pesanan tidak ditemukan'; end if;
  if o.status <> 'Diantar' then raise exception 'Pesanan harus berstatus Diantar sebelum diselesaikan'; end if;
  update pesanan set status = 'Selesai',
         data = data || jsonb_build_object('s', 'Selesai', 'did', r.id, 'bukti', p_foto,
                                           'bukti_at', to_char(now() at time zone 'Asia/Jakarta', 'YYYY-MM-DD"T"HH24:MI'))
   where urut = p_id;
  update pengguna set data = jsonb_set(data, '{n}', to_jsonb(coalesce(awd_int(data->>'n'), 0) + 1)) where id = r.id;
end $$;

-- ubah_status_pesanan tidak lagi bisa menyelesaikan pesanan tanpa foto (menutup celah dari versi aplikasi lama).
create or replace function ubah_status_pesanan(p_id bigint, p_status text) returns void language plpgsql security definer set search_path = public as $$
declare r pengguna%rowtype; o pesanan%rowtype;
begin
  select * into r from pengguna where auth_id = auth.uid() and tipe = 'driver';
  if not found then raise exception 'Akun driver tidak ditemukan'; end if;
  select * into o from pesanan where urut = p_id
     and (data->>'did' = r.id or (coalesce(data->>'did','') = '' and coalesce(data->>'d','') <> '' and data->>'d' = r.nama)) for update;
  if not found then raise exception 'Pesanan tidak ditemukan'; end if;
  if o.status = 'Diproses' and p_status = 'Diantar' then
    update pesanan set status = 'Diantar', data = data || jsonb_build_object('s', 'Diantar', 'did', r.id) where urut = p_id;
  elsif o.status = 'Diantar' and p_status = 'Selesai' then
    raise exception 'Foto bukti pengiriman wajib. Perbarui aplikasi AWD Driver ke versi terbaru.';
  else
    raise exception 'Perubahan status % ke % tidak diizinkan', o.status, p_status;
  end if;
end $$;

revoke all on function selesaikan_pesanan(bigint, text), ubah_status_pesanan(bigint, text) from public, anon;
grant execute on function selesaikan_pesanan(bigint, text), ubah_status_pesanan(bigint, text) to authenticated;

-- ---------------------------------------------------------------------
-- D. CHAT PER PESANAN: driver <-> toko dan driver <-> pelanggan
--    Satu percakapan = (pesanan_id, kanal). Penulisan hanya lewat fungsi kirim_chat_order.
-- ---------------------------------------------------------------------
create table if not exists chat_order (
  id bigint generated always as identity primary key,
  pesanan_id text not null,                                   -- pesanan.id, mis. ORD-2406
  kanal text not null check (kanal in ('toko', 'pelanggan')), -- lawan bicara driver
  dari text not null check (dari in ('driver', 'toko', 'pelanggan')),
  isi text not null check (length(isi) between 1 and 500),
  dibaca boolean not null default false,
  dibuat_pada timestamptz not null default now());
create index if not exists chat_order_idx on chat_order (pesanan_id, kanal, id);
alter table chat_order enable row level security;

-- Peran pemanggil pada sebuah percakapan: 'driver' | 'toko' | 'pelanggan' | null (tidak terlibat).
create or replace function chat_order_peran(p_pesanan text, p_kanal text) returns text
language plpgsql stable security definer set search_path = public as $$
declare o pesanan%rowtype; r pengguna%rowtype;
begin
  select * into o from pesanan where id = p_pesanan;
  if not found then return null; end if;
  select * into r from pengguna where auth_id = auth.uid() and tipe = 'driver' limit 1;
  if found and (o.data->>'did' = r.id
     or (coalesce(o.data->>'did','') = '' and coalesce(o.data->>'d','') <> '' and o.data->>'d' = r.nama)) then
    return 'driver';
  end if;
  if p_kanal = 'toko' and public.merchant_saya() is not null
     and (o.data->>'mid' = public.merchant_saya() or o.data->>'m' = public.merchant_nama()) then
    return 'toko';
  end if;
  if p_kanal = 'pelanggan' and o.data->>'cid' = auth.uid()::text then
    return 'pelanggan';
  end if;
  return null;
end $$;

drop policy if exists chat_order_baca on chat_order;
create policy chat_order_baca on chat_order for select to authenticated
  using (chat_order_peran(pesanan_id, kanal) is not null or public.peran_admin() is not null);

create or replace function kirim_chat_order(p_pesanan text, p_kanal text, p_isi text) returns void
language plpgsql security definer set search_path = public as $$
declare v_peran text; o pesanan%rowtype;
begin
  if p_kanal not in ('toko', 'pelanggan') then raise exception 'Kanal chat tidak valid'; end if;
  if coalesce(trim(p_isi), '') = '' then raise exception 'Pesan kosong'; end if;
  v_peran := chat_order_peran(p_pesanan, p_kanal);
  if v_peran is null then raise exception 'Anda tidak terlibat dalam pesanan ini'; end if;
  select * into o from pesanan where id = p_pesanan;
  if o.status not in ('Diproses', 'Diantar') then raise exception 'Chat hanya aktif selama pesanan berjalan'; end if;
  insert into chat_order (pesanan_id, kanal, dari, isi) values (p_pesanan, p_kanal, v_peran, left(trim(p_isi), 500));
end $$;

create or replace function baca_chat_order(p_pesanan text, p_kanal text) returns void
language plpgsql security definer set search_path = public as $$
declare v_peran text;
begin
  v_peran := chat_order_peran(p_pesanan, p_kanal);
  if v_peran is null then raise exception 'Anda tidak terlibat dalam pesanan ini'; end if;
  update chat_order set dibaca = true
   where pesanan_id = p_pesanan and kanal = p_kanal and dari <> v_peran and not dibaca;
end $$;

revoke all on function chat_order_peran(text, text), kirim_chat_order(text, text, text), baca_chat_order(text, text) from public, anon;
grant execute on function chat_order_peran(text, text), kirim_chat_order(text, text, text), baca_chat_order(text, text) to authenticated;

do $$ begin alter publication supabase_realtime add table public.chat_order;
exception when duplicate_object then null; end $$;

notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------
-- UNTUK APLIKASI TOKO DAN PELANGGAN (belum ada tampilannya di aplikasi tersebut):
--   Baca  : select * from chat_order where pesanan_id = 'ORD-xxxx' and kanal = 'toko' | 'pelanggan' order by id
--   Kirim : rpc kirim_chat_order(p_pesanan, p_kanal, p_isi)     Tandai dibaca: rpc baca_chat_order(p_pesanan, p_kanal)
--   Kanal 'toko' dipakai driver <-> toko, kanal 'pelanggan' dipakai driver <-> pelanggan.
-- ---------------------------------------------------------------------
