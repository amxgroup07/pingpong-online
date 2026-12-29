-- =====================================================================
-- Ping Pong Online — banco (Supabase). Base: perfis, elo, fila ranqueada e partidas.
-- Tudo é lido e alterado por funções do servidor (RPC); as tabelas não têm acesso direto.
-- =====================================================================
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null check (char_length(display_name) between 3 and 20),
  steam_id text unique check (steam_id is null or steam_id ~ '^7656[0-9]{13}$'),
  avatar_url text check (avatar_url is null or avatar_url ~ '^https://'),
  is_admin boolean not null default false,
  xp int not null default 0 check (xp >= 0),
  created_at timestamptz not null default now()
);
alter table public.profiles enable row level security;

create table if not exists public.ratings (
  user_id uuid not null references auth.users(id) on delete cascade,
  season int not null default 1,
  rating int not null default 1000,
  games int not null default 0,
  wins int not null default 0,
  losses int not null default 0,
  abandons int not null default 0,
  peak int not null default 1000,
  updated_at timestamptz not null default now(),
  primary key (user_id, season)
);
alter table public.ratings enable row level security;
create index if not exists ratings_board on public.ratings (season, rating desc) where games > 0;

create table if not exists public.matches (
  id uuid primary key default gen_random_uuid(),
  host_id uuid not null references auth.users(id) on delete cascade,
  guest_id uuid not null references auth.users(id) on delete cascade,
  room text not null check (room ~ '^[A-Z0-9]{4,8}$'),
  status text not null default 'playing' check (status in ('playing', 'done', 'disputed', 'void', 'abandoned')),
  host_my int, host_opp int, host_final boolean, host_at timestamptz,
  guest_my int, guest_opp int, guest_final boolean, guest_at timestamptz,
  winner_id uuid,
  host_before int, host_delta int, guest_before int, guest_delta int,
  created_at timestamptz not null default now(),
  finished_at timestamptz
);
alter table public.matches enable row level security;
create index if not exists matches_open on public.matches (status, created_at) where status = 'playing';

create table if not exists public.ranked_queue (
  user_id uuid primary key references auth.users(id) on delete cascade,
  rating int not null default 1000,
  joined_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  match_id uuid references public.matches(id) on delete set null
);
alter table public.ranked_queue enable row level security;

-- ---------- conta nova: perfil + elo ----------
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
  insert into public.profiles (id, display_name, steam_id, avatar_url)
  values (new.id, nm, nullif(meta->>'steam_id', ''),
          case when coalesce(meta->>'avatar_url', meta->>'picture') ~ '^https://' then coalesce(meta->>'avatar_url', meta->>'picture') end);
  insert into public.ratings (user_id, season) values (new.id, 1);
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function private.handle_new_user();

-- ---------- elo ----------
create or replace function private.k_factor(games int) returns int
language sql immutable set search_path = '' as $$ select case when games < 10 then 40 when games < 30 then 24 else 16 end $$;

-- aplica o resultado: p_winner ganha; p_half = vitória por abandono (vencedor leva metade)
create or replace function private.apply_result(p_match uuid, p_winner uuid, p_status text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  m public.matches; loser uuid; rw public.ratings; rl public.ratings;
  ew float8; dw int; dl int;
begin
  select * into m from public.matches where id = p_match for update;
  if not found or m.status <> 'playing' then return; end if;
  loser := case when p_winner = m.host_id then m.guest_id else m.host_id end;
  select * into rw from public.ratings where user_id = p_winner and season = 1 for update;
  select * into rl from public.ratings where user_id = loser and season = 1 for update;
  ew := 1.0 / (1.0 + power(10.0, (rl.rating - rw.rating) / 400.0));
  dw := greatest(1, round(private.k_factor(rw.games) * (1.0 - ew))::int);
  dl := -greatest(1, round(private.k_factor(rl.games) * (1.0 - ew))::int);
  if p_status = 'abandoned' then dw := greatest(1, round(dw / 2.0)::int); end if;
  update public.ratings set rating = greatest(100, rating + dw), games = games + 1, wins = wins + 1,
    peak = greatest(peak, rating + dw), updated_at = now() where user_id = p_winner and season = 1;
  update public.ratings set rating = greatest(100, rating + dl), games = games + 1, losses = losses + 1,
    abandons = abandons + case when p_status = 'abandoned' then 1 else 0 end, updated_at = now() where user_id = loser and season = 1;
  update public.matches set status = p_status, winner_id = p_winner, finished_at = now(),
    host_before = case when m.host_id = p_winner then rw.rating else rl.rating end,
    host_delta = case when m.host_id = p_winner then dw else dl end,
    guest_before = case when m.guest_id = p_winner then rw.rating else rl.rating end,
    guest_delta = case when m.guest_id = p_winner then dw else dl end
   where id = p_match;
  delete from public.ranked_queue where match_id = p_match;
end $$;

-- partidas paradas: abandono depois de 3 min, anulada depois de 30 min sem placar
create or replace function private.finalize_stale()
returns void language plpgsql security definer set search_path = '' as $$
declare m public.matches;
begin
  delete from public.ranked_queue where match_id is null and last_seen < now() - interval '30 seconds';
  for m in select * from public.matches where status = 'playing' and created_at < now() - interval '3 minutes' for update skip locked loop
    if m.host_at is null and m.guest_at is null then
      if m.created_at < now() - interval '30 minutes' then update public.matches set status = 'void', finished_at = now() where id = m.id; end if;
    elsif m.host_at is not null and m.guest_at is null and m.host_at < now() - interval '3 minutes' then
      -- só o anfitrião relatou: se ele estava ganhando ou o outro saiu, vitória por abandono; senão anula
      if coalesce(m.host_final, false) = false or m.host_my > m.host_opp then perform private.apply_result(m.id, m.host_id, 'abandoned');
      else update public.matches set status = 'void', finished_at = now() where id = m.id; end if;
    elsif m.guest_at is not null and m.host_at is null and m.guest_at < now() - interval '3 minutes' then
      if coalesce(m.guest_final, false) = false or m.guest_my > m.guest_opp then perform private.apply_result(m.id, m.guest_id, 'abandoned');
      else update public.matches set status = 'void', finished_at = now() where id = m.id; end if;
    elsif m.host_at is not null and m.guest_at is not null and not (coalesce(m.host_final, false) and coalesce(m.guest_final, false))
          and greatest(m.host_at, m.guest_at) < now() - interval '3 minutes' then
      update public.matches set status = 'void', finished_at = now() where id = m.id;   -- os dois caíram
    end if;
  end loop;
end $$;

create or replace function private.match_json(m public.matches, uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('status', 'matched', 'match_id', m.id, 'room', m.room,
    'role', case when m.host_id = uid then 'host' else 'guest' end,
    'opponent', (select jsonb_build_object('name', p.display_name, 'rating', r.rating, 'games', r.games)
                 from public.profiles p join public.ratings r on r.user_id = p.id and r.season = 1
                 where p.id = case when m.host_id = uid then m.guest_id else m.host_id end))
$$;

create or replace function private.result_json(m public.matches, uid uuid) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('status', m.status,
    'before', case when m.host_id = uid then m.host_before else m.guest_before end,
    'delta', case when m.host_id = uid then m.host_delta else m.guest_delta end,
    'won', m.winner_id = uid)
$$;

-- ---------- fila ----------
create or replace function public.queue_tick()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := (select auth.uid());
  me public.ranked_queue; other public.ranked_queue; m public.matches;
  my_rating int; rm text;
begin
  if uid is null then raise exception 'login necessario'; end if;
  if exists (select 1 from public.profiles where id = uid and banned) then raise exception 'conta suspensa'; end if;
  perform private.finalize_stale();
  select rating into my_rating from public.ratings where user_id = uid and season = 1;
  select * into me from public.ranked_queue where user_id = uid for update;
  if found and me.match_id is not null then
    select * into m from public.matches where id = me.match_id;
    if found and m.status = 'playing' and m.created_at > now() - interval '2 minutes' then
      update public.ranked_queue set last_seen = now() where user_id = uid;
      return private.match_json(m, uid);
    end if;
    delete from public.ranked_queue where user_id = uid;
  end if;
  insert into public.ranked_queue (user_id, rating) values (uid, my_rating)
    on conflict (user_id) do update set last_seen = now(), rating = excluded.rating
    returning * into me;
  select * into other from public.ranked_queue q
   where q.user_id <> uid and q.match_id is null and q.last_seen > now() - interval '8 seconds'
     and abs(q.rating - my_rating) <= least(600, 100 + 10 * extract(epoch from (now() - least(q.joined_at, me.joined_at)))::int)
   order by q.joined_at
   limit 1
   for update skip locked;
  if found then
    rm := (select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1), '') from generate_series(1, 6));
    insert into public.matches (host_id, guest_id, room) values (other.user_id, uid, rm) returning * into m;
    update public.ranked_queue set match_id = m.id, last_seen = now() where user_id in (uid, other.user_id);
    return private.match_json(m, uid);
  end if;
  return jsonb_build_object('status', 'waiting', 'waiting_s', extract(epoch from (now() - me.joined_at))::int);
end $$;

create or replace function public.queue_leave()
returns void language sql security definer set search_path = '' as $$
  delete from public.ranked_queue where user_id = (select auth.uid()) and match_id is null
$$;

-- ---------- placar: cada um manda o seu; só vale quando os dois batem ----------
create or replace function public.report_result(p_match uuid, p_my int, p_opp int, p_final boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); m public.matches; is_host boolean;
begin
  if uid is null then raise exception 'login necessario'; end if;
  select * into m from public.matches where id = p_match for update;
  if not found or uid not in (m.host_id, m.guest_id) then raise exception 'partida nao encontrada'; end if;
  if m.status <> 'playing' then return private.result_json(m, uid); end if;
  if p_my is null or p_opp is null or p_my < 0 or p_opp < 0 or p_my > 99 or p_opp > 99 then raise exception 'placar invalido'; end if;
  is_host := uid = m.host_id;
  if is_host then
    if m.host_at is not null and coalesce(m.host_final, false) then return private.result_json(m, uid); end if;
    update public.matches set host_my = p_my, host_opp = p_opp, host_final = p_final, host_at = now() where id = p_match returning * into m;
  else
    if m.guest_at is not null and coalesce(m.guest_final, false) then return private.result_json(m, uid); end if;
    update public.matches set guest_my = p_my, guest_opp = p_opp, guest_final = p_final, guest_at = now() where id = p_match returning * into m;
  end if;
  if coalesce(m.host_final, false) and coalesce(m.guest_final, false) then
    if m.host_my = m.guest_opp and m.host_opp = m.guest_my and m.host_my <> m.host_opp then
      perform private.apply_result(m.id, case when m.host_my > m.host_opp then m.host_id else m.guest_id end, 'done');
    else
      update public.matches set status = 'disputed', finished_at = now() where id = m.id;
    end if;
    select * into m from public.matches where id = p_match;
  end if;
  return private.result_json(m, uid);
end $$;

create or replace function public.get_match(p_match uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); m public.matches;
begin
  if uid is null then raise exception 'login necessario'; end if;
  perform private.finalize_stale();
  select * into m from public.matches where id = p_match;
  if not found or uid not in (m.host_id, m.guest_id) then raise exception 'partida nao encontrada'; end if;
  return private.result_json(m, uid);
end $$;

-- ---------- perfil ----------
create or replace function public.set_display_name(p_name text)
returns text language plpgsql security definer set search_path = '' as $$
declare nm text := btrim(coalesce(p_name, ''));
begin
  if (select auth.uid()) is null then raise exception 'login necessario'; end if;
  if char_length(nm) < 3 or char_length(nm) > 20 or nm ~ '[[:cntrl:]]' then raise exception 'o nome precisa ter de 3 a 20 caracteres'; end if;
  update public.profiles set display_name = nm where id = (select auth.uid());
  return nm;
end $$;

-- XP só sobe, e no máximo 5.000 por vez (evita número inventado)
create or replace function public.sync_xp(p_xp int)
returns int language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); cur int;
begin
  if uid is null then raise exception 'login necessario'; end if;
  select xp into cur from public.profiles where id = uid for update;
  update public.profiles set xp = greatest(cur, least(coalesce(p_xp, 0), cur + 5000, 10000000)) where id = uid returning xp into cur;
  return cur;
end $$;

revoke all on function public.queue_tick(), public.queue_leave(), public.report_result(uuid, int, int, boolean), public.get_match(uuid),
  public.set_display_name(text), public.sync_xp(int) from public, anon;
grant execute on function public.queue_tick(), public.queue_leave(), public.report_result(uuid, int, int, boolean), public.get_match(uuid),
  public.set_display_name(text), public.sync_xp(int) to authenticated;
revoke all on function private.handle_new_user(), private.k_factor(int), private.apply_result(uuid, uuid, text), private.finalize_stale(),
  private.match_json(public.matches, uuid), private.result_json(public.matches, uuid) from public, anon, authenticated;
-- Sigla na raquete, raquetes liberadas por jogador, banimento, config global das raquetes e painel de admin

alter table public.profiles
  add column if not exists tag text check (tag is null or tag ~ '^[A-Z0-9]{1,6}$'),
  add column if not exists rackets text[] not null default '{}',
  add column if not exists banned boolean not null default false,
  add column if not exists ban_reason text check (ban_reason is null or char_length(ban_reason) <= 200);

-- raquetes: liga/desliga, liberada para todos, vitórias para liberar
create table if not exists public.racket_config (
  id text primary key check (id ~ '^[a-z0-9_]{2,20}$'),
  enabled boolean not null default true,
  free boolean not null default true,
  unlock_wins int check (unlock_wins is null or unlock_wins between 1 and 1000),
  updated_at timestamptz not null default now()
);
alter table public.racket_config enable row level security;
drop policy if exists "racket_config leitura" on public.racket_config;
create policy "racket_config leitura" on public.racket_config for select to anon, authenticated using (true);
insert into public.racket_config (id, free, unlock_wins) values
  ('classica', true, null), ('vibora', true, null), ('foguete', true, null),
  ('muralha', true, null), ('raiz', true, null), ('dragao', true, null)
on conflict (id) do nothing;

-- histórico do que o admin mudou (só leitura pelo painel)
create table if not exists public.admin_log (
  id bigint generated always as identity primary key,
  admin_id uuid references auth.users(id) on delete set null,
  target_id uuid,
  action text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table public.admin_log enable row level security;

create or replace function private.require_admin() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null or not exists (select 1 from public.profiles where id = uid and is_admin) then
    raise exception 'apenas admin';
  end if;
  return uid;
end $$;

create or replace function private.default_tag(nm text) returns text
language sql immutable set search_path = '' as $$
  select nullif(left(upper(regexp_replace(translate(coalesce(nm, ''),
    'áàâãäéèêëíìîïóòôõöúùûüçñÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑ',
    'aaaaaeeeeiiiiooooouuuucnAAAAAEEEEIIIIOOOOOUUUUCN'), '[^A-Za-z0-9]', '', 'g')), 6), '')
$$;

create or replace function public.my_profile()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', p.id, 'name', p.display_name, 'avatar', p.avatar_url, 'steam', p.steam_id is not null, 'admin', p.is_admin,
    'tag', coalesce(p.tag, private.default_tag(p.display_name), 'PPO'), 'rackets', to_jsonb(p.rackets),
    'banned', p.banned, 'ban_reason', p.ban_reason,
    'rating', r.rating, 'games', r.games, 'wins', r.wins, 'losses', r.losses, 'peak', r.peak,
    'rank', (select count(*) + 1 from public.ratings r2 join public.profiles p2 on p2.id = r2.user_id
             where r2.season = 1 and r2.games > 0 and not p2.banned and r2.rating > r.rating))
  from public.profiles p join public.ratings r on r.user_id = p.id and r.season = 1
  where p.id = (select auth.uid())
$$;

create or replace function public.set_tag(p_tag text)
returns text language plpgsql security definer set search_path = '' as $$
declare t text := upper(btrim(coalesce(p_tag, '')));
begin
  if (select auth.uid()) is null then raise exception 'login necessario'; end if;
  if t !~ '^[A-Z0-9]{1,6}$' then raise exception 'sigla precisa ter de 1 a 6 letras ou numeros'; end if;
  update public.profiles set tag = t where id = (select auth.uid());
  return t;
end $$;

create or replace function public.leaderboard(p_limit integer default 50)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.rating desc, x.games desc), '[]'::jsonb)
  from (
    select p.display_name as name, coalesce(p.tag, private.default_tag(p.display_name)) as tag,
           r.rating, r.wins, r.losses, r.games, (p.id = (select auth.uid())) as me
    from public.ratings r join public.profiles p on p.id = r.user_id
    where r.season = 1 and r.games > 0 and not p.banned
    order by r.rating desc, r.games desc
    limit least(greatest(coalesce(p_limit, 50), 1), 100)
  ) x
$$;

-- fila: jogador banido não entra
create or replace function public.queue_tick()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := (select auth.uid());
  me public.ranked_queue; other public.ranked_queue; m public.matches;
  my_rating int; rm text;
begin
  if uid is null then raise exception 'login necessario'; end if;
  if exists (select 1 from public.profiles where id = uid and banned) then raise exception 'conta suspensa'; end if;
  perform private.finalize_stale();
  select rating into my_rating from public.ratings where user_id = uid and season = 1;
  select * into me from public.ranked_queue where user_id = uid for update;
  if found and me.match_id is not null then
    select * into m from public.matches where id = me.match_id;
    if found and m.status = 'playing' and m.created_at > now() - interval '2 minutes' then
      update public.ranked_queue set last_seen = now() where user_id = uid;
      return private.match_json(m, uid);
    end if;
    delete from public.ranked_queue where user_id = uid;
  end if;
  insert into public.ranked_queue (user_id, rating) values (uid, my_rating)
    on conflict (user_id) do update set last_seen = now(), rating = excluded.rating
    returning * into me;
  select * into other from public.ranked_queue q
   where q.user_id <> uid and q.match_id is null and q.last_seen > now() - interval '8 seconds'
     and abs(q.rating - my_rating) <= least(600, 100 + 10 * extract(epoch from (now() - least(q.joined_at, me.joined_at)))::int)
   order by q.joined_at
   limit 1
   for update skip locked;
  if found then
    rm := (select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1), '') from generate_series(1, 6));
    insert into public.matches (host_id, guest_id, room) values (other.user_id, uid, rm) returning * into m;
    update public.ranked_queue set match_id = m.id, last_seen = now() where user_id in (uid, other.user_id);
    return private.match_json(m, uid);
  end if;
  return jsonb_build_object('status', 'waiting', 'waiting_s', extract(epoch from (now() - me.joined_at))::int);
end $$;

/* ---------- RPCs do painel de admin ---------- */
create or replace function public.admin_list_users(p_q text default '', p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare q text := btrim(coalesce(p_q, ''));
begin
  perform private.require_admin();
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.created_at desc)
    from (
      select p.id, p.display_name as name, coalesce(p.tag, private.default_tag(p.display_name)) as tag,
             p.steam_id, p.is_admin as admin, p.banned, p.ban_reason, to_jsonb(p.rackets) as rackets, p.created_at,
             case when u.email like '%@steam.pingpong.invalid' then null else u.email end as email,
             case when p.steam_id is not null then 'steam' else coalesce(u.raw_app_meta_data->>'provider', 'email') end as provider,
             u.last_sign_in_at as last_login,
             r.rating, r.games, r.wins, r.losses, r.abandons, r.peak
      from public.profiles p
      join auth.users u on u.id = p.id
      left join public.ratings r on r.user_id = p.id and r.season = 1
      where q = '' or p.display_name ilike '%' || q || '%' or coalesce(p.tag, '') ilike '%' || q || '%'
         or coalesce(p.steam_id, '') = q or coalesce(u.email, '') ilike '%' || q || '%' or p.id::text = q
      order by p.created_at desc
      limit least(greatest(coalesce(p_limit, 50), 1), 200)
    ) x), '[]'::jsonb);
end $$;

create or replace function public.admin_update_user(p_id uuid, p_patch jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  aid uuid := private.require_admin();
  nm text; tg text; rk text[]; rt int;
begin
  if not exists (select 1 from public.profiles where id = p_id) then raise exception 'jogador nao encontrado'; end if;
  if p_patch ? 'name' then
    nm := btrim(coalesce(p_patch->>'name', ''));
    if char_length(nm) < 3 or char_length(nm) > 20 or nm ~ '[[:cntrl:]]' then raise exception 'nome precisa ter de 3 a 20 caracteres'; end if;
    update public.profiles set display_name = nm where id = p_id;
  end if;
  if p_patch ? 'tag' then
    tg := upper(btrim(coalesce(p_patch->>'tag', '')));
    if tg !~ '^[A-Z0-9]{1,6}$' then raise exception 'sigla precisa ter de 1 a 6 letras ou numeros'; end if;
    update public.profiles set tag = tg where id = p_id;
  end if;
  if p_patch ? 'rackets' then
    select coalesce(array_agg(distinct v), '{}') into rk
      from jsonb_array_elements_text(coalesce(p_patch->'rackets', '[]'::jsonb)) v
     where v in (select id from public.racket_config);
    update public.profiles set rackets = rk where id = p_id;
  end if;
  if p_patch ? 'admin' then
    if not (p_patch->>'admin')::boolean and p_id = aid then raise exception 'voce nao pode tirar o proprio admin'; end if;
    update public.profiles set is_admin = (p_patch->>'admin')::boolean where id = p_id;
  end if;
  if p_patch ? 'banned' then
    if (p_patch->>'banned')::boolean and p_id = aid then raise exception 'voce nao pode banir a propria conta'; end if;
    update public.profiles set banned = (p_patch->>'banned')::boolean,
      ban_reason = case when (p_patch->>'banned')::boolean then left(nullif(btrim(coalesce(p_patch->>'ban_reason', '')), ''), 200) else null end
     where id = p_id;
    if (p_patch->>'banned')::boolean then delete from public.ranked_queue where user_id = p_id; end if;
  end if;
  if p_patch ? 'rating' then
    rt := (p_patch->>'rating')::int;
    if rt < 100 or rt > 4000 then raise exception 'elo precisa ficar entre 100 e 4000'; end if;
    update public.ratings set rating = rt, peak = greatest(peak, rt), updated_at = now() where user_id = p_id and season = 1;
  end if;
  if coalesce((p_patch->>'reset_stats')::boolean, false) then
    update public.ratings set rating = 1000, games = 0, wins = 0, losses = 0, abandons = 0, peak = 1000, updated_at = now()
     where user_id = p_id and season = 1;
  end if;
  insert into public.admin_log (admin_id, target_id, action, details) values (aid, p_id, 'update_user', p_patch);
  return (select to_jsonb(x) from (
    select p.id, p.display_name as name, coalesce(p.tag, private.default_tag(p.display_name)) as tag, p.is_admin as admin,
           p.banned, p.ban_reason, to_jsonb(p.rackets) as rackets, r.rating, r.games, r.wins, r.losses
    from public.profiles p left join public.ratings r on r.user_id = p.id and r.season = 1 where p.id = p_id) x);
end $$;

create or replace function public.admin_set_racket(p_id text, p_enabled boolean, p_free boolean, p_unlock_wins int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare aid uuid := private.require_admin(); c public.racket_config;
begin
  insert into public.racket_config (id, enabled, free, unlock_wins, updated_at)
  values (p_id, coalesce(p_enabled, true), coalesce(p_free, true), p_unlock_wins, now())
  on conflict (id) do update set enabled = excluded.enabled, free = excluded.free, unlock_wins = excluded.unlock_wins, updated_at = now()
  returning * into c;
  insert into public.admin_log (admin_id, action, details)
  values (aid, 'set_racket', jsonb_build_object('id', p_id, 'enabled', c.enabled, 'free', c.free, 'unlock_wins', c.unlock_wins));
  return to_jsonb(c);
end $$;

-- dá ou tira uma raquete de todo mundo de uma vez
create or replace function public.admin_grant_racket_all(p_racket text, p_grant boolean)
returns int language plpgsql security definer set search_path = '' as $$
declare aid uuid := private.require_admin(); n int;
begin
  if not exists (select 1 from public.racket_config where id = p_racket) then raise exception 'raquete nao existe'; end if;
  if p_grant then
    update public.profiles set rackets = array_append(rackets, p_racket) where not (p_racket = any(rackets));
  else
    update public.profiles set rackets = array_remove(rackets, p_racket) where p_racket = any(rackets);
  end if;
  get diagnostics n = row_count;
  insert into public.admin_log (admin_id, action, details) values (aid, 'grant_racket_all', jsonb_build_object('racket', p_racket, 'grant', p_grant, 'players', n));
  return n;
end $$;

create or replace function public.admin_log_recent(p_limit int default 30)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from (
    select l.created_at, l.action, l.details, pa.display_name as admin, pt.display_name as target
    from public.admin_log l
    left join public.profiles pa on pa.id = l.admin_id
    left join public.profiles pt on pt.id = l.target_id
    order by l.created_at desc limit least(greatest(coalesce(p_limit, 30), 1), 100)) x), '[]'::jsonb);
end $$;

revoke all on function public.admin_list_users(text, int), public.admin_update_user(uuid, jsonb), public.admin_set_racket(text, boolean, boolean, int),
  public.admin_grant_racket_all(text, boolean), public.admin_log_recent(int), public.set_tag(text) from public, anon;
grant execute on function public.admin_list_users(text, int), public.admin_update_user(uuid, jsonb), public.admin_set_racket(text, boolean, boolean, int),
  public.admin_grant_racket_all(text, boolean), public.admin_log_recent(int), public.set_tag(text) to authenticated;
revoke all on function private.require_admin(), private.default_tag(text) from public, anon, authenticated;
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
-- (4) Acesso: as tabelas só são lidas pelas funções do servidor; o jogo lê direto apenas a config das raquetes
revoke all on all tables in schema public from anon, authenticated;
grant select on public.racket_config to anon, authenticated;
revoke all on all functions in schema private from public, anon, authenticated;
-- funções públicas: só quem está logado (o ranking também abre para visitante)
revoke execute on all functions in schema public from public, anon;
grant execute on all functions in schema public to authenticated;
grant execute on function public.leaderboard(int) to anon;
