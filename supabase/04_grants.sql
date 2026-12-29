-- (4) Acesso: as tabelas só são lidas pelas funções do servidor; o jogo lê direto apenas a config das raquetes
revoke all on all tables in schema public from anon, authenticated;
grant select on public.racket_config to anon, authenticated;
revoke all on all functions in schema private from public, anon, authenticated;
-- funções públicas: só quem está logado (o ranking também abre para visitante)
revoke execute on all functions in schema public from public, anon;
grant execute on all functions in schema public to authenticated;
grant execute on function public.leaderboard(int) to anon;
