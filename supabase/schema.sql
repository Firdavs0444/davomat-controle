-- =====================================================================
-- DAVOMAT: Supabase -> SQL Editor -> New query -> hammasini qo'yib RUN.
-- Hamma jadval yopiq "davomat" sxemasida: sayt ularga to'g'ridan-to'g'ri
-- kira olmaydi, faqat public.dv() funksiyasi orqali ishlaydi.
-- Eski public jadvallaringiz o'chirilmaydi. Qayta RUN qilish xavfsiz.
-- =====================================================================
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
create schema if not exists davomat;
revoke all on schema davomat from public;

create table if not exists davomat.supers(
  id uuid primary key default gen_random_uuid(),
  login text unique not null, pass text not null);

create table if not exists davomat.centers(
  id uuid primary key default gen_random_uuid(),
  name text not null, phone text, email text,
  pass text not null,
  status text not null default 'active' check(status in ('active','blocked')),
  fee numeric(14,2) not null default 0 check(fee>=0),
  next_payment date not null,
  contract_date date not null default current_date);
create unique index if not exists centers_name on davomat.centers(lower(btrim(name)));

create table if not exists davomat.staff(
  id uuid primary key default gen_random_uuid(),
  center_id uuid not null references davomat.centers(id) on delete cascade,
  name text not null,
  role text not null check(role in ('admin','teacher')),
  pass text not null);

create table if not exists davomat.groups(
  id uuid primary key default gen_random_uuid(),
  center_id uuid not null references davomat.centers(id) on delete cascade,
  name text not null,
  teacher_id uuid references davomat.staff(id) on delete set null);

create table if not exists davomat.students(
  id uuid primary key default gen_random_uuid(),
  center_id uuid not null references davomat.centers(id) on delete cascade,
  group_id uuid not null references davomat.groups(id) on delete cascade,
  name text not null, phone text,
  fee numeric(14,2) not null default 0 check(fee>=0),
  next_payment date not null);

create table if not exists davomat.attendance(
  student_id uuid not null references davomat.students(id) on delete cascade,
  group_id uuid not null references davomat.groups(id) on delete cascade,
  day date not null,
  status text not null check(status in ('present','absent','excused')),
  primary key(student_id,day));

create table if not exists davomat.applications(
  id uuid primary key default gen_random_uuid(),
  name text not null, phone text not null, email text not null,
  status text not null default 'yangi' check(status in ('yangi','boglanildi','ulandi')),
  created_at timestamptz not null default now());

create table if not exists davomat.payments(
  id uuid primary key default gen_random_uuid(),
  center_id uuid not null references davomat.centers(id) on delete cascade,
  amount numeric(14,2) not null, method text not null default 'qolda',
  created_at timestamptz not null default now());

create table if not exists davomat.sessions(
  hash text primary key,
  kind text not null check(kind in ('super','center','staff')),
  center_id uuid references davomat.centers(id) on delete cascade,
  staff_id uuid references davomat.staff(id) on delete cascade,
  expires_at timestamptz not null);

create table if not exists davomat.fails(
  k text not null, at timestamptz not null default now());

create table if not exists davomat.settings(k text primary key, v text not null);

-- ---------------- yordamchi funksiyalar ----------------
create or replace function davomat.today() returns date language sql stable
as $$ select (now() at time zone 'Asia/Tashkent')::date $$;

create or replace function davomat.hash_pass(p text) returns text
language sql volatile set search_path=extensions,public
as $$ select crypt(p, gen_salt('bf',8)) $$;

create or replace function davomat.check_pass(p text, h text) returns boolean
language sql stable set search_path=extensions,public
as $$ select crypt(p,h)=h $$;

create or replace function davomat.new_session(k text, c uuid, s uuid, ttl interval)
returns text language plpgsql set search_path=davomat,extensions,public as $$
declare t text := encode(gen_random_bytes(32),'hex');
begin
  delete from sessions where expires_at < now();
  insert into sessions values(encode(digest(t,'sha256'),'hex'),k,c,s,now()+ttl);
  return t;
end $$;

-- Super admin yaratish yoki parolini almashtirish (faqat SQL Editor'dan)
create or replace function davomat.create_super(l text, p text) returns void
language plpgsql set search_path=davomat,public as $$
begin
  if length(coalesce(p,''))<10 then raise exception 'Super admin paroli kamida 10 belgi'; end if;
  insert into supers(login,pass) values(l,hash_pass(p))
  on conflict(login) do update set pass=excluded.pass;
end $$;

-- Xodim paroli markaz ichida takrorlanmasligi kerak (odam parolidan taniladi)
create or replace function davomat.free_pass(c uuid, p text, skip uuid default null)
returns void language plpgsql set search_path=davomat,public as $$
begin
  if length(coalesce(p,''))<6 then raise exception 'Parol kamida 6 belgi bo''lsin'; end if;
  if exists(select 1 from staff where center_id=c and id is distinct from skip and check_pass(p,pass))
     or exists(select 1 from centers where id=c and check_pass(p,pass))
  then raise exception 'Bu parolni ishlatib bo''lmaydi, boshqasini tanlang'; end if;
end $$;

create or replace function davomat.tg(msg text) returns void
language plpgsql set search_path=davomat,public as $$
declare tok text; chat text;
begin
  select v into tok from settings where k='bot_token';
  select v into chat from settings where k='chat_id';
  if tok is null or chat is null then return; end if;
  perform net.http_post(
    url := 'https://api.telegram.org/bot'||tok||'/sendMessage',
    body := jsonb_build_object('chat_id',chat,'text',msg));
exception when others then raise warning 'Telegram: %', sqlerrm;
end $$;

-- Har kuni: eslatma, kechikish ro'yxati, 3 kundan keyin bloklash (o'chirilmaydi)
create or replace function davomat.daily() returns void
language plpgsql set search_path=davomat,public as $$
declare c record; n int; late text := '';
begin
  for c in select * from centers order by next_payment loop
    n := c.next_payment - today();
    if n in (3,1,0) and c.status='active' then
      perform tg(format('⏰ %s: to''lovga %s kun qoldi. Summa: %s, sana: %s, tel: %s',
        c.name,n,c.fee,c.next_payment,coalesce(c.phone,'-')));
    elsif n<0 then
      if n < -3 and c.status='active' then
        update centers set status='blocked' where id=c.id;
        delete from sessions where center_id=c.id;
      end if;
      late := late || format(E'\n%s: %s kun, summa %s, tel %s', c.name,-n,c.fee,coalesce(c.phone,'-'));
    end if;
  end loop;
  if late<>'' then perform tg('⚠️ To''lovi kechikkanlar:'||late); end if;
end $$;

-- ---------------- saytning yagona kirish nuqtasi ----------------
create or replace function public.dv(a text, t text default null, p jsonb default '{}')
returns jsonb language plpgsql security definer
set search_path=davomat,extensions,public as $$
declare
  s sessions; me staff; c centers; g groups; st students; su supers;
  kind text; cid uuid; x uuid; fk text; r jsonb; d date; m date; e jsonb;
begin
  p := coalesce(p,'{}');

  -- ===== kirishsiz amallar =====
  if a='apply' then
    if length(btrim(coalesce(p->>'name',''))) not between 2 and 100
       or coalesce(p->>'phone','') !~ '^\+?[0-9 ()-]{9,20}$'
       or coalesce(p->>'email','') !~ '^[^ @]+@[^ @]+\.[^ @]+$' or length(p->>'email')>120
    then raise exception 'Ma''lumotlarni to''g''ri to''ldiring'; end if;
    if (select count(*) from applications where created_at>now()-interval '1 hour')>=30
       or (select count(*) from applications where phone=p->>'phone' and created_at>now()-interval '1 hour')>=3
    then raise exception 'Juda ko''p urinish. Keyinroq yuboring'; end if;
    insert into applications(name,phone,email) values(btrim(p->>'name'),p->>'phone',p->>'email');
    perform tg(format(E'🆕 Yangi ariza\nMarkaz: %s\nTelefon: %s\nEmail: %s\nVaqt: %s',
      p->>'name',p->>'phone',p->>'email',to_char(now() at time zone 'Asia/Tashkent','DD.MM.YYYY HH24:MI')));
    return '{"ok":true}';
  end if;

  -- Noto'g'ri parolda "raise" emas, {"error"} qaytariladi: urinish bazada saqlanib qolsin
  if a in ('center_login','super_login') then
    fk := a||':'||lower(btrim(coalesce(p->>'login','')));
    delete from fails where at < now()-interval '15 minutes';
    if (select count(*) from fails f where f.k=fk)>=10 then
      return '{"error":"Juda ko''p xato urinish. 15 daqiqadan keyin urining"}'; end if;
    if a='center_login' then
      select * into c from centers where lower(btrim(name))=lower(btrim(p->>'login'));
      if c.id is null or not check_pass(coalesce(p->>'password',''),c.pass) then
        insert into fails(k) values(fk);
        return '{"error":"Markaz nomi yoki paroli noto''g''ri"}'; end if;
      if c.status<>'active' then return '{"error":"Markaz bloklangan. Biz bilan bog''laning"}'; end if;
      return jsonb_build_object('token',new_session('center',c.id,null,interval '30 days'),'center',c.name);
    end if;
    select * into su from supers where login=btrim(p->>'login');
    if su.id is null or not check_pass(coalesce(p->>'password',''),su.pass) then
      insert into fails(k) values(fk);
      return '{"error":"Login yoki parol noto''g''ri"}'; end if;
    return jsonb_build_object('token',new_session('super',null,null,interval '12 hours'));
  end if;

  -- ===== sessiyani tekshirish =====
  select * into s from sessions where hash=encode(digest(coalesce(t,''),'sha256'),'hex') and expires_at>now();
  if s.hash is null then raise exception 'SESSIYA: qaytadan kiring'; end if;
  if a='logout' then delete from sessions where hash=s.hash; return '{"ok":true}'; end if;
  if s.center_id is not null then
    select * into c from centers where id=s.center_id;
    if c.status<>'active' then raise exception 'SESSIYA: markaz bloklangan'; end if;
  end if;
  cid := s.center_id;

  -- Markaz kirgan: endi admin yoki ustoz o'z parolini yozadi
  if a='staff_login' then
    if s.kind<>'center' then raise exception 'Ruxsat yo''q'; end if;
    fk := 'staff:'||cid;
    delete from fails where at < now()-interval '15 minutes';
    if (select count(*) from fails f where f.k=fk)>=10 then
      return '{"error":"Juda ko''p xato urinish. 15 daqiqadan keyin urining"}'; end if;
    select * into me from staff where center_id=cid and role=p->>'role'
      and check_pass(coalesce(p->>'password',''),pass) limit 1;
    if me.id is null then
      insert into fails(k) values(fk);
      return '{"error":"Parol noto''g''ri"}'; end if;
    return jsonb_build_object('token',new_session('staff',cid,me.id,interval '12 hours'),
      'role',me.role,'name',me.name);
  end if;

  kind := s.kind;
  if s.kind='staff' then
    select * into me from staff where id=s.staff_id;
    kind := me.role;
  end if;
  if kind='center' then raise exception 'Ruxsat yo''q'; end if;

  -- ===== SUPER ADMIN =====
  if kind='super' then
    if a='super_data' then
      return jsonb_build_object('today',today(),
        'centers',(select coalesce(jsonb_agg(to_jsonb(z)-'pass' order by z.next_payment),'[]') from centers z),
        'admins',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'center_id',center_id,'name',name)),'[]') from staff where role='admin'),
        'apps',(select coalesce(jsonb_agg(to_jsonb(z) order by z.created_at desc),'[]')
                from (select * from applications order by created_at desc limit 100) z));
    elsif a='center_add' then
      if btrim(coalesce(p->>'name',''))='' or btrim(coalesce(p->>'admin_name',''))='' then raise exception 'Nom va admin ismini yozing'; end if;
      if length(coalesce(p->>'password',''))<8 then raise exception 'Markaz paroli kamida 8 belgi'; end if;
      if exists(select 1 from centers where lower(btrim(name))=lower(btrim(p->>'name'))) then raise exception 'Bu nomli markaz bor'; end if;
      insert into centers(name,phone,email,pass,fee,next_payment)
        values(btrim(p->>'name'),p->>'phone',p->>'email',hash_pass(p->>'password'),
               coalesce(nullif(p->>'fee','')::numeric,0),(p->>'next_payment')::date) returning id into x;
      perform free_pass(x,p->>'admin_password');
      insert into staff(center_id,name,role,pass) values(x,btrim(p->>'admin_name'),'admin',hash_pass(p->>'admin_password'));
    elsif a='center_edit' then
      if btrim(coalesce(p->>'name',''))='' then raise exception 'Nomni yozing'; end if;
      if exists(select 1 from centers where lower(btrim(name))=lower(btrim(p->>'name')) and id<>(p->>'id')::uuid) then raise exception 'Bu nomli markaz bor'; end if;
      update centers set name=btrim(p->>'name'), phone=p->>'phone', fee=coalesce(nullif(p->>'fee','')::numeric,0),
        next_payment=(p->>'next_payment')::date where id=(p->>'id')::uuid;
      if coalesce(p->>'password','')<>'' then
        if length(p->>'password')<8 then raise exception 'Markaz paroli kamida 8 belgi'; end if;
        if exists(select 1 from staff where center_id=(p->>'id')::uuid and check_pass(p->>'password',pass)) then raise exception 'Boshqa parol tanlang'; end if;
        update centers set pass=hash_pass(p->>'password') where id=(p->>'id')::uuid;
        delete from sessions where center_id=(p->>'id')::uuid;
      end if;
    elsif a='admin_reset' then
      select * into me from staff where id=(p->>'id')::uuid and role='admin';
      if me.id is null then raise exception 'Admin topilmadi'; end if;
      perform free_pass(me.center_id,p->>'password',me.id);
      update staff set pass=hash_pass(p->>'password') where id=me.id;
      delete from sessions where staff_id=me.id;
    elsif a='center_paid' then
      select * into c from centers where id=(p->>'id')::uuid;
      if c.id is null then raise exception 'Topilmadi'; end if;
      d := (c.next_payment + interval '1 month')::date;
      if d < today() then d := (today() + interval '1 month')::date; end if;
      update centers set next_payment=d, status='active' where id=c.id;
      insert into payments(center_id,amount) values(c.id,c.fee);
    elsif a='center_status' then
      update centers set status=p->>'status' where id=(p->>'id')::uuid;
      if p->>'status'='blocked' then delete from sessions where center_id=(p->>'id')::uuid; end if;
    elsif a='center_delete' then
      delete from centers where id=(p->>'id')::uuid and status='blocked' and name=p->>'confirm';
      if not found then raise exception 'Avval bloklang va markaz nomini aniq yozing'; end if;
    elsif a='app_status' then
      update applications set status=p->>'status' where id=(p->>'id')::uuid;
    else raise exception 'Ruxsat yo''q';
    end if;
    return '{"ok":true}';
  end if;

  -- ===== ADMIN va USTOZ: umumiy amallar (faqat o'z markazi) =====
  if a='data' then
    return jsonb_build_object('today',today(),'role',kind,'name',me.name,
      'center',jsonb_build_object('name',c.name,'next_payment',c.next_payment,'fee',c.fee),
      'staff',case when kind='admin' then (select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'role',role) order by role,name),'[]') from staff where center_id=cid) else '[]' end,
      'groups',(select coalesce(jsonb_agg(jsonb_build_object('id',gr.id,'name',gr.name,'teacher_id',gr.teacher_id,'teacher',u.name,
                  'count',(select count(*) from students z where z.group_id=gr.id)) order by gr.name),'[]')
                from groups gr left join staff u on u.id=gr.teacher_id
                where gr.center_id=cid and (kind='admin' or gr.teacher_id=me.id)),
      'students',(select coalesce(jsonb_agg(to_jsonb(z) order by z.name),'[]') from students z join groups gr on gr.id=z.group_id
                where z.center_id=cid and (kind='admin' or gr.teacher_id=me.id)));
  elsif a in ('student_add','student_edit') then
    if btrim(coalesce(p->>'name',''))='' then raise exception 'Ismni yozing'; end if;
    select * into g from groups where id=(p->>'group_id')::uuid and center_id=cid and (kind='admin' or teacher_id=me.id);
    if g.id is null then raise exception 'Guruh topilmadi'; end if;
    if a='student_add' then
      insert into students(center_id,group_id,name,phone,fee,next_payment)
      values(cid,g.id,btrim(p->>'name'),p->>'phone',
        case when kind='admin' then coalesce(nullif(p->>'fee','')::numeric,0) else 0 end,
        (today()+interval '1 month')::date);
    else
      select z.* into st from students z join groups gr on gr.id=z.group_id
        where z.id=(p->>'id')::uuid and z.center_id=cid and (kind='admin' or gr.teacher_id=me.id);
      if st.id is null then raise exception 'O''quvchi topilmadi'; end if;
      update students set name=btrim(p->>'name'), phone=p->>'phone', group_id=g.id,
        fee=case when kind='admin' then coalesce(nullif(p->>'fee','')::numeric,0) else fee end where id=st.id;
    end if;
    return '{"ok":true}';
  elsif a in ('att_get','att_save') then
    select * into g from groups where id=(p->>'group_id')::uuid and center_id=cid and (kind='admin' or teacher_id=me.id);
    if g.id is null then raise exception 'Guruh topilmadi'; end if;
    d := (p->>'day')::date;
    if a='att_get' then
      return (select coalesce(jsonb_object_agg(student_id,status),'{}') from attendance where group_id=g.id and day=d);
    end if;
    if d is null or d>today() then raise exception 'Kelajak sanaga davomat qilib bo''lmaydi'; end if;
    for e in select * from jsonb_array_elements(p->'records') loop
      insert into attendance(student_id,group_id,day,status)
      select id,g.id,d,e->>'status' from students where id=(e->>'student_id')::uuid and group_id=g.id
      on conflict(student_id,day) do update set status=excluded.status, group_id=excluded.group_id;
    end loop;
    return '{"ok":true}';
  end if;

  -- ===== faqat ADMIN =====
  if kind<>'admin' then raise exception 'Ruxsat yo''q'; end if;
  x := nullif(p->>'id','')::uuid;

  if a='staff_add' then
    if btrim(coalesce(p->>'name',''))='' then raise exception 'Ismni yozing'; end if;
    perform free_pass(cid,p->>'password');
    insert into staff(center_id,name,role,pass) values(cid,btrim(p->>'name'),p->>'role',hash_pass(p->>'password'));
  elsif a='staff_reset' then
    if not exists(select 1 from staff where id=x and center_id=cid) then raise exception 'Topilmadi'; end if;
    perform free_pass(cid,p->>'password',x);
    update staff set pass=hash_pass(p->>'password') where id=x;
    delete from sessions where staff_id=x and hash<>s.hash;
  elsif a='staff_delete' then
    if x=me.id then raise exception 'O''zingizni o''chira olmaysiz'; end if;
    delete from staff where id=x and center_id=cid;
  elsif a in ('group_add','group_edit') then
    if btrim(coalesce(p->>'name',''))='' then raise exception 'Guruh nomini yozing'; end if;
    if nullif(p->>'teacher_id','') is not null and not exists(
       select 1 from staff where id=(p->>'teacher_id')::uuid and center_id=cid and role='teacher')
    then raise exception 'Ustoz topilmadi'; end if;
    if a='group_add' then
      insert into groups(center_id,name,teacher_id) values(cid,btrim(p->>'name'),nullif(p->>'teacher_id','')::uuid);
    else
      update groups set name=btrim(p->>'name'), teacher_id=nullif(p->>'teacher_id','')::uuid where id=x and center_id=cid;
    end if;
  elsif a='group_delete' then
    if exists(select 1 from students where group_id=x and center_id=cid) then raise exception 'Guruhda o''quvchi bor'; end if;
    delete from groups where id=x and center_id=cid;
  elsif a='student_delete' then
    delete from students where id=x and center_id=cid;
  elsif a='student_paid' then
    update students set next_payment=(next_payment+interval '1 month')::date where id=x and center_id=cid;
  elsif a='report' then
    m := ((p->>'month')||'-01')::date;
    select coalesce(jsonb_agg(to_jsonb(q) order by q.name),'[]') into r from (
      select z.name, gr.name as group_name,
        count(*) filter(where att.status='present') as present,
        count(*) filter(where att.status='absent') as absent,
        count(*) filter(where att.status='excused') as excused
      from students z join groups gr on gr.id=z.group_id
      left join attendance att on att.student_id=z.id and att.day>=m and att.day<m+interval '1 month'
      where z.center_id=cid group by z.id,z.name,gr.name) q;
    return r;
  else raise exception 'Noma''lum amal';
  end if;
  return '{"ok":true}';
end $$;

revoke all on function public.dv(text,text,jsonb) from public;
grant execute on function public.dv(text,text,jsonb) to anon, authenticated;
revoke execute on all functions in schema davomat from public;
notify pgrst, 'reload schema';

-- ---------------- Telegram va kunlik tekshiruv ----------------
create extension if not exists pg_net;
create extension if not exists pg_cron;
-- Har kuni 09:00 (Toshkent) = 04:00 UTC
select cron.schedule('davomat-daily','0 4 * * *','select davomat.daily()');