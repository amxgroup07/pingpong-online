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
