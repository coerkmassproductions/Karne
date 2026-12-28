-- Supabase > SQL Editor içinde bir kez çalıştırın.
create table public.odalar (
  kod text primary key check (kod ~ '^[0-9]{6}$'),
  ozellikler jsonb not null,
  tur int not null default 1,
  olusturma timestamptz not null default now()
);
create table public.profiller (          -- öz değerler, cihaz başına bir kayıt
  cihaz uuid primary key,                -- gizli anahtar, başkasına asla dönmez
  degerler jsonb not null default '{}'
);
create table public.uyeler (
  id uuid primary key default gen_random_uuid(),
  kod text not null references public.odalar on delete cascade,
  cihaz uuid not null references public.profiller,
  ad text not null check (char_length(ad) between 1 and 20),
  sira timestamptz not null default clock_timestamp(),
  unique (kod, cihaz)
);
create unique index uye_ad_tekil on public.uyeler (kod, lower(translate(ad,'İI','iı')));
create table public.degerlendirmeler (
  kod text not null references public.odalar on delete cascade,
  tur int not null,
  veren uuid not null references public.uyeler on delete cascade,
  puanlar jsonb not null,                -- {hedefUyeId: {özellik: 1..20}}
  primary key (kod, tur, veren)
);

-- ERİŞİM: RLS açık, politika yok. Tablolar doğrudan okunamaz/yazılamaz.
alter table public.odalar enable row level security;
alter table public.profiller enable row level security;
alter table public.uyeler enable row level security;
alter table public.degerlendirmeler enable row level security;
revoke all on public.odalar, public.profiller, public.uyeler, public.degerlendirmeler from anon, authenticated;

create function public.puan_ok(v jsonb) returns boolean language sql immutable as
$$ select coalesce(jsonb_typeof(v)='number' and v::text ~ '^([1-9]|1[0-9]|20)$', false) $$;

create function public.profil_kaydet(p_cihaz uuid, p_degerler jsonb) returns void
language plpgsql security definer set search_path=public as $$
begin
  if exists (select 1 from jsonb_each(p_degerler) e where not puan_ok(e.value)) then
    raise exception 'Değerler 1-20 arası olmalı'; end if;
  insert into profiller values (p_cihaz, p_degerler)
  on conflict (cihaz) do update set degerler = profiller.degerler || excluded.degerler;
end $$;

create function public.oda_ozellikleri(p_kod text) returns jsonb
language sql security definer set search_path=public as
$$ select ozellikler from odalar where kod=p_kod $$;

create function public.odaya_katil(p_cihaz uuid, p_kod text, p_ad text) returns void
language plpgsql security definer set search_path=public as $$
declare o odalar;
begin
  select * into o from odalar where kod=p_kod for update;
  if not found then raise exception 'Oda bulunamadı'; end if;
  if exists (select 1 from uyeler where kod=p_kod and cihaz=p_cihaz) then return; end if;
  if (select count(*) from uyeler where kod=p_kod) >= 4 then raise exception 'Oda dolu (4/4)'; end if;
  if exists (select 1 from uyeler where kod=p_kod
     and lower(translate(ad,'İI','iı')) = lower(translate(trim(p_ad),'İI','iı'))) then
    raise exception 'Bu isim odada kullanılıyor'; end if;
  if not exists (select 1 from profiller where cihaz=p_cihaz
     and degerler ?& array(select jsonb_array_elements_text(o.ozellikler))) then
    raise exception 'Önce öz profilinizi tamamlayın'; end if;
  insert into uyeler(kod,cihaz,ad) values (p_kod,p_cihaz,trim(p_ad));
end $$;

create function public.oda_olustur(p_cihaz uuid, p_ad text, p_ozellikler jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare k text;
begin
  if jsonb_array_length(p_ozellikler) not between 1 and 30
     or exists (select 1 from jsonb_array_elements_text(p_ozellikler) t where char_length(t) not between 1 and 30)
     or (select count(distinct t) from jsonb_array_elements_text(p_ozellikler) t) <> jsonb_array_length(p_ozellikler)
  then raise exception 'Özellik listesi geçersiz'; end if;
  loop
    k := lpad(floor(random()*1000000)::int::text, 6, '0');
    insert into odalar(kod,ozellikler) values (k,p_ozellikler) on conflict do nothing;
    exit when found;
  end loop;
  perform odaya_katil(p_cihaz,k,p_ad);
  return k;
end $$;

create function public.gonder(p_cihaz uuid, p_kod text, p_tur int, p_puanlar jsonb) returns void
language plpgsql security definer set search_path=public as $$
declare o odalar; ben uuid;
begin
  select * into o from odalar where kod=p_kod for update;
  select id into ben from uyeler where kod=p_kod and cihaz=p_cihaz;
  if ben is null then raise exception 'Bu odada değilsiniz'; end if;
  if p_tur <> o.tur then raise exception 'Tur değişti'; end if;
  if (select count(*) from uyeler where kod=p_kod) <> 4 then raise exception '4 kişi gerekli'; end if;
  if (select count(*) from jsonb_object_keys(p_puanlar)) <> 3 or exists (
     select 1 from uyeler u cross join jsonb_array_elements_text(o.ozellikler) t
     where u.kod=p_kod and u.id<>ben and not puan_ok(p_puanlar->(u.id::text)->t))
  then raise exception 'Eksik veya geçersiz puan'; end if;
  insert into degerlendirmeler values (p_kod,p_tur,ben,p_puanlar) on conflict do nothing;
end $$;

-- Puanlar ve öz profiller yalnızca 4/4 olunca döner.
create function public.durum(p_cihaz uuid, p_kod text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare o odalar; ben uuid; n int;
begin
  select * into o from odalar where kod=p_kod;
  select id into ben from uyeler where kod=p_kod and cihaz=p_cihaz;
  if ben is null then return null; end if;
  select count(*) into n from degerlendirmeler where kod=p_kod and tur=o.tur;
  return jsonb_build_object('kod',p_kod,'tur',o.tur,'ozellikler',o.ozellikler,'ben',ben,'sayi',n,
    'uyeler', (select jsonb_agg(jsonb_build_object('id',u.id,'ad',u.ad,
        'gonderdi', exists(select 1 from degerlendirmeler d where d.kod=p_kod and d.tur=o.tur and d.veren=u.id),
        'profil', case when n=4 then p.degerler end) order by u.sira)
      from uyeler u join profiller p using (cihaz) where u.kod=p_kod),
    'puanlar', case when n=4 then
      (select jsonb_object_agg(veren,puanlar) from degerlendirmeler where kod=p_kod and tur=o.tur) end);
end $$;

create function public.yeni_tur(p_cihaz uuid, p_kod text, p_tur int) returns void
language sql security definer set search_path=public as $$
  update odalar set tur=tur+1 where kod=p_kod and tur=p_tur
    and exists (select 1 from uyeler where kod=p_kod and cihaz=p_cihaz)
    and (select count(*) from degerlendirmeler where kod=p_kod and tur=p_tur)=4
$$;

create function public.odadan_ayril(p_cihaz uuid, p_kod text) returns void
language plpgsql security definer set search_path=public as $$
declare t int;
begin
  select tur into t from odalar where kod=p_kod for update;
  if exists (select 1 from degerlendirmeler where kod=p_kod and tur=t) then
    raise exception 'Puan gönderimi başladı, ayrılamazsınız'; end if;
  delete from uyeler where kod=p_kod and cihaz=p_cihaz;
end $$;

grant execute on function public.profil_kaydet, public.oda_ozellikleri, public.odaya_katil,
  public.oda_olustur, public.gonder, public.durum, public.yeni_tur, public.odadan_ayril to anon, authenticated;
