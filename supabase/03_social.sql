-- =====================================================================
-- (3) Avatar escolhido, amigos, presença, convites, proteção do login Steam e selo de fundador
-- =====================================================================
alter table public.profiles
  add column if not exists avatar_pick text check (avatar_pick is null or avatar_pick ~ '^av:[a-z0-9-]{1,24}$'),
  add column if not exists friend_code text unique check (friend_code is null or friend_code ~ '^[A-Z2-9]{6}$'),
  add column if not exists last_seen timestamptz,
  add column if not exists presence text check (presence is null or presence in ('menu', 'jogando', 'assistindo', 'fila')),
  add column if not exists presence_room text check (presence_room is null or presence_room ~ '^[A-Z0-9]{4,8}$');

create or replace function private.new_friend_code() returns text
language plpgsql volatile security definer set search_path = '' as $$
declare c text;
begin
  loop
    c := (select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1), '') from generate_series(1, 6));
    exit when not exists (select 1 from public.profiles where friend_code = c);
  end loop;
  return c;
end $$;
update public.profiles set friend_code = private.new_friend_code() where friend_code is null;

create or replace function private.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  nm text;
begin
  nm := coalesce(meta->>'persona_name', meta->>'full_name', meta->>'name', '');
  nm := left(btrim(regexp_replace(nm, '[[:cntrl:]]', '', 'g')), 20);
  if char_length(nm) < 3 then
    nm := 'Jogador ' || lpad(floor(random() * 10000)::int::text, 4, '0');
  end if;
  insert into public.profiles (id, display_name, steam_id, avatar_url, friend_code)
  values (new.id, nm, nullif(meta->>'steam_id', ''),
          case when coalesce(meta->>'avatar_url', meta->>'picture') ~ '^https://' then coalesce(meta->>'avatar_url', meta->>'picture') end,
          private.new_friend_code());
  insert into public.ratings (user_id, season) values (new.id, 1);
  return new;
end $$;

-- selo "usuário fundador": conta criada até o fim de dezembro de 2026 (horário de Brasília)
create or replace function private.is_founder(p public.profiles) returns boolean
language sql stable set search_path = '' as $$ select p.created_at < timestamptz '2027-01-01 00:00:00-03' $$;

create table if not exists public.friendships (
  a uuid not null references auth.users(id) on delete cascade,
  b uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  responded_at timestamptz,
  primary key (a, b),
  check (a <> b)
);
create index if not exists friendships_b on public.friendships (b);
alter table public.friendships enable row level security;

create table if not exists public.invites (
  id bigint generated always as identity primary key,
  from_id uuid not null references auth.users(id) on delete cascade,
  to_id uuid not null references auth.users(id) on delete cascade,
  room text not null check (room ~ '^[A-Z0-9]{4,8}$'),
  created_at timestamptz not null default now(),
  delivered boolean not null default false,
  arena text check (arena is null or arena ~ '^[a-z]{2,16}$'),
  fmt int check (fmt is null or fmt in (1, 3, 5))
);
create index if not exists invites_to on public.invites (to_id, created_at desc);
alter table public.invites enable row level security;

create table if not exists public.openid_nonces (
  nonce text primary key check (char_length(nonce) <= 255),
  created_at timestamptz not null default now()
);
alter table public.openid_nonces enable row level security;

create or replace function private.are_friends(x uuid, y uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.friendships f where f.status = 'accepted' and ((f.a = x and f.b = y) or (f.a = y and f.b = x)))
$$;

create or replace function private.friend_json(p public.profiles, uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', p.id, 'name', p.display_name, 'tag', coalesce(p.tag, private.default_tag(p.display_name)), 'avatar', coalesce(p.avatar_pick, p.avatar_url),
    'founder', private.is_founder(p),
    'online', coalesce(p.last_seen > now() - interval '2 minutes', false),
    'presence', case when p.last_seen > now() - interval '2 minutes' then coalesce(p.presence, 'menu') else 'offline' end,
    'room', case when p.last_seen > now() - interval '2 minutes' and p.presence = 'jogando' then p.presence_room end,
    'last_seen', p.last_seen,
    'rating', (select r.rating from public.ratings r where r.user_id = p.id and r.season = 1))
$$;

create or replace function public.set_avatar(p_pick text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v text := nullif(btrim(coalesce(p_pick, '')), '');
begin
  if (select auth.uid()) is null then raise exception 'precisa entrar'; end if;
  if v is not null and v !~ '^av:[a-z0-9-]{1,24}$' then raise exception 'avatar invalido'; end if;
  update public.profiles set avatar_pick = v where id = (select auth.uid());
  return jsonb_build_object('avatar', v);
end $$;

create or replace function public.friend_request(p_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); t public.profiles; c text := upper(btrim(coalesce(p_code, '')));
begin
  if uid is null then raise exception 'login necessario'; end if;
  c := regexp_replace(c, '^.*#', '');
  select * into t from public.profiles where friend_code = c;
  if not found then raise exception 'codigo nao encontrado'; end if;
  if t.id = uid then raise exception 'esse e o seu proprio codigo'; end if;
  if private.are_friends(uid, t.id) then raise exception 'voces ja sao amigos'; end if;
  if exists (select 1 from public.friendships where a = t.id and b = uid and status = 'pending') then
    update public.friendships set status = 'accepted', responded_at = now() where a = t.id and b = uid;
    return jsonb_build_object('status', 'accepted', 'name', t.display_name);
  end if;
  if (select count(*) from public.friendships where a = uid and status = 'pending') >= 30 then raise exception 'muitos pedidos pendentes'; end if;
  if (select count(*) from public.friendships where (a = uid or b = uid) and status = 'accepted') >= 300 then raise exception 'limite de amigos'; end if;
  insert into public.friendships (a, b) values (uid, t.id) on conflict (a, b) do nothing;
  return jsonb_build_object('status', 'pending', 'name', t.display_name);
end $$;

create or replace function public.friend_respond(p_from uuid, p_accept boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then raise exception 'login necessario'; end if;
  if p_accept then
    update public.friendships set status = 'accepted', responded_at = now() where a = p_from and b = uid and status = 'pending';
  else
    delete from public.friendships where a = p_from and b = uid and status = 'pending';
  end if;
end $$;

create or replace function public.friend_remove(p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then raise exception 'login necessario'; end if;
  delete from public.friendships where (a = uid and b = p_id) or (a = p_id and b = uid);
  delete from public.invites where (from_id = uid and to_id = p_id) or (from_id = p_id and to_id = uid);
end $$;

create or replace function public.friends_list()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then raise exception 'login necessario'; end if;
  return jsonb_build_object(
    'code', (select friend_code from public.profiles where id = uid),
    'friends', coalesce((select jsonb_agg(private.friend_json(p, uid) order by (p.last_seen > now() - interval '2 minutes') desc nulls last, p.display_name)
       from public.friendships f join public.profiles p on p.id = case when f.a = uid then f.b else f.a end
       where f.status = 'accepted' and (f.a = uid or f.b = uid)), '[]'::jsonb),
    'incoming', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.display_name, 'tag', coalesce(p.tag, private.default_tag(p.display_name)), 'avatar', coalesce(p.avatar_pick, p.avatar_url), 'at', f.created_at) order by f.created_at desc)
       from public.friendships f join public.profiles p on p.id = f.a where f.b = uid and f.status = 'pending'), '[]'::jsonb),
    'outgoing', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.display_name, 'tag', coalesce(p.tag, private.default_tag(p.display_name)), 'at', f.created_at) order by f.created_at desc)
       from public.friendships f join public.profiles p on p.id = f.b where f.a = uid and f.status = 'pending'), '[]'::jsonb));
end $$;

create or replace function public.social_poll(p_presence text default 'menu', p_room text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); inv jsonb;
begin
  if uid is null then raise exception 'login necessario'; end if;
  update public.profiles set last_seen = now(),
    presence = case when p_presence in ('menu', 'jogando', 'assistindo', 'fila') then p_presence else 'menu' end,
    presence_room = case when p_presence = 'jogando' and p_room ~ '^[A-Z0-9]{4,8}$' then p_room end
  where id = uid;
  delete from public.invites where created_at < now() - interval '10 minutes';
  select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'from', i.from_id, 'name', p.display_name, 'avatar', coalesce(p.avatar_pick, p.avatar_url), 'room', i.room, 'arena', i.arena, 'fmt', i.fmt, 'at', i.created_at) order by i.created_at desc), '[]'::jsonb)
    into inv
    from public.invites i join public.profiles p on p.id = i.from_id
   where i.to_id = uid and not i.delivered and i.created_at > now() - interval '2 minutes' and private.are_friends(uid, i.from_id);
  update public.invites set delivered = true where to_id = uid and not delivered;
  return jsonb_build_object('invites', inv,
    'incoming', (select count(*) from public.friendships where b = uid and status = 'pending'));
end $$;

create or replace function public.invite_friend(p_to uuid, p_room text, p_arena text default null, p_fmt int default null)
returns void language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); r text := upper(btrim(coalesce(p_room, '')));
begin
  if uid is null then raise exception 'login necessario'; end if;
  if r !~ '^[A-Z0-9]{4,8}$' then raise exception 'sala invalida'; end if;
  if not private.are_friends(uid, p_to) then raise exception 'so da para convidar amigos'; end if;
  if exists (select 1 from public.invites where from_id = uid and to_id = p_to and created_at > now() - interval '5 seconds') then raise exception 'espere um pouco para convidar de novo'; end if;
  insert into public.invites (from_id, to_id, room, arena, fmt)
  values (uid, p_to, r, case when p_arena ~ '^[a-z]{2,16}$' then p_arena end, case when p_fmt in (1, 3, 5) then p_fmt end);
end $$;

create or replace function public.invite_cancel(p_to uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then raise exception 'login necessario'; end if;
  delete from public.invites where from_id = uid and to_id = p_to;
end $$;

-- versões finais de perfil e ranking (com avatar, código de amigo e selo)
create or replace function public.my_profile()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', p.id, 'name', p.display_name, 'avatar', coalesce(p.avatar_pick, p.avatar_url), 'avatar_steam', p.avatar_url, 'steam', p.steam_id is not null, 'admin', p.is_admin,
    'tag', coalesce(p.tag, private.default_tag(p.display_name), 'PPO'), 'rackets', to_jsonb(p.rackets),
    'banned', p.banned, 'ban_reason', p.ban_reason, 'xp', p.xp, 'friend_code', p.friend_code, 'founder', private.is_founder(p), 'since', p.created_at,
    'rating', r.rating, 'games', r.games, 'wins', r.wins, 'losses', r.losses, 'peak', r.peak,
    'rank', (select count(*) + 1 from public.ratings r2 join public.profiles p2 on p2.id = r2.user_id
             where r2.season = 1 and r2.games > 0 and not p2.banned and r2.rating > r.rating))
  from public.profiles p join public.ratings r on r.user_id = p.id and r.season = 1
  where p.id = (select auth.uid())
$$;

create or replace function public.leaderboard(p_limit integer default 50)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.rating desc, x.games desc), '[]'::jsonb)
  from (
    select p.display_name as name, coalesce(p.tag, private.default_tag(p.display_name)) as tag,
           coalesce(p.avatar_pick, p.avatar_url) as avatar, private.is_founder(p) as founder,
           r.rating, r.wins, r.losses, r.games, (p.id = (select auth.uid())) as me
    from public.ratings r join public.profiles p on p.id = r.user_id
    where r.season = 1 and r.games > 0 and not p.banned
    order by r.rating desc, r.games desc
    limit least(greatest(coalesce(p_limit, 50), 1), 100)
  ) x
$$;

revoke all on function public.friend_request(text), public.friend_respond(uuid, boolean), public.friend_remove(uuid), public.friends_list(),
  public.social_poll(text, text), public.invite_friend(uuid, text, text, int), public.invite_cancel(uuid), public.set_avatar(text), public.my_profile() from public, anon;
grant execute on function public.friend_request(text), public.friend_respond(uuid, boolean), public.friend_remove(uuid), public.friends_list(),
  public.social_poll(text, text), public.invite_friend(uuid, text, text, int), public.invite_cancel(uuid), public.set_avatar(text), public.my_profile() to authenticated;
grant execute on function public.leaderboard(int) to anon, authenticated;
revoke all on function private.new_friend_code(), private.are_friends(uuid, uuid), private.friend_json(public.profiles, uuid), private.is_founder(public.profiles),
  private.handle_new_user() from public, anon, authenticated;
