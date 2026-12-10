-- ============================================================
-- Migration 18 — Notifications d'anniversaire (opt-in)
--
-- Chaque membre peut activer, depuis sa fiche, l'option «
-- m'envoyer les
-- anniversaires du jour ». Tous les matins, un job pg_cron
-- appelle send_birthday_notifications() : si au moins un membre
-- vivant fête son anniversaire, un email (liste des fêtants,
-- avec âge) part vers chaque membre abonné, via la Edge
-- Function « birthday-notify » (même SMTP que login-code).
--
-- Anti-doublon : la table birthday_notifications garantit un
-- envoi maximum d'un email par abonné et par jour, même si le
-- cron est relancé.
--
-- Installation :
-- 1. Activer pg_cron dans Supabase (Database → Extensions,
--    ou la ligne ci-dessous).
-- 2. Exécuter ce fichier dans le SQL Editor.
-- 3. Déployer la fonction : supabase functions deploy birthday-notify
--    (les secrets SMTP_USER, SMTP_PASS, NOTIFY_FROM_EMAIL et
--    EDGE_SHARED_SECRET existent déjà depuis les migrations 12-13).
-- ============================================================

create extension if not exists pg_cron;

-- ------------------------------------------------------------
-- 1. Opt-in porté par le membre (comme le rôle).
-- ------------------------------------------------------------
alter table members
  add column if not exists notify_birthday boolean not null default false;

-- ------------------------------------------------------------
-- 2. Journal anti-doublon : un envoi max par abonné et par jour.
-- ------------------------------------------------------------
create table if not exists birthday_notifications (
  member_id   uuid not null references members (id) on delete cascade,
  notified_on date not null,
  primary key (member_id, notified_on)
);

alter table birthday_notifications enable row level security;
-- aucune policy : lisible uniquement par les fonctions security definer

-- ------------------------------------------------------------
-- 3. RPC : le membre (identifié par son token de session) coche
--    ou désactive l'option. Exigence : une adresse email sur sa fiche.
-- ------------------------------------------------------------
create or replace function set_birthday_notify(
  p_session_token text,
  p_enabled boolean
)
returns void
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_member uuid;
begin
  if p_session_token is null or p_session_token = '' then
    raise exception 'Session invalide';
  end if;

  select s.member_id into v_member
    from auth_sessions s
   where s.token_hash = encode(digest(p_session_token, 'sha256'), 'hex')
     and s.expires_at > now()
     and s.member_id is not null;

  if v_member is null then
    raise exception 'Session invalide';
  end if;

  if p_enabled and not exists (
       select 1 from members
        where id = v_member and coalesce(email, '') <> ''
     ) then
    raise exception 'Renseignez d''abord votre adresse email sur votre fiche';
  end if;

  update members set notify_birthday = p_enabled where id = v_member;
end $$;

-- ------------------------------------------------------------
-- 3 bis. RPC de lecture pour le front : état de l'opt-in du membre
--    porteur du token (affichage du bouton dans la barre d'actions).
--    Session invalide : renvoie NULL (bouton masqué).
-- ------------------------------------------------------------
create or replace function get_birthday_notify(p_session_token text)
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select m.notify_birthday
    from auth_sessions s
    join members m on m.id = s.member_id
   where s.token_hash = encode(digest(p_session_token, 'sha256'), 'hex')
     and s.expires_at > now()
     and s.member_id is not null
   limit 1;
$$;

-- Depuis la migration 16, l'exécution publique doit être accordée
-- explicitement, fonction par fonction (le site appelle Postgres
-- avec la clé publishable : Postgres exécute sous le rôle « anon »,
-- même pour un membre connecté ; la fonction vérifie elle-même le
-- token de session).
grant execute on function
  set_birthday_notify(text, boolean),
  get_birthday_notify(text)
to anon, authenticated;

-- ------------------------------------------------------------
-- 4. Envoi quotidien (appelé par pg_cron) : pg_net → Edge Function.
-- ------------------------------------------------------------
create or replace function send_birthday_notifications()
returns int
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_today    date  := current_date;
  v_today_md text  := to_char(v_today, 'MM-DD');
  v_year     int   := extract(year from v_today)::int;
  v_leap     boolean := (v_year % 4 = 0 and (v_year % 100 <> 0 or v_year % 400 = 0));
  -- URL et clé publique du projet (identiques à la migration 12) :
  v_url  text := 'https://bzpjyaajphhdtmdbugat.supabase.co/functions/v1/birthday-notify';
  v_key  text := 'sb_publishable_hXG9LBkkCzyFVrF6zKYAsg_0vSIOain';
  v_secret text;
  v_birthdays jsonb;
  v_count int := 0;
  r record;
begin
  -- Fêtants du jour : membres vivants dont le jour/mois de
  -- naissance correspond. Les 29 février sont fêtés le 28 des
  -- années non bissextiles.
  select coalesce(jsonb_agg(
           jsonb_build_object(
             'name', m.first_name || ' ' || m.last_name,
             'age',  extract(year from age(v_today, m.birth_date))::int
           ) order by m.first_name), '[]'::jsonb)
    into v_birthdays
    from members m
   where m.death_date is null
     and (   to_char(m.birth_date, 'MM-DD') = v_today_md
          or (to_char(m.birth_date, 'MM-DD') = '02-29'
              and v_today_md = '02-28'
              and not v_leap));

  if v_birthdays = '[]'::jsonb then
    return 0; -- personne aujourd'hui : aucun email
  end if;

  select value into v_secret from app_secrets where key = 'edge_shared_secret';
  if v_secret is null or length(v_secret) = 0 then
    return 0; -- secret non installé : pas d'envoi possible
  end if;

  for r in
    select m.id, m.email
      from members m
     where m.notify_birthday
       and coalesce(m.email, '') <> ''
       and not exists (
             select 1 from birthday_notifications bn
              where bn.member_id = m.id
                and bn.notified_on = v_today
           )
  loop
    -- Réservation idempotente : si le cron est relancé, l'abonné
    -- déjà notifié aujourd'hui n'est pas repris.
    insert into birthday_notifications (member_id, notified_on)
    values (r.id, v_today)
    on conflict do nothing;

    if found then
      begin
        perform net.http_post(
          v_url,
          jsonb_build_object('email', r.email, 'birthdays', v_birthdays, 'date', v_today),
          '{}'::jsonb,
          jsonb_build_object(
            'Content-Type', 'application/json',
            'apikey', v_key,
            'Authorization', 'Bearer ' || v_key,
            'x-webhook-secret', v_secret
          ),
          5000
        );
        v_count := v_count + 1;
      exception when others then
        null; -- la notification ne doit jamais bloquer le cron
      end;
    end if;
  end loop;

  -- Purge du journal au-delà de 30 jours.
  delete from birthday_notifications where notified_on < v_today - 30;

  return v_count;
end $$;

-- ------------------------------------------------------------
-- 5. Planification : tous les jours à 08:00 UTC (09:00 en hiver,
-- 10:00 en été, heure de Paris). Ajustez si besoin, par ex.
-- '0 7 * * *' pour 08:00/09:00 à Paris.
-- ------------------------------------------------------------
select cron.schedule(
  'birthday-notifications',
  '0 8 * * *',
  $$ select send_birthday_notifications(); $$
);
