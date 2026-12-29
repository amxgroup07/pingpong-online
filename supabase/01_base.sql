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
