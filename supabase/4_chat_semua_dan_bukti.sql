-- =====================================================================
-- AWD v1.2 - Chat driver <-> toko <-> pelanggan di semua aplikasi + foto bukti terlihat oleh
--            pelanggan, toko, dan admin.
-- Jalankan di Supabase > SQL Editor SETELAH 2_pasang_database.sql dan 3_chat_order_dan_bukti.sql.
-- Aman dijalankan berulang. (Belum diuji di database Anda.)
-- =====================================================================

-- ---------------------------------------------------------------------
-- A. FOTO BUKTI: pelanggan dan toko pemilik pesanan boleh melihat fotonya (lewat tautan bertanda tangan).
--    Foto tetap di bucket PRIVAT; yang boleh membaca: driver pengunggah, admin, pelanggan dan toko pesanan itu.
-- ---------------------------------------------------------------------
create or replace function bukti_boleh(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from pesanan o
     where o.data->>'bukti' = p_name
       and (o.data->>'cid' = auth.uid()::text
            or (public.merchant_saya() is not null
                and (o.data->>'mid' = public.merchant_saya() or o.data->>'m' = public.merchant_nama())))) $$;

drop policy if exists "bukti antar baca" on storage.objects;
create policy "bukti antar baca" on storage.objects for select to authenticated
  using (bucket_id = 'bukti-antar'
         and ((storage.foldername(name))[1] = auth.uid()::text
              or public.peran_admin() is not null
              or public.bukti_boleh(name)));

-- Path foto bukti sebuah pesanan (null bila belum ada atau pemanggil tidak berhak).
create or replace function bukti_pesanan(p_pesanan text) returns text
language plpgsql stable security definer set search_path = public as $$
declare o pesanan%rowtype; r pengguna%rowtype; ok boolean := false;
begin
  select * into o from pesanan where id = p_pesanan;
  if not found then return null; end if;
  if public.peran_admin() is not null or o.data->>'cid' = auth.uid()::text then ok := true; end if;
  if not ok and public.merchant_saya() is not null
     and (o.data->>'mid' = public.merchant_saya() or o.data->>'m' = public.merchant_nama()) then ok := true; end if;
  if not ok then
    select * into r from pengguna where auth_id = auth.uid() and tipe = 'driver' limit 1;
    if found and (o.data->>'did' = r.id
       or (coalesce(o.data->>'did','') = '' and coalesce(o.data->>'d','') <> '' and o.data->>'d' = r.nama)) then ok := true; end if;
  end if;
  if not ok then return null; end if;
  return nullif(o.data->>'bukti', '');
end $$;

-- ---------------------------------------------------------------------
-- B. CHAT: fungsi untuk aplikasi web (Pelanggan dan Toko) yang memakai RPC
-- ---------------------------------------------------------------------
-- Isi percakapan + tandai pesan lawan bicara sebagai terbaca.
create or replace function chat_order_baca(p_pesanan text, p_kanal text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v text;
begin
  v := chat_order_peran(p_pesanan, p_kanal);
  if v is null then raise exception 'Anda tidak terlibat dalam pesanan ini'; end if;
  update chat_order set dibaca = true
   where pesanan_id = p_pesanan and kanal = p_kanal and dari <> v and not dibaca;
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'dari', dari, 'isi', isi,
            'at', to_char(dibuat_pada at time zone 'Asia/Jakarta', 'HH24:MI')) order by id)
          from (select * from chat_order where pesanan_id = p_pesanan and kanal = p_kanal order by id desc limit 100) x), '[]'::jsonb);
end $$;

-- Ringkasan percakapan milik pemanggil: pesan terakhir + jumlah belum dibaca per (pesanan, kanal).
create or replace function chat_order_ringkas() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'pesanan_id', t.pesanan_id, 'kanal', t.kanal, 'dari', t.dari, 'isi', t.isi,
           'at', to_char(t.dibuat_pada at time zone 'Asia/Jakarta', 'DD/MM HH24:MI'), 'belum', t.belum) order by t.id desc), '[]'::jsonb)
  from (
    select distinct on (c.pesanan_id, c.kanal) c.*,
           (select count(*) from chat_order x
             where x.pesanan_id = c.pesanan_id and x.kanal = c.kanal and not x.dibaca
               and x.dari <> chat_order_peran(c.pesanan_id, c.kanal)) as belum
      from (select * from chat_order order by id desc limit 300) c
     where chat_order_peran(c.pesanan_id, c.kanal) is not null
     order by c.pesanan_id, c.kanal, c.id desc) t $$;

revoke all on function bukti_boleh(text), bukti_pesanan(text), chat_order_baca(text, text), chat_order_ringkas() from public, anon;
grant execute on function bukti_boleh(text), bukti_pesanan(text), chat_order_baca(text, text), chat_order_ringkas() to authenticated;

notify pgrst, 'reload schema';
