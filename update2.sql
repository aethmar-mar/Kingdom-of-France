-- Run once, AFTER update.sql
begin;
create extension if not exists http with schema extensions;
alter table config add guild_id text, add bot_token text, add staff_role text default 'Website Staff';
alter table members add role_staff boolean not null default false;
alter table attendance add deaths int not null default 0, add assists int not null default 0, add caps int not null default 0;

create or replace function is_staff() returns boolean language sql security definer stable set search_path=public as
$$ select exists(select 1 from members where id=auth.uid() and (is_staff or role_staff)) $$;

create function norm(t text) returns text language sql immutable as
$$ select regexp_replace(translate(lower(t),'éÉ','ee'),'[^a-z0-9]','','g') $$;

create function discord_api(verb text, path text) returns extensions.http_response language sql security definer set search_path=public as $$
  select extensions.http((verb, 'https://discord.com/api/v10'||path,
    array[extensions.http_header('Authorization','Bot '||bot_token), extensions.http_header('User-Agent','DiscordBot (https://vercel.app, 1)')],
    'application/json', '')::extensions.http_request) from config $$;
revoke execute on function discord_api(text,text) from public, anon, authenticated;

create function sync_discord() returns text language plpgsql security definer set search_path=public as $$
declare c config; did text; res extensions.http_response; mine jsonb; names text[]; top int; m members; role_id text;
begin
  select * into c from config;
  if c.bot_token is null or c.guild_id is null then return 'not_set_up'; end if;
  select provider_id into did from auth.identities where user_id=auth.uid() and provider='discord';
  if did is null then return 'no_discord'; end if;
  res := discord_api('GET','/guilds/'||c.guild_id||'/members/'||did);
  if res.status=404 then update members set role_staff=false where id=auth.uid(); return 'not_in_server'; end if;
  if res.status<>200 then return 'error'; end if;
  mine := res.content::jsonb->'roles';
  res := discord_api('GET','/guilds/'||c.guild_id||'/roles');
  if res.status<>200 then return 'error'; end if;
  select array_agg(norm(x->>'name')) into names from jsonb_array_elements(res.content::jsonb) x where mine ? (x->>'id');
  select max(ord) into top from ranks where norm(name)=any(names);
  update members set role_staff = coalesce(norm(c.staff_role)=any(names),false), rank_ord=greatest(rank_ord,coalesce(top,1))
    where id=auth.uid() and status='active' returning * into m;
  if m.id is not null and m.rank_ord>coalesce(top,0) then
    select x->>'id' into role_id from jsonb_array_elements(res.content::jsonb) x, ranks r where r.ord=m.rank_ord and norm(x->>'name')=norm(r.name) limit 1;
    if role_id is not null then perform discord_api('PUT','/guilds/'||c.guild_id||'/members/'||did||'/roles/'||role_id); end if;
  end if;
  return 'ok';
end $$;

create or replace function log_battle(title text, kind text, outcome text, rows jsonb) returns jsonb language plpgsql security definer set search_path=public as $$
declare e int; r record; base int := case kind when 'Community battle' then 2 when 'Campaign battle' then 4 end;
begin
  if not is_staff() then raise exception 'Staff only'; end if;
  if base is null then raise exception 'Unknown battle type'; end if;
  insert into events(name,paste_hash) values(title, md5(rows::text||current_date)) returning id into e;
  insert into battles(opponent,result,notes) values(title,outcome,kind);
  for r in with p as (select lower(x->>'name') n, max((x->>'kills')::int) k, max((x->>'deaths')::int) d,
      max((x->>'assists')::int) a, max((x->>'caps')::int) f from jsonb_array_elements(rows) x group by 1),
    t as (select p.*, row_number() over(order by k desc, n) pos from p)
    select m.id, t.* from t join members m on lower(m.roblox_name)=t.n and m.status='active' loop
    insert into attendance(event_id,member_id,kills,deaths,assists,caps) values(e,r.id,r.k,r.d,r.a,r.f);
    perform add_merit(r.id,kind,base,title);
    if r.pos<=5 then perform add_merit(r.id,'Top 5',2,title); end if;
    if r.k>=15 then perform add_merit(r.id,'Kill bonus',case when r.k>=40 then 3 when r.k>=25 then 2 else 1 end,title); end if;
    if r.k>r.d then perform add_merit(r.id,'Positive KDR',1,title); end if;
    if r.f>0 then perform add_merit(r.id,'Flag cap',r.f,title); end if;
  end loop;
  return (select coalesce(jsonb_agg(x->>'name'),'[]') from jsonb_array_elements(rows) x
    where not exists(select 1 from members m where lower(m.roblox_name)=lower(x->>'name') and m.status='active'));
end $$;

create function my_stats() returns table(events bigint, kills bigint, deaths bigint, assists bigint, caps bigint)
language sql security definer stable set search_path=public as
$$ select count(*), coalesce(sum(a.kills),0), coalesce(sum(a.deaths),0), coalesce(sum(a.assists),0), coalesce(sum(a.caps),0)
   from attendance a where a.member_id=auth.uid() $$;
commit;
