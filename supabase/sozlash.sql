-- schema.sql dan KEYIN ishga tushiring. Bu faylni hech kimga bermang va saytga yuklamang.

-- 1) Super admin: '' ichiga o'z parolingizni yozing (kamida 10 belgi)
select davomat.create_super('admin_super', '13239955azxcvy');

-- 2) Telegram bot (tokenni @BotFather -> /revoke bilan yangilab, yangisini qo'ying)
insert into davomat.settings(k,v) values
 ('bot_token','9210592324:AAHSrjQRgLhLMfyNsR73JKDC-B7aZ2lJIKM'),
 ('chat_id','7714558401')
on conflict(k) do update set v=excluded.v;

-- 3) Sinov xabari
select davomat.tg('Davomat: Telegram ulandi');