-- 15/12/2026 - Merce in partenza adesso (foglio Avanzamento giornata di PDE Analisi).
-- I DDT datati oggi arrivano nel portale dal giorno dopo: le righe 3-Completo e 4-Pallettizzato ancora in coda
-- (msg_evasioni_coda, riletta ogni ora) sono il dato più vicino a quello che sta uscendo oggi. Copie x prezzo di copertina.
-- Solo una funzione di lettura nuova, con i filtri del pannello (editori e clienti).
create or replace function public.msg_evasioni_in_partenza(p_codici text[] default null, p_clienti text[] default null)
returns table(stato text, righe bigint, clienti bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select c.stato, count(*)::bigint, count(distinct public._msg_impegnato_cli(c.cliente))::bigint, sum(c.copie), round(sum(c.copie * coalesce(c.prezzo, 0)), 2)
    from public.msg_evasioni_coda c
    where c.uscita is null and c.stato ~ '^[34]-'
      and (p_codici is null or c.editore_cod = any(p_codici))
      and (p_clienti is null or public._msg_impegnato_cli(c.cliente) = any(p_clienti))
    group by c.stato order by c.stato;
end $$;
revoke all on function public.msg_evasioni_in_partenza(text[], text[]) from public, anon;
grant execute on function public.msg_evasioni_in_partenza(text[], text[]) to authenticated;
notify pgrst, 'reload schema';
