-- 24/12/2026 - Indirizzi mail degli editori, per le mail delle rotture di stock (PDE Analisi).
-- Qui solo la struttura: gli indirizzi non stanno nel repo, che è pubblico.
-- Da lanciare nell'editor SQL di Supabase, anche di giorno: una tabella piccola e una funzione di sola lettura.
-- codice = codice editore Messaggerie senza zeri davanti; più indirizzi separati da "; ". uscita = l'editore esce da PDE.
create table if not exists public.msg_editori_email (
  codice text primary key,
  editore text not null,
  email text,
  cc text,
  uscita date,
  aggiornato_il timestamptz not null default now()
);
alter table public.msg_editori_email enable row level security;
revoke all on public.msg_editori_email from public, anon, authenticated;

-- La uscita vale anche se è segnata solo in Giro Manager (nessuna riga attiva con quel codice in ranking_editori)
create or replace function public.msg_editori_email_leggi(p_codici text[])
returns table(codice text, email text, cc text, uscita date) language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not coalesce(_is_admin_pde(), false) then raise exception 'non autorizzato'; end if;
  return query
    select k.c, e.email, e.cc, coalesce(e.uscita, r.uscita)
    from (select distinct ltrim(trim(x), '0') c from unnest(p_codici) x) k
    left join msg_editori_email e on e.codice = k.c
    left join (select ltrim(trim(q.codice_editore), '0') c, max(q.data_uscita) uscita from ranking_editori q
      group by 1 having not bool_or(q.attivo)) r on r.c = k.c
    where e.codice is not null or r.c is not null;
end $$;
revoke all on function public.msg_editori_email_leggi(text[]) from public, anon;
grant execute on function public.msg_editori_email_leggi(text[]) to authenticated;
