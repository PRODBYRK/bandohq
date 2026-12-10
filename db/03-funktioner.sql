-- =====================================================================
--  BANDOHQ — funktioner
--  Allt som kräver en kontroll appen inte kan göra själv: inbjudningar,
--  synken, och det cirkelledare, deltagare och kunder får göra.
-- =====================================================================

/* Svenskt nummer → E.164 (+46…). null om det inte ser ut som ett mobilnummer. */
create or replace function bs_phone(p text) returns text
language sql immutable as $$
  select case
    when n ~ '^\+[1-9][0-9]{7,14}$' then n
    when n ~ '^00[1-9][0-9]{7,14}$' then '+' || substr(n, 3)
    when n ~ '^0[1-9][0-9]{6,11}$'  then '+46' || substr(n, 2)
    when n ~ '^46[1-9][0-9]{6,11}$' then '+' || n
    else null end
  from (select regexp_replace(coalesce(p,''), '[\s\-().]', '', 'g') as n) x
$$;
/* v9: SMS är borta — notiserna går som push och mejl. De gamla funktionerna tas bort. */
drop function if exists bs_sms(text,text,text,text,text,interval);
drop function if exists bs_sms_digest(text,text,text,text,interval);
drop function if exists bs_gsm(text);

/* Köa en notis. Mejladressen tas från kontot om den inte anges; utan både mejl
   och push hoppas den över. Samma dedupe_key köas bara en gång. Påminnelser,
   timmar och agenda håller tysta timmar 21–08 (svensk tid) — de går som push. */
create or replace function bs_notify(p_member text, p_email text, p_subject text, p_body text, p_kind text,
                                     p_key text, p_delay interval default '0', p_link text default null) returns void
language plpgsql security definer set search_path = public as $$
declare em text; t timestamptz := now() + p_delay; loc timestamp;
begin
  em := lower(nullif(trim(coalesce(p_email, (select email from members where id = p_member and active), '')), ''));
  if em is not null and em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then em := null; end if;
  if em is null and not exists (select 1 from push_subs where member_id = p_member and fails < 5) then return; end if;
  if p_kind in ('reminder','hours','agenda') then
    loc := t at time zone 'Europe/Stockholm';
    if extract(hour from loc) >= 21 then
      t := (date_trunc('day', loc) + interval '1 day 8 hours') at time zone 'Europe/Stockholm';
    elsif extract(hour from loc) < 8 then
      t := (date_trunc('day', loc) + interval '8 hours') at time zone 'Europe/Stockholm';
    end if;
  end if;
  insert into outbox(member_id, email, subject, body, kind, dedupe_key, send_after, link)
  values (p_member, em, p_subject, p_body, p_kind, p_key, t, p_link)
  on conflict (dedupe_key) do nothing;
end $$;

/* Samlad notis: inom samma nyckel räknas n upp och texten skrivs om, i stället för
   en notis per ändring. p_fmt har %s där antalet ska stå. */
create or replace function bs_notify_digest(p_member text, p_subject text, p_fmt text, p_kind text, p_key text, p_delay interval)
returns void language plpgsql security definer set search_path = public as $$
begin
  update outbox set n = n + 1, body = format(p_fmt, n + 1)
   where dedupe_key = p_key and sent_at is null and claimed_at is null;
  if not found then perform bs_notify(p_member, null, p_subject, format(p_fmt, 1), p_kind, p_key, p_delay); end if;
end $$;

/* Samlad lista: varje händelse blir en rad i samma mejl (t.ex. tolv bokade pass på
   en gång blir ett mejl, inte tolv). p_many har %s där antalet ska stå. */
create or replace function bs_notify_append(p_member text, p_email text, p_subject text, p_many text, p_head text,
                                            p_line text, p_kind text, p_key text, p_delay interval) returns void
language plpgsql security definer set search_path = public as $$
begin
  update outbox set n = n + 1, body = body || E'\n' || p_line, subject = format(p_many, n + 1)
   where dedupe_key = p_key and sent_at is null and claimed_at is null;
  if not found then
    perform bs_notify(p_member, p_email, p_subject, p_head || E'\n\n' || p_line, p_kind, p_key, p_delay);
  end if;
end $$;

/* Rollen i klartext — för mejlen. */
create or replace function bs_role_sv(r text) returns text
language sql immutable as $$
  select case r when 'manager' then 'manager' when 'admin' then 'admin' when 'producer' then 'producent'
    when 'leader' then 'cirkelledare' when 'participant' then 'deltagare' when 'customer' then 'kund'
    when 'camera' then 'kamerateam' when 'staff' then 'medarbetare'
    when 'foundation' then 'medarbetare i Bando Foundation' else coalesce(r,'') end
$$;

/* "tor 9 okt" — samma form som appen. */
create or replace function bs_day(d date) returns text
language sql immutable as $$
  select (array['sön','mån','tis','ons','tor','fre','lör'])[extract(dow from d)::int + 1] || ' ' ||
         extract(day from d)::int || ' ' ||
         (array['jan','feb','mar','apr','maj','jun','jul','aug','sep','okt','nov','dec'])[extract(month from d)::int]
$$;

create or replace function bs_uid(prefix text) returns text
language sql volatile as $$
  select prefix || substr(md5(random()::text || clock_timestamp()::text), 1, 12)
$$;

/* Krockar passet med något som redan tar plats i studion? Förfrågningar och
   avböjda pass tar ingen plats — samma regel som booked() i appen. */
/* Bandos egna rum: A, B och C (Studio C nere, 2026-12). Samma lista som ROOMS i appen. */
create or replace function bs_rooms() returns text[]
language sql immutable as $$ select array['A','B','C'] $$;
create or replace function bs_is_room(p text) returns boolean
language sql immutable as $$ select coalesce(p = any(bs_rooms()), false) $$;

/* Studio C:s namn i inställningarna, om det inte redan finns (ett namn som admin satt rörs inte).
   up höjs så att appar som redan har inställningen hämtar den nya. */
update records set data = data || jsonb_build_object('C', 'STUDIO C (NERE)'),
       up = greatest(up + 1, (extract(epoch from now()) * 1000)::bigint)
 where kind = 'setting' and id = 'studios' and not (data ? 'C');

/* Krock i ett av Bandos rum (A, B eller C). En övrig studio (X, någon annans rum) eller ett möte
   utan studio krockar aldrig. */
create or replace function bs_clash(p_studio text, p_span tsrange, p_ignore text) returns boolean
language sql stable security definer set search_path = public as $$
  select bs_is_room(p_studio) and exists (
    select 1 from records r
     where r.kind = 'booking' and not r.del
       and coalesce(r.data->>'status','') not in ('request','declined')
       and r.data->>'studio' = p_studio
       and r.id <> coalesce(p_ignore,'')
       and bs_span(r.data) && p_span)
$$;

/* Kunder, deltagare och nya kunder bokar alltid tre timmar (valfri start). */
create or replace function bs_three_hours(d jsonb) returns boolean
language sql immutable as $$ select upper(bs_span(d)) - lower(bs_span(d)) = interval '3 hours' $$;
/* Kunder väljer start och slut fritt (2026-11): mellan en och tolv timmar. */
create or replace function bs_free_len(d jsonb) returns boolean
language sql immutable as $$ select upper(bs_span(d)) - lower(bs_span(d)) between interval '1 hour' and interval '12 hours' $$;
/* Minst en studio är ledig hela tiden — kunder och deltagare väljer ingen studio själva. */
create or replace function bs_any_free(p_span tsrange, p_ignore text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from unnest(bs_rooms()) s where not bs_clash(s, p_span, p_ignore))
$$;
/* När passet börjar, som riktig tidpunkt (datum och tid är svensk tid). */
create or replace function bs_starts(d jsonb) returns timestamptz
language sql stable as $$ select lower(bs_span(d)) at time zone 'Europe/Stockholm' $$;

create or replace function bs_put_booking(d jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t bigint := now_ms();
begin
  d := d || jsonb_build_object('up', t, 'del', coalesce((d->>'del')::boolean, false));
  insert into records(kind,id,data,up,del) values ('booking', d->>'id', d, t, (d->>'del')::boolean)
  on conflict (kind,id) do update set data = excluded.data, up = excluded.up, del = excluded.del;
  return d;
end $$;

-- =====================================================================
--  SYNK FÖR CREWET
-- =====================================================================
/* Skickar poster; varje post skrivs bara om den är nyare än den som finns.
   Kör som anroparen (security invoker) — RLS gäller, och poster man inte
   får skriva (t.ex. någon annans mål) hoppas över i stället för att fälla
   hela omgången. */
/* Får jag skriva över posten som redan ligger där (om någon)? Läser förbi RLS — annars
   skulle en post man inte får se ge ett fel som stoppar hela synkomgången. */
create or replace function bs_existing_writable(p_kind text, p_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select coalesce(bs_can_write(kind, id, data), false) from records where kind = p_kind and id = p_id), true)
$$;
create or replace function push_records(rows jsonb) returns int
language plpgsql security invoker set search_path = public as $$
declare n int;
begin
  /* Poster man inte får skriva hoppas över tyst — resten av omgången går igenom. */
  insert into records (kind, id, data, up, del)
  select x->>'kind', x->>'id', x->'data', (x->>'up')::bigint, coalesce((x->>'del')::boolean, false)
    from jsonb_array_elements(rows) x
   where bs_can_write(x->>'kind', x->>'id', x->'data')
     and bs_existing_writable(x->>'kind', x->>'id')
  on conflict (kind, id) do update
     set data = excluded.data, up = excluded.up, del = excluded.del
   where records.up < excluded.up;
  get diagnostics n = row_count;
  return n;
end $$;

-- =====================================================================
--  INBJUDNINGAR
-- =====================================================================
drop function if exists create_invite(bs_role, text, int, int);
drop function if exists create_invite(bs_role, text, int, int, text, text, text, text);
/* Admin och manager bjuder in. Med p_email skickas länken som mejl. Med p_member
   gäller inbjudan en person som redan finns i appen men inte har loggat in —
   inloggningen kopplas då till den raden (redeem_invite), och rollen sätts från
   inbjudan. En ny inbjudan till samma person stänger den förra. */
create or replace function create_invite(p_role bs_role, p_circle text, p_days int, p_max int,
  p_team text default null, p_name text default null, p_email text default null, p_url text default null,
  p_member text default null)
returns text language plpgsql security definer set search_path = public as $$
declare tok text; nm text := nullif(trim(coalesce(p_name,'')),''); em text := lower(nullif(trim(coalesce(p_email,'')),''));
        m members; days int := greatest(1, coalesce(p_days,14)); circ text; leads text;
begin
  /* Admin bjuder in alla roller. Producenter (crewet) bjuder in kunder och cirkeldeltagare
     de lagt till — kamerateamet bjuder inte in någon. */
  if not bs_is_admin() and not (bs_is_crew() and p_role::text in ('customer','participant') and p_member is not null) then
    raise exception 'Bara admin och manager kan bjuda in';
  end if;
  if p_role::text = 'manager' and not bs_is_manager() then raise exception 'Bara managern kan bjuda in en manager'; end if;
  if p_role::text in ('leader','participant') and p_circle is null then
    raise exception 'Välj vilken cirkel inbjudan gäller';
  end if;
  if em is not null and em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-postadressen ser fel ut'; end if;
  if p_member is not null then
    select * into m from members where id = p_member for update;
    if m.id is null then raise exception 'Personen finns inte'; end if;
    if m.user_id is not null then raise exception '% har redan ett konto', m.name; end if;
    if m.role::text = 'manager' and not bs_is_manager() then raise exception 'Bara managern kan bjuda in en manager'; end if;
    if not bs_is_admin() and m.role::text not in ('customer','participant') then
      raise exception 'Du kan bara bjuda in kunder och cirkeldeltagare';
    end if;
    em := coalesce(em, lower(nullif(trim(coalesce(m.email,'')),'')));
    if em is null then raise exception 'Fyll i en e-postadress till %', m.name; end if;
    if exists (select 1 from members where lower(email) = em and id <> m.id and user_id is not null) then
      raise exception 'Den e-postadressen används redan av ett annat konto';
    end if;
    nm := m.name;
    perform set_config('bs.link', '1', true);          /* e-posten sätts även när en producent bjuder in */
    update members set email = em, up = now_ms() where id = m.id;
    perform set_config('bs.link', '', true);
    update invites set closed = true where member_id = m.id and not closed;
  end if;
  tok := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 4) || '-' ||
               substr(md5(clock_timestamp()::text || random()::text), 1, 6));
  insert into invites(token, role, circle_id, created_by, expires_at, max_uses, team, name, email, member_id)
  values (tok, p_role, p_circle, bs_my_id(), now() + make_interval(days => days),
          case when nm is not null or p_member is not null then 1 else p_max end,
          coalesce(nullif(trim(coalesce(p_team,'')),''), m.team), nm, em, p_member);
  if em is not null and p_url is not null then
    select data->>'n' into circ from records where kind = 'circle' and id = p_circle;
    /* leder personen cirklar (t.ex. producent och cirkelledare) står det i mejlet */
    select string_agg(data->>'n', ', ' order by data->>'n') into leads from records
     where kind = 'circle' and not del and p_member is not null and data->>'leader' = nm;
    if p_role::text = 'customer' then
      /* kunder skapar kontot på Access-sidan (personnummer, inriktning, godkännande) */
      perform bs_notify(p_member, em, 'Du är inbjuden till Bando HQ Access',
        'Hej' || coalesce(' ' || split_part(nm,' ',1), '') || '!' || E'\n\n'
        || 'Du är inbjuden till Bando HQ Access — boka sessions, se dina priser och förmåner, och bli deltagare i Bandos studiocirklar.'
        || E'\n\n' || 'Tryck på knappen och skapa ditt konto. Länken gäller i ' || days || ' dagar och bara för dig.',
        'invite-access', 'invite:' || tok, '0', bs_access_link(p_url, tok));
      return tok;
    end if;
    perform bs_notify(p_member, em, 'Du är inbjuden till BANDOHQ',
      'Hej' || coalesce(' ' || split_part(nm,' ',1), '') || '!' || E'\n\n'
      || 'Du är inbjuden till BANDOHQ som '
      || case when p_role::text = 'leader' then 'cirkelledare för ' || coalesce(leads, circ, 'en cirkel')
              else bs_role_sv(p_role::text) || coalesce(' och cirkelledare för ' || leads, '') || coalesce(' i ' || circ, '') end || '. '
      || 'Tryck på knappen, välj användarnamn och lösenord och skriv in koden du får på mejlen — sedan är du inne.'
      || E'\n\n' || 'Länken gäller i ' || days || ' dagar och bara för dig.',
      'invite', 'invite:' || tok, '0', p_url || '#join=' || tok);
  end if;
  return tok;
end $$;

/* Vad en länk gäller — visas på inbjudningssidan innan man skapar konto. */
create or replace function invite_info(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare inv invites; cname text;
begin
  select * into inv from invites where token = upper(trim(p_token));
  if inv.token is null then return jsonb_build_object('ok', false, 'why', 'Länken finns inte'); end if;
  select data->>'n' into cname from records where kind = 'circle' and id = inv.circle_id;
  return jsonb_build_object(
    'ok', not inv.closed and inv.expires_at > now() and (inv.max_uses is null or inv.uses < inv.max_uses),
    'why', case when inv.closed then 'Länken är stängd'
                when inv.expires_at <= now() then 'Länken har gått ut'
                when inv.max_uses is not null and inv.uses >= inv.max_uses then 'Länken är redan använd'
                else '' end,
    'role', inv.role, 'circle', cname, 'team', inv.team, 'name', inv.name, 'email', inv.email,
    'phone', inv.phone, 'interests', to_jsonb(coalesce(inv.interests, '{}')),
    'by', (select name from members where id = inv.created_by),
    'member', inv.member_id is not null,
    /* cirklarna en befintlig person leder — "producent och cirkelledare för …" */
    'leads', case when inv.member_id is null then '[]'::jsonb else coalesce((select jsonb_agg(data->>'n' order by data->>'n')
               from records where kind = 'circle' and not del and data->>'leader' = inv.name), '[]'::jsonb) end);
end $$;

/* Är användarnamnet ledigt? Visas medan man fyller i formuläret, så att man inte
   kör fast efter kodsteget. Användarnamn är inte hemliga — mejladresserna är det. */
create or replace function username_free(p_username text) returns boolean
language sql stable security definer set search_path = public as $$
  select lower(trim(coalesce(p_username,''))) ~ '^[a-z0-9._-]{2,24}$'
     and not exists (select 1 from members where lower(username) = lower(trim(p_username)))
$$;

/* Löser in en länk för den som just skapat sitt konto. Rollen och
   cirkelkopplingen kommer härifrån — aldrig från klienten. Gäller inbjudan en
   person som redan finns kopplas inloggningen till den raden (namnet, passen och
   färgen följer med); annars skapas ett nytt konto. */
drop function if exists redeem_invite(text, text, text);
create or replace function redeem_invite(p_token text, p_name text default null, p_username text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare inv invites; mid text; em text; nm text := trim(coalesce(p_name,'')); un text := lower(trim(coalesce(p_username,'')));
        m members;
begin
  if auth.uid() is null then raise exception 'Skapa kontot först'; end if;
  if exists (select 1 from members where user_id = auth.uid()) then
    raise exception 'Du har redan ett konto';
  end if;
  select * into inv from invites where token = upper(trim(p_token)) for update;
  if inv.token is null                                      then raise exception 'Länken finns inte'; end if;
  if inv.closed                                             then raise exception 'Länken är stängd'; end if;
  if inv.expires_at <= now()                                then raise exception 'Länken har gått ut'; end if;
  if inv.max_uses is not null and inv.uses >= inv.max_uses  then raise exception 'Länken är redan använd'; end if;
  if un !~ '^[a-z0-9._-]{2,24}$' then
    raise exception 'Välj ett användarnamn: 2–24 tecken, a–z, 0–9, punkt, bindestreck eller understreck';
  end if;
  if exists (select 1 from members where lower(username) = un) then raise exception 'Användarnamnet är upptaget'; end if;
  select email into em from auth.users where id = auth.uid();

  if inv.member_id is not null then
    select * into m from members where id = inv.member_id for update;
    if m.id is null then raise exception 'Kontot finns inte längre — be om en ny länk'; end if;
    if m.user_id is not null then raise exception 'Kontot har redan en inloggning'; end if;
    perform set_config('bs.link', '1', true);
    update members set user_id = auth.uid(), email = em, role = inv.role, username = un,
           team = coalesce(inv.team, team), up = now_ms()
     where id = m.id;
    perform set_config('bs.link', '', true);
    mid := m.id; nm := m.name;
  else
    if length(nm) < 2 then raise exception 'Fyll i ditt namn'; end if;
    if exists (select 1 from members where lower(name) = lower(nm)) then
      raise exception 'Namnet finns redan — lägg till efternamnet';
    end if;
    mid := bs_uid('m_');
    insert into members (id, user_id, role, name, email, username, team, up)
    values (mid, auth.uid(), inv.role, nm, em, un, inv.team, now_ms());
  end if;

  /* En godkänd ny kund: bokningen från förfrågan blir kundens egen. */
  if inv.lead_id is not null then
    update records set data = data || jsonb_build_object('who', nm, 'reqBy', mid, 'up', now_ms()), up = now_ms()
     where kind = 'booking' and data->>'leadId' = inv.lead_id;
  end if;

  if inv.circle_id is not null and inv.role = 'participant' then
    update records
       set data = jsonb_set(data, '{members}', coalesce(data->'members','[]'::jsonb) || to_jsonb(mid))
                  || jsonb_build_object('up', now_ms()),
           up = now_ms()
     where kind = 'circle' and id = inv.circle_id and not (coalesce(data->'members','[]'::jsonb) ? mid);
  elsif inv.circle_id is not null and inv.role = 'leader' then
    update records
       set data = data || jsonb_build_object('leader', nm, 'up', now_ms()), up = now_ms()
     where kind = 'circle' and id = inv.circle_id;
  end if;

  update invites set uses = uses + 1 where token = inv.token;
  return jsonb_build_object('id', mid, 'role', inv.role, 'name', nm, 'username', un);
end $$;

/* För edge-funktionen auth-login (bara service_role): användarnamn → e-post, och
   hur många fel det varit senaste kvarten. */
create or replace function bs_login_lookup(p_username text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'email', (select u.email from members m join auth.users u on u.id = m.user_id
               where lower(m.username) = lower(trim(coalesce(p_username,''))) and m.active limit 1),
    'fails', (select count(*) from login_fails
               where username = lower(trim(coalesce(p_username,''))) and at > now() - interval '15 minutes'))
$$;
create or replace function bs_login_fail(p_username text) returns void
language sql security definer set search_path = public as $$
  delete from login_fails where at < now() - interval '1 day';
  insert into login_fails(username) values (lower(trim(coalesce(p_username,''))));
$$;

-- =====================================================================
--  CIRKLARNA — regler, timbank och krockar
--  Siffrorna ligger i inställningen setting/circles, som admin ändrar i appen
--  (Cirklar → Regler). Saknas ett värde gäller standardvärdet här.
-- =====================================================================
create or replace function bs_ccfg(p_key text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select data->p_key from records where kind = 'setting' and id = 'circles' and not del and data ? p_key),
    /* cirkelmodellen 2026-11: fem personer per grupp (ledaren + groupSize deltagare), högst
       leaderMaxGroups grupper per ledare, rumsbokningen = studietid + roomBufferMin (paus, ställtid),
       rapporteringsfrist reportDays. Timmarna (480) följer Polki på SV — 0 = HQ räknar dem inte. */
    jsonb_build_object('groupSize', 4, 'attendTarget', 3, 'startSessions', 3, 'sessionHours', 3,
      'leaderYearMax', 0, 'leaderMaxFrom', 2027, 'participantMax', 0, 'leaderMaxGroups', 5, 'roomBufferMin', 0,
      'reportDays', 14, 'svUrl', '',
      'warn', jsonb_build_array(400, 440, 470))->p_key)
$$;
/* 474 → "474", 2.5 → "2,5" */
create or replace function bs_fmt_h(n numeric) returns text
language sql immutable as $$ select replace(regexp_replace(to_char(n, 'FM99990.9'), '\.0?$', ''), '.', ',') $$;
/* Passets längd i timmar. */
create or replace function bs_len_h(d jsonb) returns numeric
language sql immutable as $$ select (extract(epoch from upper(bs_span(d)) - lower(bs_span(d))) / 3600)::numeric $$;

/* Ledarens timmar ett kalenderår: genomförda pass med sina registrerade timmar,
   bokade pass med passets längd. Förfrågningar och avböjda räknas inte. */
create or replace function bs_leader_hours(p_leader text, p_year int, p_ignore text default null)
returns table(done numeric, planned numeric)
language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when data->>'status' = 'done' then coalesce((data->>'hours')::numeric, 0) end), 0),
         coalesce(sum(case when coalesce(data->>'status','') = '' then bs_len_h(data) end), 0)
    from records
   where kind = 'booking' and not del and coalesce(data->>'circleId','') <> ''
     and data->>'leaderId' = p_leader and id <> coalesce(p_ignore, '')
     and coalesce(data->>'status','') in ('', 'done')
     and left(data->>'date', 4) = p_year::text
$$;

/* Krockar ett cirkelpass för ledaren eller någon av deltagarna? Svarar med en
   förklaring, eller null. (Studion kollas för sig med bs_clash.) */
create or replace function bs_circle_conflict(d jsonb, p_ignore text) returns text
language plpgsql stable security definer set search_path = public as $$
declare sp tsrange := bs_span(d); lid text := nullif(d->>'leaderId',''); lname text; mem jsonb; out text[] := '{}'; hit record;
begin
  select coalesce(data->'members','[]'::jsonb), nullif(data->>'leader','') into mem, lname
    from records where kind = 'circle' and id = d->>'circleId';
  /* Alla överlapp, inte bara det första: ledaren (ett annat cirkelpass hen leder, eller ett
     studiopass där hen bokat eller är med), en deltagare som leder en annan grupp, en deltagare
     i en annan grupps pass, och en deltagares eget studiopass. */
  for hit in
    select 1 o, coalesce(lname, 'Ledaren') || ' har redan ' || coalesce(nullif(r.data->>'title',''), 'ett pass') || ' ' || (r.data->>'start') || '–' || (r.data->>'end') msg, bs_starts(r.data) t
      from records r
     where r.kind = 'booking' and not r.del and r.id <> coalesce(p_ignore,'')
       and coalesce(r.data->>'status','') not in ('request','declined') and bs_span(r.data) && sp
       and ((lid is not null and r.data->>'leaderId' = lid)
         or (lname is not null and coalesce(r.data->>'circleId','') = ''
             and (r.data->>'who' = lname or coalesce(r.data->'with','[]'::jsonb) ? lname)))
    union all
    select 2, m.name || ' leder ' || coalesce(nullif(r.data->>'title',''), 'en annan grupp') || ' ' || (r.data->>'start') || '–' || (r.data->>'end'), bs_starts(r.data)
      from records r join members m on m.id = r.data->>'leaderId'
     where r.kind = 'booking' and not r.del and r.id <> coalesce(p_ignore,'')
       and coalesce(r.data->>'status','') not in ('request','declined') and bs_span(r.data) && sp and mem ? m.id
    union all
    select 3, m.name || ' är med i ' || coalesce(nullif(r.data->>'title',''), 'en annan cirkel') || ' ' || (r.data->>'start') || '–' || (r.data->>'end'), bs_starts(r.data)
      from records r
      join records c on c.kind = 'circle' and c.id = r.data->>'circleId' and not c.del
      cross join lateral jsonb_array_elements_text(coalesce(c.data->'members','[]'::jsonb)) x(mid)
      join members m on m.id = x.mid
     where r.kind = 'booking' and not r.del and r.id <> coalesce(p_ignore,'')
       and r.data->>'circleId' <> coalesce(d->>'circleId','')
       and coalesce(r.data->>'status','') not in ('request','declined') and bs_span(r.data) && sp and mem ? x.mid
    union all
    select 4, m.name || ' har ' || coalesce(nullif(r.data->>'title',''), 'ett studiopass') || ' ' || (r.data->>'start') || '–' || (r.data->>'end'), bs_starts(r.data)
      from records r join members m on mem ? m.id and lower(m.name) = lower(r.data->>'who')
     where r.kind = 'booking' and not r.del and r.id <> coalesce(p_ignore,'') and coalesce(r.data->>'circleId','') = ''
       and coalesce(r.data->>'status','') not in ('request','declined') and bs_span(r.data) && sp
    order by 1, 3
  loop
    if not hit.msg = any(out) then out := out || hit.msg; end if;
  end loop;
  return nullif(array_to_string(out, '; '), '');
end $$;

/* Allt som måste stämma innan ett cirkelpass bokas eller flyttas: passlängden, krockar
   och ledarens timbank (från leaderMaxFrom, t.ex. 2027). p_extra = timmar som planeras
   i samma omgång (återkommande pass). Kastar ett fel med förklaringen. */
/* En träff bokar rummet studietiden plus paus och riggning (roomBufferMin). */
create or replace function bs_meet_h() returns numeric
language sql stable security definer set search_path = public as $$
  select (bs_ccfg('sessionHours'))::text::numeric + coalesce((bs_ccfg('roomBufferMin'))::text::numeric, 0) / 60
$$;
create or replace function bs_check_circle_session(d jsonb, p_ignore text, p_extra numeric default 0) returns void
language plpgsql security definer set search_path = public as $$
declare hrs numeric := bs_len_h(d);
        want numeric := bs_meet_h();
        yr int := left(d->>'date', 4)::int; mx numeric := (bs_ccfg('leaderYearMax'))::text::numeric;
        y0 int := (bs_ccfg('leaderMaxFrom'))::text::int; u record; msg text;
begin
  if want > 0 and hrs is distinct from want then raise exception 'En cirkelträff bokas % timmar (studietid och paus)', bs_fmt_h(want); end if;
  msg := bs_circle_conflict(d, p_ignore);
  if msg is not null then raise exception 'Krock: %', msg; end if;
  if nullif(d->>'leaderId','') is not null and mx > 0 and yr >= y0 then
    select * into u from bs_leader_hours(d->>'leaderId', yr, p_ignore);
    if u.done + u.planned + coalesce(p_extra,0) + hrs > mx then
      raise exception '% har % av % timmar % — passet skulle gå över gränsen',
        coalesce((select name from members where id = d->>'leaderId'), 'Ledaren'),
        bs_fmt_h(u.done + u.planned + coalesce(p_extra,0)), bs_fmt_h(mx), yr;
    end if;
  end if;
end $$;

/* Cirkelpass får ledarens id — stabil nyckel för timbanken (namnet kan bytas). */
create or replace function bs_circle_booking_fill() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.data->>'circleId','') <> '' and coalesce(new.data->>'leaderId','') = '' then
    new.data := new.data || jsonb_build_object('leaderId',
      (select m.id from records c join members m on lower(m.name) = lower(c.data->>'leader')
        where c.kind = 'circle' and c.id = new.data->>'circleId' and coalesce(c.data->>'leader','') <> '' limit 1));
  end if;
  return new;
end $$;
drop trigger if exists records_circle_fill on records;
create trigger records_circle_fill before insert or update on records
  for each row when (new.kind = 'booking') execute function bs_circle_booking_fill();

/* Cirkeln ändras: medlemshistoriken skrivs (vem kom med, vem lämnade), och byts
   ledaren följer kommande pass med till den nya. */
create or replace function bs_circle_changed() returns trigger
language plpgsql security definer set search_path = public as $$
declare oldm jsonb := case when tg_op = 'UPDATE' and not old.del then coalesce(old.data->'members','[]'::jsonb) else '[]'::jsonb end;
        newm jsonb := case when new.del then '[]'::jsonb else coalesce(new.data->'members','[]'::jsonb) end;
        x text; lid text; t bigint := now_ms();
begin
  for x in select jsonb_array_elements_text(newm) except select jsonb_array_elements_text(oldm) loop
    insert into circle_membership(circle_id, member_id) values (new.id, x);
  end loop;
  for x in select jsonb_array_elements_text(oldm) except select jsonb_array_elements_text(newm) loop
    update circle_membership set left_at = now() where circle_id = new.id and member_id = x and left_at is null;
  end loop;
  if tg_op = 'UPDATE' and coalesce(old.data->>'leader','') is distinct from coalesce(new.data->>'leader','') then
    lid := (select id from members where lower(name) = lower(new.data->>'leader') limit 1);
    update records set data = data || jsonb_build_object('leaderId', lid, 'who', coalesce(new.data->>'leader',''), 'up', t), up = t
     where kind = 'booking' and not del and data->>'circleId' = new.id
       and coalesce(data->>'status','') in ('', 'request') and data->>'date' >= to_char(current_date, 'YYYY-MM-DD');
  end if;
  return new;
end $$;
drop trigger if exists records_circle_changed on records;
create trigger records_circle_changed after insert or update on records
  for each row when (new.kind = 'circle') execute function bs_circle_changed();

/* En gång: befintliga cirkelpass får ledar-id, och nuvarande medlemmar en startrad i historiken. */
do $$ begin
  update records set data = data where kind = 'booking' and coalesce(data->>'circleId','') <> '' and coalesce(data->>'leaderId','') = '';
  insert into circle_membership(circle_id, member_id)
  select c.id, x from records c cross join lateral jsonb_array_elements_text(coalesce(c.data->'members','[]'::jsonb)) x
   where c.kind = 'circle' and not c.del
     and not exists (select 1 from circle_membership cm where cm.circle_id = c.id and cm.member_id = x);
end $$;

-- =====================================================================
--  CIRKLARNA — kontroll, låsning, historik och rapportering
--  Planerat ('') och Genomfört ('done') står på passet; Kontrollerat och Rapporterat i
--  session_reports, som bara admin skriver i (via funktionerna nedan).
-- =====================================================================
/* Ett kontrollerat eller rapporterat pass är låst. Ingen ändring går igenom — inte ens via
   synken (den hoppas tyst över) — förrän admin låser upp det med unlock_session. */
create or replace function bs_guard_reported() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if current_setting('bs.unlock', true) = '1' then return new; end if;
  if new.data is not distinct from old.data and new.del = old.del then return new; end if;
  if exists (select 1 from session_reports where booking_id = old.id) then return null; end if;
  return new;
end $$;
drop trigger if exists records_guard_reported on records;
create trigger records_guard_reported before update on records
  for each row when (old.kind = 'booking') execute function bs_guard_reported();

/* Historik: varje ändring av ett cirkelpass eller en cirkel — före, efter, vem och när. */
create or replace function bs_history() returns trigger
language plpgsql security definer set search_path = public as $$
declare circ boolean;
begin
  circ := new.kind = 'circle' or (new.kind = 'booking' and (coalesce(new.data->>'circleId','') <> ''
          or (tg_op = 'UPDATE' and coalesce(old.data->>'circleId','') <> '')));
  if not circ then return new; end if;
  if tg_op = 'UPDATE' and new.data is not distinct from old.data and new.del = old.del then return new; end if;
  insert into record_history(kind, rec_id, op, before, after, by_id)
  values (new.kind, new.id,
          case when tg_op = 'INSERT' then 'skapad' when new.del and not old.del then 'borttagen' else 'ändrad' end,
          case when tg_op = 'UPDATE' then old.data end, new.data, bs_my_id());
  return new;
end $$;
drop trigger if exists records_history on records;
create trigger records_history after insert or update on records for each row execute function bs_history();

/* Ett pass är låst om det står i session_reports. */
create or replace function bs_locked(p_booking text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from session_reports where booking_id = p_booking)
$$;

/* Admin godkänner genomförda pass. Bara pass utan fel går igenom — de andra kommer
   tillbaka med anledningen. (Appens veckovy visar samma regler, och fler varningar.) */
create or replace function check_sessions(p_ids jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare bid text; d jsonb; c jsonb; why text; k text; good jsonb := '[]'; bad jsonb := '[]';
        want numeric := (bs_ccfg('sessionHours'))::text::numeric;
begin
  if not bs_circle_admin() then raise exception 'Bara admin och Gio kontrollerar pass'; end if;
  for bid in select jsonb_array_elements_text(coalesce(p_ids,'[]'::jsonb)) loop
    select data into d from records where kind = 'booking' and id = bid and not del;
    why := null;
    if d is null or coalesce(d->>'circleId','') = '' then why := 'Passet finns inte';
    elsif bs_locked(bid) then why := 'Redan kontrollerat';
    elsif coalesce(d->>'status','') <> 'done' then why := 'Närvaron är inte registrerad';
    elsif bs_starts(d) > now() then why := 'Passet har inte varit än';
    elsif coalesce((d->>'hours')::numeric, 0) <> want then
      why := 'Timmarna stämmer inte (' || bs_fmt_h(coalesce((d->>'hours')::numeric, 0)) || ' i stället för ' || bs_fmt_h(want) || ')';
    elsif jsonb_array_length(coalesce(d->'present','[]'::jsonb)) = 0 then why := 'Ingen närvarande registrerad';
    else
      select data into c from records where kind = 'circle' and id = d->>'circleId';
      if exists (select 1 from jsonb_array_elements_text(d->'present') p(x)
                  where not (coalesce(c->'members','[]'::jsonb) ? p.x)
                    and not exists (select 1 from circle_membership m where m.circle_id = d->>'circleId' and m.member_id = p.x)) then
        why := 'Någon av de närvarande är inte med i gruppen';
      else
        k := bs_circle_conflict(d, bid);
        if k is not null then why := 'Krock: ' || k; end if;
      end if;
    end if;
    if why is null then
      insert into session_reports(booking_id, status, checked_by, checked_at) values (bid, 'checked', bs_my_id(), now());
      insert into record_history(kind, rec_id, op, by_id) values ('booking', bid, 'kontrollerat', bs_my_id());
      good := good || to_jsonb(bid);
    else
      bad := bad || jsonb_build_object('id', bid, 'reason', why);
    end if;
  end loop;
  return jsonb_build_object('checked', good, 'skipped', bad);
end $$;

/* Ögonblicksbilden som rapporteras: tid, timmar, grupp, ämne, lektion, ledare och de
   närvarande med kontaktuppgifter (personnummer finns inte här — de läggs till i arket). */
create or replace function bs_snapshot(p_booking text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', r.id, 'date', r.data->>'date', 'start', r.data->>'start', 'end', r.data->>'end',
    'hours', (r.data->>'hours')::numeric, 'studio', r.data->>'studio',
    'circle', c.data->>'n', 'subject', c.data->>'subject', 'lesson', r.data->>'lessonTitle',
    'leader', (select name from members where id = r.data->>'leaderId'),
    'present', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'email', m.email, 'phone', m.phone) order by m.name)
                           from members m where r.data->'present' ? m.id), '[]'::jsonb))
    from records r left join records c on c.kind = 'circle' and c.id = r.data->>'circleId'
   where r.kind = 'booking' and r.id = p_booking
$$;

/* Rapportera kontrollerade pass: ögonblicksbilden sparas och skickas tillbaka (till exporten). */
create or replace function report_sessions(p_ids jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare bid text; snap jsonb; out jsonb := '[]';
begin
  if not bs_is_admin() then raise exception 'Bara admin rapporterar'; end if;
  for bid in select jsonb_array_elements_text(coalesce(p_ids,'[]'::jsonb)) loop
    if not exists (select 1 from session_reports where booking_id = bid and status = 'checked') then continue; end if;
    snap := bs_snapshot(bid);
    update session_reports set status = 'reported', reported_by = bs_my_id(), reported_at = now(), snapshot = snap where booking_id = bid;
    insert into record_history(kind, rec_id, op, by_id) values ('booking', bid, 'rapporterat', bs_my_id());
    out := out || snap;
  end loop;
  return out;
end $$;

/* Allt som rapporterats under en period — för att ta ut underlaget igen. */
create or replace function report_snapshots(p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not bs_is_admin() then '[]'::jsonb else coalesce(jsonb_agg(snapshot || jsonb_build_object('reportedAt', reported_at)
           order by snapshot->>'date', snapshot->>'start'), '[]'::jsonb) end
    from session_reports
   where status = 'reported' and (snapshot->>'date')::date between p_from and p_to
$$;

/* Lås upp ett kontrollerat eller rapporterat pass — med en anledning som sparas i historiken. */
create or replace function unlock_session(p_booking text, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_is_admin() then raise exception 'Bara admin låser upp pass'; end if;
  if length(trim(coalesce(p_reason,''))) < 3 then raise exception 'Skriv varför passet låses upp'; end if;
  delete from session_reports where booking_id = p_booking;
  if not found then raise exception 'Passet är inte låst'; end if;
  insert into record_history(kind, rec_id, op, by_id, note) values ('booking', p_booking, 'upplåst', bs_my_id(), left(trim(p_reason), 300));
end $$;

-- =====================================================================
--  LEDARE, DELTAGARE, KUND — det enda de når
-- =====================================================================
/* Admin, eller cirkelns ledare. (Producenter leder bara de cirklar de är ledare för.) */
create or replace function bs_leads(p_circle text) returns boolean
language sql stable security definer set search_path = public as $$
  select bs_is_admin() or bs_circle_admin() or exists (
    select 1 from records where kind = 'circle' and id = p_circle and not del
       and coalesce(data->>'leader','') <> '' and data->>'leader' = (bs_me()).name)
$$;

/* Allt en icke-crew-användare får se, i ett svar. */
create or replace function my_view() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me members; cids text[]; res jsonb; studios jsonb; rates jsonb; circ jsonb; lead members;
begin
  me := bs_me();
  if me.id is null then raise exception 'Inget konto'; end if;
  select data into studios from records where kind = 'setting' and id = 'studios';
  select data into rates   from records where kind = 'setting' and id = 'rates';

  /* Medarbetare: bara mötena i schemat — från en vecka bakåt — och namnen på de som är med. */
  if me.role::text = 'staff' then
    return jsonb_build_object('me', to_jsonb(me), 'studios', studios,
      'bookings', coalesce((select jsonb_agg(data order by data->>'date', data->>'start') from records
         where kind = 'booking' and not del and data->>'type' = 'meeting'
           and coalesce(data->>'date','') ~ '^\d{4}-\d\d-\d\d$'
           and (data->>'date')::date >= (now() at time zone 'Europe/Stockholm')::date - 7), '[]'::jsonb),
      'people', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'role', role, 'color', color, 'glow', glow))
         from members where active and role::text in ('manager','admin','producer','staff')), '[]'::jsonb));
  end if;

  if me.role = 'customer' then
    /* Access: kunden är också cirkeldeltagare — gruppen, ansvarig producent och gruppens pass */
    select data into circ from records where kind = 'circle' and not del and data->'members' ? me.id
     order by coalesce((data->>'active')::boolean, true) desc, up desc limit 1;
    select * into lead from members where active and circ is not null and name = circ->>'leader' limit 1;
    return jsonb_build_object('me', to_jsonb(me), 'studios', studios, 'rates', rates,
      'producer', (select name from members where id = me.producer and active),
      /* den kunden hör av sig till om det är mindre än en timme kvar: sin producent, annars gruppens ledare */
      'contact', coalesce((select jsonb_build_object('name', name, 'email', email, 'phone', phone)
                    from members where id = coalesce(nullif(me.producer,''), me.producers[1]) and active),
                  case when lead.id is not null then jsonb_build_object('name', lead.name, 'email', lead.email, 'phone', lead.phone) end),
      'circle', case when circ is null then null else jsonb_build_object('id', circ->>'id', 'n', circ->>'n',
                  'subject', circ->>'subject', 'leader', circ->>'leader', 'size', jsonb_array_length(coalesce(circ->'members','[]'::jsonb)),
                  'phase', coalesce((circ->>'phase')::int, 1), 'role', (select key::int from jsonb_each_text(bs_circle_roles(circ)) where value = me.id limit 1)) end,
      'leaderContact', case when lead.id is null then null else jsonb_build_object('name', lead.name, 'email', lead.email, 'phone', lead.phone) end,
      /* gruppens kommande pass (ledaren planerar dem; närvaron markeras där) */
      'group', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'date', data->>'date', 'start', data->>'start',
                  'end', data->>'end', 'studio', data->>'studio', 'title', data->>'title', 'lessonTitle', data->>'lessonTitle',
                  'planned', me.id = any(bs_planned_ids(id)))
                  order by data->>'date', data->>'start') from records
                 where kind = 'booking' and not del and circ is not null and data->>'circleId' = circ->>'id'
                   and coalesce(data->>'status','') = '' and (data->>'date')::date >= current_date), '[]'::jsonb),
      'circleHours', coalesce((select sum((r.data->>'hours')::numeric) from records r
                  where r.kind = 'booking' and not r.del and r.data->>'status' = 'done'
                    and coalesce(r.data->'present','[]'::jsonb) ? me.id), 0),
      'access', bs_acfg(),
      /* producenterna artisten kan boka med, och när de är upptagna (utan namn eller titel på passet) */
      'producers', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'color', p.color, 'glow', p.glow,
                    'email', p.email, 'phone', p.phone) order by p.name)
                    from members p where p.id = any(me.producers) and bs_is_producer(p.id)), '[]'::jsonb),
      'producerBusy', coalesce((select jsonb_agg(jsonb_build_object('name', p.name, 'date', r.data->>'date', 'start', r.data->>'start', 'end', r.data->>'end'))
                    from members p join records r on r.kind = 'booking' and not r.del
                      and coalesce(r.data->>'status','') not in ('request','declined')
                      and (r.data->>'who' = p.name or coalesce(r.data->'with','[]'::jsonb) ? p.name)
                      and (r.data->>'date')::date between current_date - 1 and current_date + 120
                   where p.id = any(me.producers) and bs_is_producer(p.id)), '[]'::jsonb),
      'profile', jsonb_build_object('pnr', exists (select 1 from member_pnr where member_id = me.id),
                  'registered', me.registered_at, 'consent', me.consent_at is not null),
      'bookings', coalesce((select jsonb_agg(data) from records
         where kind='booking' and not del and data->>'who' = me.name), '[]'),
      /* andras pass bara som upptagen tid — inga namn, ingen titel */
      'busy', coalesce((select jsonb_agg(jsonb_build_object('id',id,'studio',data->>'studio',
         'date',data->>'date','start',data->>'start','end',data->>'end')) from records
         where kind='booking' and not del and coalesce(data->>'status','') not in ('request','declined')
           and data->>'who' <> me.name), '[]'));
  end if;

  select array_agg(id) into cids from records
   where kind = 'circle' and not del
     and ((me.role = 'participant' and data->'members' ? me.id)
       or (me.role = 'leader' and data->>'leader' = me.name));
  cids := coalesce(cids, '{}');

  res := jsonb_build_object(
    'me', to_jsonb(me), 'studios', studios,
    'circles', coalesce((select jsonb_agg(data) from records where kind='circle' and id = any(cids)), '[]'),
    /* kurserna gruppernas ledare följer (utbildningssystemet) */
    'courses', coalesce((select jsonb_agg(k.data) from records k where k.kind='course' and not k.del
        and k.id in (select data->>'courseId' from records where kind='circle' and id = any(cids))), '[]'),
    'curricula', coalesce((select jsonb_agg(c.data) from records c where c.kind='curriculum' and not c.del
        and c.id in (select data->>'curriculumId' from records where kind='circle' and id = any(cids))), '[]'),
    /* cirkelns pass — men andra deltagares obesvarade förfrågningar visas inte */
    'bookings', coalesce((select jsonb_agg(data) from records where kind='booking' and not del
        and data->>'circleId' = any(cids)
        and (me.role = 'leader' or coalesce(data->>'status','') <> 'request' or data->>'reqBy' = me.id)), '[]'),
    /* timmar räknas på servern — även närvaro i cirklar man inte längre är med i */
    'hours', coalesce((select jsonb_object_agg(pid, h) from (
        select p.pid, sum((r.data->>'hours')::numeric) h
          from records r, jsonb_array_elements_text(coalesce(r.data->'present','[]')) p(pid)
         where r.kind='booking' and not r.del and r.data->>'status' = 'done'
           and (p.pid = me.id or (me.role = 'leader' and p.pid in (
                 select jsonb_array_elements_text(data->'members') from records
                  where kind='circle' and id = any(cids))))
         group by p.pid) x), '{}'));

  if me.role = 'leader' then
    /* kontrollstatus på ledarens pass (Kontrollerat / Rapporterat) */
    res := res || jsonb_build_object('reports', coalesce((select jsonb_object_agg(sr.booking_id, sr.status)
      from session_reports sr join records r on r.kind = 'booking' and r.id = sr.booking_id
     where r.data->>'circleId' = any(cids)), '{}'::jsonb));
    /* timbanken: i år och nästa år, och reglerna appen visar dem mot */
    res := res || jsonb_build_object('circleCfg', coalesce((select data from records where kind = 'setting' and id = 'circles' and not del), '{}'::jsonb),
      'leaderHours', (select jsonb_object_agg(y::text, jsonb_build_object('done', h.done, 'planned', h.planned))
         from generate_series(extract(year from now())::int, extract(year from now())::int + 1) y
         cross join lateral bs_leader_hours(me.id, y, null) h));
    /* ledaren bokar studio och behöver se när den är upptagen — som kunden,
       utan namn och titel på andras pass */
    res := res || jsonb_build_object('busy', coalesce((select jsonb_agg(jsonb_build_object('id',id,
        'studio',data->>'studio','date',data->>'date','start',data->>'start','end',data->>'end')) from records
       where kind='booking' and not del and coalesce(data->>'status','') not in ('request','declined')
         and coalesce(data->>'circleId','') <> all(cids)), '[]'));
    /* ledaren ser sina medlemmars kontaktuppgifter — ingen annans */
    res := res || jsonb_build_object('people', coalesce((select jsonb_agg(jsonb_build_object(
        'id',m.id,'name',m.name,'role',m.role,'email',m.email,'phone',m.phone,'color',m.color))
      from members m where m.active and m.id in (
        select jsonb_array_elements_text(data->'members') from records where kind='circle' and id = any(cids))), '[]'));
  else
    /* deltagaren ser ledarens kontaktuppgifter (för avbokning med kort varsel) */
    res := res || jsonb_build_object('people', coalesce((select jsonb_agg(jsonb_build_object(
        'id',m.id,'name',m.name,'role',m.role,'color',m.color,'email',m.email,'phone',m.phone))
      from members m where m.active and m.name in (
        select data->>'leader' from records where kind='circle' and id = any(cids))), '[]'));
    /* och när studion är upptagen — utan namn eller titel på andras pass */
    res := res || jsonb_build_object('busy', coalesce((select jsonb_agg(jsonb_build_object('id',id,
        'studio',data->>'studio','date',data->>'date','start',data->>'start','end',data->>'end')) from records
       where kind='booking' and not del and coalesce(data->>'status','') not in ('request','declined')
         and coalesce(data->>'circleId','') <> all(cids)), '[]'));
  end if;
  /* Access: deltagaren kompletterar profilen (personnummer, inriktning) som kunderna */
  if me.role = 'participant' then
    res := res || jsonb_build_object('access', bs_acfg(), 'profile', jsonb_build_object(
      'pnr', exists (select 1 from member_pnr where member_id = me.id), 'registered', me.registered_at, 'consent', me.consent_at is not null));
  end if;
  return res;
end $$;

create or replace function request_session(p_circle text, p_date date, p_start text, p_end text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); c jsonb; d jsonb;
begin
  select data into c from records where kind='circle' and id = p_circle and not del;
  if c is null then raise exception 'Cirkeln finns inte'; end if;
  if me.id is null or me.role is distinct from 'participant' or not coalesce(c->'members' ? me.id, false) then
    raise exception 'Du är inte med i den cirkeln';
  end if;
  d := jsonb_build_object('id', bs_uid('b'), 'studio','', 'date', p_date::text,
    'start', p_start, 'end', p_end, 'who', c->>'leader', 'title', c->>'n', 'note','',
    'circleId', p_circle, 'status','request', 'reqBy', me.id, 'hours', null,
    'present','[]'::jsonb, 'paid', false, 'with','[]'::jsonb, 'artistId','');
  if not coalesce(bs_three_hours(d), false) then raise exception 'Ett pass är tre timmar'; end if;
  /* deltagaren föreslår studietiden; rumsbokningen får pausen ovanpå (roomBufferMin) */
  d := d || jsonb_build_object('end', to_char(p_start::time + make_interval(mins => (bs_meet_h() * 60)::int), 'HH24:MI'));
  if bs_starts(d) is null or bs_starts(d) < now() then raise exception 'Välj en tid framåt i tiden'; end if;
  if not coalesce(bs_any_free(bs_span(d), null), false) then raise exception 'Den tiden är fullbokad'; end if;
  return bs_put_booking(d);
end $$;

create or replace function book_circle_session(p_circle text, p_date date, p_start text, p_end text, p_studio text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c jsonb; d jsonb;
begin
  if not bs_leads(p_circle) then raise exception 'Bara cirkelns ledare kan boka'; end if;
  select data into c from records where kind='circle' and id = p_circle;
  if not bs_is_room(p_studio) then raise exception 'Välj studio'; end if;
  if p_start = p_end then raise exception 'Start och slut är samma tid'; end if;
  d := jsonb_build_object('id', bs_uid('b'), 'studio', p_studio, 'date', p_date::text, 'start', p_start,
    'end', p_end, 'who', c->>'leader', 'title', c->>'n', 'note','', 'circleId', p_circle, 'status','',
    'hours', null, 'present','[]'::jsonb, 'paid', false, 'with','[]'::jsonb, 'artistId','',
    'leaderId', (select id from members where lower(name) = lower(c->>'leader') limit 1));
  if bs_clash(p_studio, bs_span(d), null) then raise exception 'Studion är upptagen den tiden'; end if;
  perform bs_check_circle_session(d, null);
  return bs_put_booking(d);
end $$;

create or replace function answer_request(p_booking text, p_approve boolean, p_studio text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  select data into d from records where kind='booking' and id = p_booking and not del;
  if d is null or d->>'status' <> 'request' then raise exception 'Förfrågan finns inte längre'; end if;
  /* cirkelförfrågan: ledaren (eller admin). Kundförfrågan: admin, de producenter artisten valt —
     eller, om hen inte valt någon, artistens producenter. */
  if coalesce(d->>'circleId','') <> '' then
    if not bs_leads(d->>'circleId') then raise exception 'Bara cirkelns ledare kan svara'; end if;
  elsif bs_my_id() is null or not coalesce(bs_is_admin()
       or (jsonb_array_length(coalesce(d->'with','[]'::jsonb)) > 0 and coalesce(d->'with','[]'::jsonb) ? (bs_me()).name)
       or (jsonb_array_length(coalesce(d->'with','[]'::jsonb)) = 0 and exists (select 1 from members where id = d->>'reqBy'
             and (producer = bs_my_id() or bs_my_id() = any(producers)))), false) then
    raise exception 'Bara admin och artistens producenter kan svara';
  end if;
  if not coalesce(p_approve, false) then return bs_put_booking(d || '{"status":"declined"}'); end if;
  if not bs_is_room(p_studio) then raise exception 'Välj studio'; end if;
  /* kollas här, inte bara i appen — någon kan ha bokat tiden under tiden */
  if bs_clash(p_studio, bs_span(d), p_booking) then raise exception 'Studion hann bli upptagen'; end if;
  if coalesce(d->>'circleId','') <> '' then perform bs_check_circle_session(d || jsonb_build_object('studio', p_studio), p_booking); end if;
  return bs_put_booking(d || jsonb_build_object('studio', p_studio, 'status', ''));
end $$;

/* Genomfört: närvaro, timmar och (om gruppen har en kurs) vilken lektion som gicks igenom.
   Gruppens läge i kursen räknas fram ur de genomförda passens lektioner. */
drop function if exists complete_session(text, numeric, jsonb);
drop function if exists complete_session(text, numeric, jsonb, text);
/* gruppens nästa rotationssteg per fas: rot = {"1": steg, "2": steg} */
create or replace function bs_set_rot(c jsonb, p_phase text, p_step int) returns jsonb
language sql immutable as $$
  select c || jsonb_build_object('rot', case when jsonb_typeof(c->'rot') = 'object' then c->'rot' else '{}'::jsonb end
                                        || jsonb_build_object(p_phase, p_step))
$$;
/* p_actual_start/p_actual_end: faktisk tid (bokad tid står kvar). En krock i den faktiska tiden
   flaggas för granskning (reviewFlag) — systemet hittar aldrig på andra tider. Rotationssteget
   fryses på träffen (rot) och gruppens rotation går vidare ett steg. */
create or replace function complete_session(p_booking text, p_hours numeric, p_present jsonb, p_lesson text default null,
  p_actual_start text default null, p_actual_end text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb; c jsonb; bad int; ltitle text; pl jsonb; flag text; ph text; n int;
begin
  perform set_config('bs.circle', '1', true);
  select data into d from records where kind='booking' and id = p_booking and not del;
  if d is null or coalesce(d->>'circleId','') = '' then raise exception 'Passet finns inte'; end if;
  if not bs_leads(d->>'circleId') then raise exception 'Bara cirkelns ledare kan markera genomförd'; end if;
  if bs_locked(p_booking) then raise exception 'Passet är kontrollerat — admin måste låsa upp det först'; end if;
  if d->>'status' in ('request','declined') then raise exception 'Passet är inte bokat'; end if;
  if p_hours is null then   /* ångra: rotationen backar till träffens steg om inget annat hänt sedan */
    if d ? 'rot' then
      select data into c from records where kind='circle' and id = d->>'circleId' for update;
      ph := coalesce(d->'rot'->>'phase','1'); n := jsonb_array_length(bs_rot_steps(ph::int));
      if coalesce((c->'rot'->>ph)::int, 0) = ((d->'rot'->>'step')::int + 1) % n then
        update records set data = bs_set_rot(data, ph, (d->'rot'->>'step')::int), up = now_ms()
         where kind = 'circle' and id = d->>'circleId';
      end if;
    end if;
    return bs_put_booking((d - 'rot' - 'actualStart' - 'actualEnd' - 'reviewFlag')
      || '{"status":"","hours":null,"present":[],"completedBy":"","lessonId":"","lessonTitle":""}');
  end if;
  if bs_starts(d) > now() then raise exception 'Träffen har inte varit än — en framtida träff kan inte markeras som genomförd'; end if;
  if p_hours <= 0 or p_hours > 24 then raise exception 'Ange mellan 0,5 och 24 timmar'; end if;
  if (p_actual_start is null) <> (p_actual_end is null)
     or (p_actual_start is not null and (p_actual_start !~ '^\d\d:\d\d$' or p_actual_end !~ '^\d\d:\d\d$')) then
    raise exception 'Ange faktisk start och slut'; end if;
  select data into c from records where kind='circle' and id = d->>'circleId';
  select count(*) into bad from jsonb_array_elements_text(coalesce(p_present,'[]')) p(x)
   where not (c->'members' ? p.x);
  if bad > 0 then raise exception 'Någon av de närvarande är inte med i cirkeln'; end if;
  if nullif(p_lesson,'') is not null then
    select ls->>'title' into ltitle
      from records k, jsonb_array_elements(coalesce(k.data->'levels','[]'::jsonb)) lv, jsonb_array_elements(coalesce(lv->'lessons','[]'::jsonb)) ls
     where k.kind = 'course' and not k.del and k.id = c->>'courseId' and ls->>'id' = p_lesson;
    if ltitle is null then raise exception 'Lektionen finns inte i gruppens kurs'; end if;
  end if;
  /* rotationen: stegets planerade deltagare fryses (första gången), gruppen går vidare ett steg */
  if not (d ? 'rot') then
    pl := bs_planned(p_booking);
    if pl is not null then
      ph := pl->>'phase'; n := jsonb_array_length(bs_rot_steps(ph::int));
      d := d || jsonb_build_object('rot', pl);
      update records set data = bs_set_rot(data, ph, ((pl->>'step')::int + 1) % n), up = now_ms()
       where kind = 'circle' and id = d->>'circleId';
    end if;
  end if;
  /* faktisk tid: en krock flaggas för granskning */
  if p_actual_start is not null then
    flag := bs_circle_conflict(d || jsonb_build_object('start', p_actual_start, 'end', p_actual_end), p_booking);
    if flag is null and bs_clash(d->>'studio', bs_span(d || jsonb_build_object('start', p_actual_start, 'end', p_actual_end)), p_booking) then
      flag := 'Rummet var bokat av någon annan under den faktiska tiden';
    end if;
  end if;
  return bs_put_booking(d || jsonb_build_object('status','done','hours',p_hours,
    'present', coalesce(p_present,'[]'), 'completedBy', (bs_me()).name, 'completedAt', now_ms(),
    'lessonId', coalesce(nullif(p_lesson,''), ''), 'lessonTitle', coalesce(ltitle, ''),
    'actualStart', coalesce(p_actual_start, d->>'start'), 'actualEnd', coalesce(p_actual_end, d->>'end'),
    'reviewFlag', coalesce(flag, '')));
end $$;

/* Flytta ett bokat cirkelpass (ledaren eller admin). Passet behåller sin längd från
   reglerna — bara dag, starttid och studio väljs. */
create or replace function update_circle_session(p_booking text, p_date date, p_start text, p_studio text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb; n jsonb; want numeric := bs_meet_h();
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del;
  if d is null or coalesce(d->>'circleId','') = '' then raise exception 'Passet finns inte'; end if;
  if not bs_leads(d->>'circleId') then raise exception 'Bara cirkelns ledare kan flytta passet'; end if;
  if bs_locked(p_booking) then raise exception 'Passet är kontrollerat — admin måste låsa upp det först'; end if;
  if d->>'status' = 'done' then raise exception 'Passet är redan genomfört — ångra det först'; end if;
  if coalesce(d->>'status','') in ('request','declined') then raise exception 'Passet är inte bokat'; end if;
  if not bs_is_room(p_studio) then raise exception 'Välj studio'; end if;
  if p_start is null or p_start !~ '^\d\d:\d\d$' then raise exception 'Välj en starttid'; end if;
  n := d || jsonb_build_object('date', p_date::text, 'start', p_start, 'studio', p_studio,
    'end', to_char(p_start::time + make_interval(mins => (want * 60)::int), 'HH24:MI'));
  if bs_clash(p_studio, bs_span(n), p_booking) then raise exception 'Studion är upptagen den tiden'; end if;
  perform bs_check_circle_session(n, p_booking);
  return bs_put_booking(n);
end $$;

/* Ställa in ett bokat cirkelpass (ledaren eller admin). Genomförda pass ligger kvar —
   de är underlag för timmarna. */
create or replace function cancel_circle_session(p_booking text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del;
  if d is null or coalesce(d->>'circleId','') = '' then raise exception 'Passet finns inte'; end if;
  if not bs_leads(d->>'circleId') then raise exception 'Bara cirkelns ledare kan ställa in passet'; end if;
  if bs_locked(p_booking) then raise exception 'Passet är kontrollerat — admin måste låsa upp det först'; end if;
  if d->>'status' = 'done' then raise exception 'Passet är genomfört — ångra det först om det inte blev av'; end if;
  return bs_put_booking(d || '{"del":true}');
end $$;

/* Förhandsvisning innan återkommande pass bokas: för varje datum, går det — och om inte,
   varför. Timbanken räknar in de pass som går tidigare i samma omgång. */
create or replace function circle_plan_check(p_circle text, p_dates jsonb, p_start text, p_studio text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c jsonb; d jsonb; dt text; out jsonb := '[]'; extra jsonb := '{}'; yr text; hrs numeric;
        want numeric := bs_meet_h(); lid text;
begin
  if not bs_leads(p_circle) then raise exception 'Bara cirkelns ledare kan planera'; end if;
  select data into c from records where kind = 'circle' and id = p_circle and not del;
  lid := (select id from members where lower(name) = lower(c->>'leader') limit 1);
  for dt in select jsonb_array_elements_text(p_dates) loop
    d := jsonb_build_object('date', dt, 'start', p_start, 'circleId', p_circle, 'leaderId', lid,
      'end', to_char(p_start::time + make_interval(mins => (want * 60)::int), 'HH24:MI'));
    yr := left(dt, 4); hrs := bs_len_h(d);
    begin
      if bs_is_room(p_studio) then
        if bs_clash(p_studio, bs_span(d), null) then raise exception 'Studion är upptagen'; end if;
      elsif not coalesce(bs_any_free(bs_span(d), null), false) then raise exception 'Alla studior är upptagna';
      end if;
      perform bs_check_circle_session(d, null, coalesce((extra->>yr)::numeric, 0));
      extra := extra || jsonb_build_object(yr, coalesce((extra->>yr)::numeric, 0) + hrs);
      out := out || jsonb_build_object('date', dt, 'ok', true);
    exception when others then
      out := out || jsonb_build_object('date', dt, 'ok', false, 'reason', sqlerrm);
    end;
  end loop;
  return out;
end $$;

/* Finns personen redan? Samma e-post, samma telefonnummer eller samma namn. */
create or replace function find_duplicates(p_name text, p_email text, p_phone text) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not bs_is_crew() then '[]'::jsonb else coalesce(jsonb_agg(jsonb_build_object(
      'id', m.id, 'name', m.name, 'role', m.role,
      'why', case when nullif(lower(trim(p_email)),'') = lower(m.email) then 'samma e-post'
                  when bs_phone(p_phone) is not null and bs_phone(p_phone) = bs_phone(m.phone) then 'samma telefonnummer'
                  else 'samma namn' end) order by m.name), '[]'::jsonb) end
    from members m
   where m.active and (
         (nullif(lower(trim(p_email)),'') is not null and lower(m.email) = lower(trim(p_email)))
      or (bs_phone(p_phone) is not null and bs_phone(m.phone) = bs_phone(p_phone))
      or (length(trim(coalesce(p_name,''))) >= 2
          and lower(regexp_replace(trim(m.name), '\s+', ' ', 'g')) = lower(regexp_replace(trim(p_name), '\s+', ' ', 'g'))))
$$;

/* Lägg en deltagare i en cirkel — admin, eller ledaren för just den cirkeln. */
create or replace function add_circle_member(p_circle text, p_member text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c jsonb; t bigint := now_ms();
begin
  if not bs_leads(p_circle) then raise exception 'Bara admin eller cirkelns ledare kan lägga till deltagare'; end if;
  if not bs_is_part(p_member) then raise exception 'Personen är inte cirkeldeltagare'; end if;
  select data into c from records where kind = 'circle' and id = p_circle and not del;
  if c is null then raise exception 'Cirkeln finns inte'; end if;
  if coalesce(c->'members','[]'::jsonb) ? p_member then return c; end if;
  c := jsonb_set(c, '{members}', coalesce(c->'members','[]'::jsonb) || to_jsonb(p_member)) || jsonb_build_object('up', t);
  update records set data = c, up = t where kind = 'circle' and id = p_circle;
  return c;
end $$;

/* Anmälan från foundation-sajten (Vercel-funktionen skickar med en hemlig nyckel).
   Inget personnummer — det stannar i kalkylarket. */
create or replace function circle_signup(p_secret text, p_name text, p_email text, p_phone text,
  p_subject text default '', p_note text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare want text := (select value from bs_secrets where name = 'signup'); nm text := trim(coalesce(p_name,''));
        em text := nullif(lower(trim(coalesce(p_email,''))),''); ph text := bs_phone(nullif(trim(coalesce(p_phone,'')),''));
        ex text; id text;
begin
  if want is null or coalesce(p_secret,'') <> want then raise exception 'Obehörig'; end if;
  if length(nm) < 2 then raise exception 'Fyll i namn'; end if;
  if em is null and ph is null then raise exception 'Fyll i telefonnummer eller e-post'; end if;
  if (select count(*) from circle_signups where created_at > now() - interval '1 day') >= 200 then
    raise exception 'Många anmälningar just nu — försök igen imorgon';
  end if;
  /* samma person som redan väntar: ingen ny rad */
  select s.id into ex from circle_signups s where s.status = 'new'
     and ((em is not null and lower(s.email) = em) or (ph is not null and s.phone = ph)) limit 1;
  if ex is not null then return jsonb_build_object('ok', true, 'id', ex, 'again', true); end if;
  id := bs_uid('s_');
  insert into circle_signups(id, name, email, phone, subject, note)
  values (id, left(nm, 60), left(em, 120), ph, left(nullif(trim(coalesce(p_subject,'')),''), 40), left(coalesce(p_note,''), 300));
  return jsonb_build_object('ok', true, 'id', id);
end $$;

/* Admin placerar en anmälan: en ny deltagare (eller en som redan finns, p_member) läggs
   in och, om en cirkel väljs, i den. */
create or replace function place_signup(p_signup text, p_circle text default null, p_member text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare sg circle_signups; mid text := p_member;
begin
  if not bs_circle_admin() then raise exception 'Bara admin och Gio placerar anmälningar'; end if;
  select * into sg from circle_signups where id = p_signup for update;
  if sg.id is null or sg.status <> 'new' then raise exception 'Anmälan finns inte längre'; end if;
  if mid is null then
    if exists (select 1 from members where lower(name) = lower(sg.name)) then
      raise exception 'Det finns redan en person som heter % — koppla anmälan till den i stället', sg.name;
    end if;
    mid := bs_uid('m_');
    insert into members(id, role, name, email, phone, up) values (mid, 'participant', sg.name, sg.email, sg.phone, now_ms());
  elsif not bs_is_part(mid) then
    raise exception 'Personen är inte cirkeldeltagare';
  end if;
  if p_circle is not null then perform bs_place(mid, p_circle, false); end if;
  update circle_signups set status = 'placed', member_id = mid, circle_id = p_circle, handled_by = bs_my_id() where id = sg.id;
  return jsonb_build_object('member', mid, 'circle', p_circle);
end $$;
create or replace function reject_signup(p_signup text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_circle_admin() then raise exception 'Bara admin och Gio hanterar anmälningar'; end if;
  update circle_signups set status = 'rejected', handled_by = bs_my_id() where id = p_signup and status = 'new';
  if not found then raise exception 'Anmälan finns inte längre'; end if;
end $$;

/* Kunden bokar inte själv längre — hen skickar en förfrågan (request_customer_slot).
   Kvar för crewet, som kan boka åt en kund. */
create or replace function book_customer_slot(p_date date, p_start text, p_end text, p_studio text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); d jsonb;
begin
  if not bs_is_crew() then raise exception 'Skicka en förfrågan — crewet bekräftar tiden'; end if;
  if not bs_is_room(p_studio) then raise exception 'Välj studio'; end if;
  if p_start = p_end then raise exception 'Start och slut är samma tid'; end if;
  d := jsonb_build_object('id', bs_uid('b'), 'studio', p_studio, 'date', p_date::text, 'start', p_start,
    'end', p_end, 'who', me.name, 'title','Studiotid', 'note','', 'circleId','', 'status','',
    'hours', null, 'present','[]'::jsonb, 'paid', true, 'with','[]'::jsonb, 'artistId','');
  if bs_clash(p_studio, bs_span(d), null) then raise exception 'Tiden är redan bokad'; end if;
  return bs_put_booking(d);
end $$;

/* Producent är en egenskap, inte bara en roll: rollen producent, eller admin/manager med
   behörigheten 'producer' (t.ex. RKAY). Bara de kan bokas av artister. */
create or replace function bs_is_producer(p_member text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where id = p_member and active
                    and (role::text = 'producer' or (role::text in ('manager','admin') and 'producer' = any(perms))))
$$;
/* Är personen (namnet på passen) upptagen? Pass där hen bokat eller är med; förfrågningar och
   avböjda tar ingen tid. */
create or replace function bs_person_busy(p_name text, p_span tsrange, p_ignore text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from records r where r.kind = 'booking' and not r.del
                    and coalesce(r.data->>'status','') not in ('request','declined')
                    and r.id <> coalesce(p_ignore,'')
                    and (r.data->>'who' = p_name or coalesce(r.data->'with','[]'::jsonb) ? p_name)
                    and bs_span(r.data) && p_span)
$$;

/* Kunden ser lediga tider och skickar en förfrågan. Studion är ett önskemål;
   ingen tid reserveras förrän crewet godkänt (answer_request). Producenterna (p_with, namn)
   väljs bland artistens egna (members.producers) och måste vara lediga. */
drop function if exists request_customer_slot(date, text, text, text, text);
create or replace function request_customer_slot(p_date date, p_start text, p_end text, p_studio text default '',
  p_note text default '', p_with jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); d jsonb; allowed text[]; asked text[]; chosen text[]; bad text; nm text;
begin
  if me.role is distinct from 'customer' then raise exception 'Bara kunder skickar förfrågningar här'; end if;
  if p_date is null or p_date < current_date then raise exception 'Välj en dag framåt i tiden'; end if;
  if (select count(*) from records where kind='booking' and not del and data->>'status'='request'
        and data->>'reqBy' = me.id) >= 5 then
    raise exception 'Du har redan fem obesvarade förfrågningar';
  end if;
  /* producenterna: bara artistens egna, minst en när artisten har några */
  allowed := array(select x from unnest(me.producers) x where bs_is_producer(x));
  asked := array(select distinct x from jsonb_array_elements_text(case when jsonb_typeof(p_with) = 'array' then p_with else '[]'::jsonb end) x);
  chosen := array(select m.id from members m where m.active and m.name = any(asked));
  if cardinality(chosen) <> cardinality(asked) then raise exception 'Okänd producent'; end if;
  if cardinality(allowed) > 0 then
    if cardinality(chosen) = 0 then raise exception 'Välj vilken producent du vill boka med'; end if;
    select x into bad from unnest(chosen) x where x <> all(allowed) limit 1;
    if bad is not null then raise exception 'Du kan inte boka med %', (select name from members where id = bad); end if;
  elsif cardinality(chosen) > 0 then
    raise exception 'Du kan inte välja producent själv — crewet väljer';
  end if;
  /* Kunden väljer ingen studio — crewet väljer när förfrågan godkänns. */
  d := jsonb_build_object('id', bs_uid('b'), 'studio', '', 'date', p_date::text, 'start', p_start,
    'end', p_end, 'who', me.name, 'title','Studiotid', 'note', left(coalesce(p_note,''),200), 'circleId','',
    'status','request', 'reqBy', me.id, 'hours', null, 'present','[]'::jsonb, 'paid', true,
    'with', coalesce((select jsonb_agg(name order by name) from members where id = any(chosen)), '[]'::jsonb), 'artistId','');
  if coalesce(p_start,'') !~ '^\d\d:\d\d$' or coalesce(p_end,'') !~ '^\d\d:\d\d$' or p_start = p_end then
    raise exception 'Välj start- och sluttid';
  end if;
  if not coalesce(bs_free_len(d), false) then raise exception 'Ett pass är mellan en och tolv timmar'; end if;
  /* samarbetsartist: obetalt pass, kopplat till artisten i rostern (Artist Session %) */
  if me.customer_type = 'collab' then
    d := d || jsonb_build_object('paid', false, 'title', 'Samarbete',
      'artistId', coalesce((select id from records where kind = 'artist' and id = me.artist_id and not del), ''));
  end if;
  if bs_starts(d) is null or bs_starts(d) < now() then raise exception 'Välj en tid framåt i tiden'; end if;
  if not coalesce(bs_any_free(bs_span(d), null), false) then raise exception 'Den tiden är fullbokad'; end if;
  for nm in select name from members where id = any(chosen) order by name loop
    if bs_person_busy(nm, bs_span(d), null) then raise exception '% är upptagen den tiden — välj en annan tid', nm; end if;
  end loop;
  return bs_put_booking(d);
end $$;

-- =====================================================================
--  NYA KUNDER — bokningssidan utan konto
-- =====================================================================
/* Upptagen tid, utan namn och titel, för bokningssidan. Högst 31 dagar åt gången. */
create or replace function free_slots(p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('studio',data->>'studio','date',data->>'date',
           'start',data->>'start','end',data->>'end')), '[]')
    from records
   where kind='booking' and not del and coalesce(data->>'status','') not in ('request','declined')
     and (data->>'date')::date between p_from and least(p_to, p_from + 31)
$$;

/* En ny kund föreslår en tid. p_hp är ett dolt fält som bara robotar fyller i. */
create or replace function public_request(p_name text, p_email text, p_phone text, p_date date,
  p_start text, p_end text, p_studio text, p_message text, p_hp text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare ph text := bs_phone(nullif(trim(coalesce(p_phone,'')),'')); id text; nm text := trim(coalesce(p_name,''));
        em text := lower(trim(coalesce(p_email,'')));
begin
  if coalesce(p_hp,'') <> '' then return jsonb_build_object('ok', true); end if;      -- robot: säg ok, gör inget
  /* Access (2026-10): man bokar inte längre utan konto — man registrerar sig */
  raise exception 'Bokningen sker nu i Bando HQ — registrera dig på bandohq.se/access';
  if length(nm) < 2 then raise exception 'Fyll i ditt namn'; end if;
  if nullif(trim(coalesce(p_phone,'')),'') is not null and ph is null then raise exception 'Telefonnumret ser fel ut'; end if;
  if em <> '' and em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-postadressen ser fel ut'; end if;
  if em = '' and ph is null then raise exception 'Fyll i telefonnummer eller e-post'; end if;
  if p_date < current_date or p_date > current_date + 120 then raise exception 'Välj en dag inom de närmaste fyra månaderna'; end if;
  if p_start !~ '^\d\d:\d\d$' or p_end !~ '^\d\d:\d\d$' or p_start = p_end then raise exception 'Välj start och slut'; end if;
  if upper(bs_span(jsonb_build_object('date', p_date::text, 'start', p_start, 'end', p_end)))
     - lower(bs_span(jsonb_build_object('date', p_date::text, 'start', p_start, 'end', p_end))) <> interval '3 hours' then
    raise exception 'Ett pass är tre timmar';
  end if;
  if (select count(*) from leads where status = 'new' and ((em <> '' and lower(email) = em) or (ph is not null and phone = ph))) >= 3 then
    raise exception 'Du har redan tre förfrågningar som väntar på svar';
  end if;
  if (select count(*) from leads where created_at > now() - interval '1 day') >= 30 then
    raise exception 'Många förfrågningar just nu — försök igen imorgon';
  end if;
  id := bs_uid('l_');
  insert into leads(id, name, email, phone, date, start_t, end_t, studio, message)
  values (id, left(nm,60), nullif(left(em,120),''), ph, p_date, p_start, p_end, null, left(coalesce(p_message,''),300));
  return jsonb_build_object('ok', true);
end $$;

/* Admin godkänner: bokningen skapas, och kunden får ett mejl med tiden och en
   länk för att skapa sitt konto. När kunden gått med blir bokningen hens
   (redeem_invite, lead_id). */
create or replace function approve_lead(p_lead text, p_studio text, p_url text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare l leads; d jsonb; tok text;
begin
  if not bs_is_admin() then raise exception 'Bara admin och manager svarar på nya kunder'; end if;
  select * into l from leads where id = p_lead for update;
  if l.id is null or l.status <> 'new' then raise exception 'Förfrågan finns inte längre'; end if;
  if not bs_is_room(p_studio) then raise exception 'Välj studio'; end if;
  d := jsonb_build_object('id', bs_uid('b'), 'studio', p_studio, 'date', l.date::text, 'start', l.start_t,
    'end', l.end_t, 'who', l.name, 'title','Studiotid', 'note', coalesce(l.message,''), 'circleId','',
    'status','', 'hours', null, 'present','[]'::jsonb, 'paid', true, 'with','[]'::jsonb, 'artistId','',
    'leadId', l.id);
  if bs_clash(p_studio, bs_span(d), null) then raise exception 'Studion hann bli upptagen'; end if;
  perform bs_put_booking(d);
  tok := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 4) || '-' ||
               substr(md5(clock_timestamp()::text || random()::text), 1, 6));
  insert into invites(token, role, created_by, expires_at, max_uses, name, email, lead_id)
  values (tok, 'customer', bs_my_id(), now() + interval '30 days', 1, l.name, l.email, l.id);
  update leads set status = 'approved', booking_id = d->>'id', invite = tok, handled_by = bs_my_id() where id = l.id;
  perform bs_notify(null, l.email, 'Bokningsbekräftelse: ' || bs_when(d),
    'Hej ' || split_part(l.name,' ',1) || '! Din tid är bokad:' || E'\n\n'
    || bs_when(d) || ' · ' || bs_studio(p_studio) || E'\n\n'
    || 'Skapa ditt konto med knappen nedan för att se och ändra bokningen. Länken gäller i 30 dagar.',
    'lead-ok', 'lead-ok:' || l.id, '0', bs_access_link(p_url, tok));
  return jsonb_build_object('booking', d->>'id', 'invite', tok);
end $$;

create or replace function decline_lead(p_lead text, p_reason text default '') returns void
language plpgsql security definer set search_path = public as $$
declare l leads;
begin
  if not bs_is_admin() then raise exception 'Bara admin och manager svarar på nya kunder'; end if;
  select * into l from leads where id = p_lead for update;
  if l.id is null or l.status <> 'new' then raise exception 'Förfrågan finns inte längre'; end if;
  update leads set status = 'declined', handled_by = bs_my_id() where id = l.id;
  perform bs_notify(null, l.email, 'Tiden gick tyvärr inte',
    'Hej ' || split_part(l.name,' ',1) || '! Tyvärr kan vi inte ta tiden ' || bs_day(l.date) || ' '
    || l.start_t || '-' || l.end_t || '.' || case when coalesce(p_reason,'') <> '' then ' ' || p_reason else ' Hör av dig för en annan tid!' end,
    'lead-no', 'lead-no:' || l.id);
end $$;

/* Kund avbokar sin bokning, deltagare tar tillbaka sin förfrågan. */
/* Kunden avbokar sin tid, deltagaren sin förfrågan eller sitt godkända pass.
   Förfrågningar går alltid att ta tillbaka; ett bokat pass senast en timme innan —
   sedan får man höra av sig till sin producent (kund) eller cirkelledare (deltagare). */
create or replace function cancel_my_booking(p_booking text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); d jsonb; who text;
begin
  select data into d from records where kind='booking' and id = p_booking and not del;
  if d is null then raise exception 'Bokningen finns inte'; end if;
  /* coalesce: ett pass utan reqBy/who ger annars null, och då skulle spärren hoppas över */
  if not coalesce((me.role = 'customer' and coalesce(d->>'who','') = me.name)
       or (me.role = 'participant' and coalesce(d->>'reqBy','') = me.id and coalesce(d->>'status','') in ('request','')), false) then
    raise exception 'Det är inte din bokning';
  end if;
  if coalesce(d->>'status','') = 'done' then raise exception 'Passet är redan genomfört'; end if;
  if coalesce(d->>'status','') = '' and bs_starts(d) < now() + interval '1 hour' then
    who := case when me.role = 'customer' then coalesce(d->'with'->>0, (select name from members where id = me.producer and active))
                else d->>'who' end;
    raise exception 'Det är mindre än en timme kvar — hör av dig till %', coalesce(who, 'din producent');
  end if;
  if me.role = 'customer' and coalesce(d->>'status','') = '' then perform bs_late_penalty(p_booking, d, me.id); end if;
  return bs_put_booking(d || '{"del":true}');
end $$;

-- =====================================================================
--  RADERA EN PERSON (managern, på begäran — GDPR)
--  Kontot och inloggningen försvinner. Namnet ersätts med "Raderad person"
--  i gamla pass, men passen och cirkeltimmarna ligger kvar: de behövs för
--  rapporteringen och för de andra som var med.
-- =====================================================================
/* Själva raderingen — samma för managern (delete_member) och för den som raderar sig själv
   (delete_my_account). Intern: bara de två funktionerna anropar den. */
create or replace function bs_erase_member(m members) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t bigint := now_ms(); n int := 0; gone text := 'Raderad person';
begin
  perform set_config('bs.unlock', '1', true);     -- även låsta pass: namnet ska bort
  /* pass: bokare och medproducent */
  update records set data = data || jsonb_build_object('who', gone, 'up', t), up = t
   where kind = 'booking' and data->>'who' = m.name;
  get diagnostics n = row_count;
  update records set data = jsonb_set(data, '{with}', coalesce((select jsonb_agg(x) from jsonb_array_elements_text(data->'with') x
           where x <> m.name), '[]'::jsonb)) || jsonb_build_object('up', t), up = t
   where kind = 'booking' and data->'with' ? m.name;
  /* cirklar: ledare och medlemskap */
  update records set data = data || jsonb_build_object('leader', '', 'up', t), up = t
   where kind = 'circle' and data->>'leader' = m.name;
  update records set data = jsonb_set(data, '{members}', coalesce((select jsonb_agg(x) from jsonb_array_elements_text(data->'members') x
           where x <> m.id), '[]'::jsonb)) || jsonb_build_object('up', t), up = t
   where kind = 'circle' and data->'members' ? m.id;
  /* personligt: agenda, mål och plan tas bort; beats och galleri behåller filerna men inte namnet */
  update records set del = true, up = t, data = data || jsonb_build_object('del', true, 'up', t)
   where (kind = 'agenda' and coalesce(data->>'kind','') <> 'general' and data->>'who' = m.name)
      or (kind = 'goal' and data->>'owner' = m.id) or (kind = 'plan' and id = m.id);
  update records set data = data || jsonb_build_object('who', gone, 'up', t), up = t where kind = 'beat' and data->>'who' = m.name;
  /* allmänna agendan är gemensam: punkterna personen skrev ligger kvar, utan namnet */
  update records set data = data || jsonb_build_object('by', '', 'up', t), up = t
   where kind = 'agenda' and data->>'kind' = 'general' and data->>'by' = m.id;
  update records set data = data || jsonb_build_object('by', '', 'up', t), up = t where kind = 'media' and data->>'by' = m.id;
  delete from outbox where member_id = m.id and sent_at is null;
  delete from members where id = m.id;                       -- push_subs följer med (on delete cascade)
  if m.user_id is not null then delete from auth.users where id = m.user_id; end if;
  return jsonb_build_object('deleted', m.name, 'bookings', n);
end $$;

create or replace function delete_member(p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m members;
begin
  if not bs_is_manager() then raise exception 'Bara managern kan radera konton'; end if;
  select * into m from members where id = p_id;
  if m.id is null then raise exception 'Kontot finns inte'; end if;
  if m.id = bs_my_id() then raise exception 'Du kan inte radera ditt eget konto'; end if;
  return bs_erase_member(m);
end $$;

/* "Radera mitt konto" i profilen (Apple kräver det i appen). Den inloggade raderar sig själv,
   med samma städning som när managern raderar. Den sista managern kan inte — då finns ingen kvar
   som styr appen. */
create or replace function delete_my_account() returns jsonb
language plpgsql security definer set search_path = public as $$
declare m members := bs_me();
begin
  if m.id is null then raise exception 'Inget konto'; end if;
  if m.role::text = 'manager' and not exists (select 1 from members where role::text = 'manager' and active and id <> m.id) then
    raise exception 'Du är den enda managern — gör någon annan till manager först';
  end if;
  return bs_erase_member(m);
end $$;

/* Studionamn och öppettider — bokningssidan för nya kunder behöver dem utan inloggning. */
create or replace function studio_info() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce((select data from records where kind = 'setting' and id = 'studios' and not del), '{}'::jsonb)
$$;

-- Anonyma får bara läsa vad en inbjudan gäller. Allt annat kräver inloggning.
revoke all on function invite_info(text) from public, anon;
grant execute on function invite_info(text) to anon, authenticated;
revoke all on function studio_info() from public, anon;
grant execute on function studio_info() to anon, authenticated;
revoke all on function free_slots(date, date) from public, anon;
grant execute on function free_slots(date, date) to anon, authenticated;
revoke all on function public_request(text,text,text,date,text,text,text,text,text) from public, anon;
grant execute on function public_request(text,text,text,date,text,text,text,text,text) to anon, authenticated;
revoke all on function username_free(text) from public, anon;
grant execute on function username_free(text) to anon, authenticated;
-- inloggning med användarnamn: bara servern (edge-funktionen auth-login)
revoke all on function bs_login_lookup(text) from public, anon, authenticated;
revoke all on function bs_erase_member(members) from public, anon, authenticated;
revoke all on function bs_ccfg(text) from public, anon, authenticated;
revoke all on function bs_guard_reported() from public, anon, authenticated;
revoke all on function bs_history() from public, anon, authenticated;
revoke all on function bs_locked(text) from public, anon, authenticated;
revoke all on function bs_snapshot(text) from public, anon, authenticated;
revoke all on function check_sessions(jsonb) from public, anon;
revoke all on function report_sessions(jsonb) from public, anon;
revoke all on function report_snapshots(date, date) from public, anon;
revoke all on function unlock_session(text, text) from public, anon;
grant execute on function check_sessions(jsonb), report_sessions(jsonb), report_snapshots(date, date), unlock_session(text, text) to authenticated;
revoke all on function bs_fmt_h(numeric) from public, anon, authenticated;
revoke all on function bs_len_h(jsonb) from public, anon, authenticated;
revoke all on function bs_leader_hours(text, int, text) from public, anon, authenticated;
revoke all on function bs_circle_conflict(jsonb, text) from public, anon, authenticated;
revoke all on function bs_check_circle_session(jsonb, text, numeric) from public, anon, authenticated;
revoke all on function bs_circle_booking_fill() from public, anon, authenticated;
revoke all on function bs_circle_changed() from public, anon, authenticated;
revoke all on function circle_signup(text,text,text,text,text,text) from public;
grant execute on function circle_signup(text,text,text,text,text,text) to anon, authenticated;
revoke all on function update_circle_session(text,date,text,text) from public, anon;
revoke all on function cancel_circle_session(text) from public, anon;
revoke all on function circle_plan_check(text,jsonb,text,text) from public, anon;
revoke all on function find_duplicates(text,text,text) from public, anon;
revoke all on function add_circle_member(text,text) from public, anon;
revoke all on function place_signup(text,text,text) from public, anon;
revoke all on function reject_signup(text) from public, anon;
grant execute on function update_circle_session(text,date,text,text), cancel_circle_session(text),
  circle_plan_check(text,jsonb,text,text), find_duplicates(text,text,text), add_circle_member(text,text),
  place_signup(text,text,text), reject_signup(text) to authenticated;
revoke all on function delete_my_account() from public, anon;
grant execute on function delete_my_account() to authenticated;
revoke all on function bs_login_fail(text) from public, anon, authenticated;
revoke all on function bs_role_sv(text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function bs_login_lookup(text) to service_role;
    grant execute on function bs_login_fail(text) to service_role;
  end if;
end $$;

-- =====================================================================
--  BANDO REWARDS — poäng, belöningar, nivåer, omdömen och artist intelligence
--  Artisten är kundkontot. Tabellerna har inga policys; allt går via funktionerna
--  här, som kontrollerar vem som får vad:
--    admin (och den med behörigheten artist_intel): allt
--    producenter: avsluta egna kunders pass och skriva omdömen, se omdömen på egna pass
--    kunden: sina egna poäng, sin nivå och belöningarna — aldrig omdömen eller CRM
--    cirkelledare, deltagare, kamera: ingenting
-- =====================================================================
/* Inställningarna (setting/rewards; admin i Mer → Rewards → Poäng). Det som saknas tas från
   standardvärdena här, och objekten (bonusar, värvning) slås ihop nyckel för nyckel. */
create or replace function bs_rcfg(p_key text) returns jsonb
language sql stable security definer set search_path = public as $$
  with d as (select jsonb_build_object(
      'tiers', jsonb_build_array(jsonb_build_object('hours', 3, 'points', 100), jsonb_build_object('hours', 6, 'points', 500)),
      'activeDays', 60, 'recurringMin', 3, 'recurringWindow', 90,
      /* Bando Rewards 2.0: poäng per betald studiotimme, avdrag vid sen avbokning (inom lateHours),
         och hur länge en upplåst belöning går att använda */
      'perHour', 100, 'lateCancel', 500, 'lateHours', 24, 'expiryMonths', 12,
      /* bonusar (avstängda i 2.0 — admin kan slå på dem): välkomst, första betalda sessionen,
         och återkommande = minst recurringCount betalda sessioner samma månad */
      'bonuses', jsonb_build_object('welcome', 0, 'first', 0, 'recurring', 0, 'recurringCount', 3),
      /* värva en artist: poängen när den nya artistens första betalda session är klar */
      'referral', jsonb_build_object('enabled', true, 'points', 500, 'maxOpen', 3),
      /* kampanjer: [{id, label, from, to, multiplier}] — passets datum avgör */
      'campaigns', '[]'::jsonb)->p_key v),
  s as (select data->p_key v from records where kind = 'setting' and id = 'rewards' and not del and data ? p_key)
  select case when jsonb_typeof(d.v) = 'object' and jsonb_typeof(s.v) = 'object' then d.v || s.v else coalesce(s.v, d.v) end
    from d left join s on true
$$;
/* Ett tal eller en av/på-inställning ur ett objekt i inställningarna — ett felskrivet värde
   ger standardvärdet i stället för att stoppa avslutet av ett pass. */
create or replace function bs_rnum(p_key text, p_sub text, p_default numeric) returns numeric
language plpgsql stable security definer set search_path = public as $$
declare v numeric;
begin
  v := (bs_rcfg(p_key)->>p_sub)::numeric;
  if v is null then return p_default; end if;       -- (greatest/least hoppar över null)
  return greatest(0, least(1000000, v));
exception when others then return p_default;
end $$;
/* Ett tal direkt i inställningarna (perHour, lateCancel …), med standardvärde vid fel. */
create or replace function bs_rtop(p_key text, p_default numeric) returns numeric
language plpgsql stable security definer set search_path = public as $$
declare v numeric;
begin
  v := (bs_rcfg(p_key) #>> '{}')::numeric;
  if v is null then return p_default; end if;
  return greatest(0, least(1000000, v));
exception when others then return p_default;
end $$;
create or replace function bs_rbool(p_key text, p_sub text, p_default boolean) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  return coalesce((bs_rcfg(p_key)->>p_sub)::boolean, p_default);
exception when others then return p_default;
end $$;
/* Kampanjen som gäller ett datum (högsta faktorn om flera överlappar), eller null. */
create or replace function bs_campaign(p_date date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c jsonb; best jsonb; m numeric; all_c jsonb := bs_rcfg('campaigns');
begin
  if p_date is null or jsonb_typeof(all_c) <> 'array' then return null; end if;
  for c in select x from jsonb_array_elements(all_c) x loop
    begin
      m := round((c->>'multiplier')::numeric, 2);
      if m > 1 and m <= 10 and p_date between (c->>'from')::date and (c->>'to')::date
         and (best is null or m > (best->>'multiplier')::numeric) then
        best := jsonb_build_object('id', c->>'id', 'label', coalesce(nullif(trim(c->>'label'),''), 'Kampanj'),
                                   'from', c->>'from', 'to', c->>'to', 'multiplier', m);
      end if;
    exception when others then null;      -- en trasig rad hoppas över
    end;
  end loop;
  return best;
end $$;
create or replace function bs_mult_text(m numeric) returns text
language sql immutable as $$ select '×' || replace(trim_scale(m)::text, '.', ',') $$;
/* En bonus = en rad med en nyckel; finns nyckeln redan händer ingenting. Svarar med poängen. */
create or replace function bs_bonus(p_member text, p_ref text, p_points int, p_note text, p_booking text default null) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if p_member is null or coalesce(p_points, 0) <= 0 then return 0; end if;
  insert into points(member_id, booking_id, kind, points, note, by_id, ref)
  values (p_member, p_booking, 'bonus', p_points, left(p_note, 200), bs_my_id(), p_ref)
  on conflict (member_id, ref) where ref is not null do nothing;
  get diagnostics n = row_count;
  if n = 0 then return 0; end if;
  perform bs_update_level(p_member);
  return p_points;
end $$;
create or replace function bs_has_perm(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select bs_is_admin() or exists (select 1 from members where user_id = auth.uid() and active and p = any(perms))
$$;
/* Poängen för ett pass: perHour per betald timme (100 p → en session på 3 h ger 300 p). */
create or replace function bs_points_for(p_hours numeric) returns int
language sql stable security definer set search_path = public as $$
  select greatest(0, round(bs_rtop('perHour', 100) * greatest(0, coalesce(p_hours, 0))))::int
$$;
create or replace function bs_balance(p_member text) returns table(earned int, spent int, available int)
language sql stable security definer set search_path = public as $$
  select coalesce(sum(points) filter (where kind in ('earn','reversal','adjust','bonus')), 0)::int,
         coalesce(-sum(points) filter (where kind in ('redeem','refund')), 0)::int,
         coalesce(sum(points), 0)::int
    from points where member_id = p_member
$$;
/* Kundens pass (kundens namn står på passet). Avslutade och betalda räknas för nivåerna. */
create or replace function bs_level_stats(p_member text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'earned', (select earned from bs_balance(p_member)),
    'sessions12', count(*) filter (where (r.data->>'closed')::boolean and (r.data->>'paid')::boolean
                                     and (r.data->>'date')::date >= current_date - 365),
    'hours12', coalesce(sum(bs_len_h(r.data)) filter (where (r.data->>'closed')::boolean and (r.data->>'paid')::boolean
                                     and (r.data->>'date')::date >= current_date - 365), 0))
    from members m left join records r on r.kind = 'booking' and not r.del and lower(r.data->>'who') = lower(m.name)
                                       and coalesce(r.data->>'circleId','') = ''
   where m.id = p_member
$$;
/* Nettopoängen: allt intjänat minus avdrag (poängen löses aldrig in). */
create or replace function bs_net(p_member text) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(points), 0)::int from points where member_id = p_member
$$;
/* Nivån: den högsta som nettopoängen räcker till — eller som redan nåtts (uppnådda nivåer
   behålls, även om ett avdrag drar ner poängen). minPoints saknas = gamla kriterier (minEarned). */
create or replace function bs_member_level(p_member text) returns levels
language sql stable security definer set search_path = public as $$
  select l.* from levels l
   where l.active and (
         coalesce((l.criteria->>'minPoints')::numeric, (l.criteria->>'minEarned')::numeric, 0) <= bs_net(p_member)
      or l.rank <= coalesce((select max(h.rank) from level_history h join levels x on x.id = h.level_id where h.member_id = p_member), -1))
   order by l.rank desc limit 1
$$;
/* Belöningarna på alla nivåer upp till rangen låses upp — en gång per förmån (unique). */
create or replace function bs_unlock_rewards(p_member text, p_rank int) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into reward_unlocks(member_id, level_id, level_name, benefit_id, title, benefit, uses_total, uses_left, expires_at)
  select p_member, l.id, l.name, b->>'id', coalesce(nullif(trim(b->>'title'),''), 'Belöning'), b,
         greatest(1, coalesce((b->>'uses')::int, 1)), greatest(1, coalesce((b->>'uses')::int, 1)),
         now() + make_interval(months => greatest(1, bs_rtop('expiryMonths', 12)::int))
    from levels l, jsonb_array_elements(case when jsonb_typeof(l.benefits) = 'array' then l.benefits else '[]'::jsonb end) b
   where l.active and l.rank <= p_rank and coalesce(b->>'id','') <> '' and coalesce((b->>'active')::boolean, true)
  on conflict (member_id, benefit_id) do nothing;
  get diagnostics n = row_count;
  return n;
end $$;
/* Nivån räknas om efter varje poängändring; en ny nivå loggas, och en högre ger kunden en notis. */
create or replace function bs_update_level(p_member text) returns void
language plpgsql security definer set search_path = public as $$
declare lv levels := bs_member_level(p_member); prev level_history; n int := 0;
begin
  if lv.id is not null then n := bs_unlock_rewards(p_member, lv.rank); end if;
  select * into prev from level_history where member_id = p_member order by id desc limit 1;
  if coalesce(prev.level_id,'') is not distinct from coalesce(lv.id,'') then return; end if;
  insert into level_history(member_id, level_id, level_name, rank) values (p_member, lv.id, lv.name, lv.rank);
  if lv.id is not null and coalesce(lv.rank, 0) > coalesce(prev.rank, -1) then
    perform bs_notify(p_member, null, 'Ny nivå: ' || lv.name,
      'Grattis! Du är nu ' || lv.name || ' hos Bando.'
      || case when n > 0 then E'\n\n' || 'Du har låst upp ' || n || case when n = 1 then ' ny belöning' else ' nya belöningar' end
           || ' — se dem under Bando Rewards i BANDOHQ. De gäller i ' || bs_rtop('expiryMonths', 12)::int || ' månader.' else '' end,
      'level', 'level:' || p_member || ':' || lv.id);
  end if;
end $$;
create or replace function bs_note_text(n jsonb) returns text
language sql immutable as $$
  select trim(concat_ws('', n->>'went', n->>'created', n->>'strengths', n->>'develop', n->>'next', n->>'other'))
$$;
/* Får jag avsluta passet och skriva omdöme? Admin, kundens producent eller en producent som var med. */
create or replace function bs_may_close(d jsonb, cu members) returns boolean
language sql stable security definer set search_path = public as $$
  /* coalesce: en jämförelse med ett tomt fält blir NULL, och "if not NULL" släpper igenom */
  select coalesce(bs_is_admin() or (bs_is_crew() and (cu.producer = bs_my_id() or bs_my_id() = any(cu.producers)
                                            or coalesce(d->'with','[]'::jsonb) ? (bs_me()).name
                                            or d->>'closedBy' = (bs_me()).name)), false)
$$;

/* Efter passet: genomfört och betalt → poäng (en gång per pass; avmarkeras betalt dras de
   tillbaka). Pågår en kampanj på passets datum gångras poängen med kampanjens faktor.
   Bonusarna (första sessionen, återkommande, värva en vän) ges en gång var. Ett omdöme kan
   skrivas samtidigt. */
drop function if exists close_session(text, boolean, jsonb);
/* p_package: passet ingår i ett köpt paket (Paket BS) i stället för en enskild session (Vanlig BS) —
   statistiken räknar det automatiskt. null = som förra gången för samma artist. */
create or replace function close_session(p_booking text, p_paid boolean, p_note jsonb default null, p_package boolean default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb; cu members; pts int; net int; diff int; me members := bs_me(); cmp jsonb; note text; dd date;
        bonus int := 0; rc int; rf members; rp int;
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del for update;
  if d is null then raise exception 'Passet finns inte'; end if;
  if coalesce(d->>'circleId','') <> '' then raise exception 'Cirkelpass avslutas med närvaron'; end if;
  if coalesce(d->>'status','') <> '' then raise exception 'Passet är inte bokat'; end if;
  if bs_starts(d) > now() then raise exception 'Passet har inte börjat än'; end if;
  select * into cu from members where role::text = 'customer' and lower(name) = lower(d->>'who') limit 1;
  if cu.id is null then raise exception 'Passet är inte bokat av en kund'; end if;
  if not bs_may_close(d, cu) then raise exception 'Bara kundens producent, en producent som var med eller admin kan avsluta passet'; end if;
  dd := (d->>'date')::date;
  /* betalda timmar: extra gratistid från en belöning (freeMin) räknas inte; pass med en procentartist ger inga poäng */
  pts := case when p_paid and not coalesce((select coalesce((a.data->>'pct')::boolean, true) from records a
                                             where a.kind = 'artist' and not a.del and a.id = d->>'artistId'), false)
              then bs_points_for(bs_len_h(d) - coalesce((d->>'freeMin')::numeric, 0) / 60) else 0 end;
  note := bs_when(d);
  cmp := case when pts > 0 then bs_campaign(dd) end;
  if cmp is not null then
    pts := round(pts * (cmp->>'multiplier')::numeric)::int;
    note := note || ' · ' || (cmp->>'label') || ' ' || bs_mult_text((cmp->>'multiplier')::numeric);
  end if;
  perform pg_advisory_xact_lock(hashtext('points:' || cu.id));
  select coalesce(sum(points), 0) into net from points where booking_id = p_booking and kind in ('earn','reversal');
  diff := pts - net;
  if diff <> 0 then
    insert into points(member_id, booking_id, kind, points, note, by_id)
    values (cu.id, p_booking, case when diff > 0 then 'earn' else 'reversal' end, diff, note, me.id);
  end if;
  perform bs_put_booking(d || jsonb_build_object('closed', true, 'paid', p_paid,
    'pkg', p_paid and coalesce(p_package, (d->>'pkg')::boolean,
             (select (r.data->>'pkg')::boolean from records r where r.kind = 'booking' and not r.del and r.id <> p_booking
                and lower(r.data->>'who') = lower(cu.name) and (r.data->>'closed')::boolean and (r.data->>'paid')::boolean
              order by (r.data->>'closedAt')::bigint desc nulls last limit 1), false),
    'closedBy', coalesce(d->>'closedBy', me.name), 'closedAt', now_ms()));
  if p_note is not null and bs_note_text(p_note) <> '' then
    insert into artist_notes(member_id, booking_id, author_id, went, created, strengths, develop, next, other)
    values (cu.id, p_booking, me.id, p_note->>'went', p_note->>'created', p_note->>'strengths', p_note->>'develop', p_note->>'next', p_note->>'other');
  end if;
  if p_paid then
    bonus := bonus + bs_bonus(cu.id, 'first', bs_rnum('bonuses','first',0)::int, 'Första sessionen', p_booking);
    /* återkommande: tillräckligt många betalda sessioner samma månad — en gång per månad */
    rc := greatest(1, bs_rnum('bonuses','recurringCount',3)::int);
    if (select count(*) from records r where r.kind = 'booking' and not r.del and lower(r.data->>'who') = lower(cu.name)
          and coalesce(r.data->>'circleId','') = '' and (r.data->>'closed')::boolean and (r.data->>'paid')::boolean
          and date_trunc('month', (r.data->>'date')::date) = date_trunc('month', dd)) >= rc then
      bonus := bonus + bs_bonus(cu.id, 'recurring:' || to_char(dd, 'YYYY-MM'), bs_rnum('bonuses','recurring',0)::int,
        'Återkommande: ' || rc || ' sessioner i ' || (array['januari','februari','mars','april','maj','juni','juli','augusti',
        'september','oktober','november','december'])[extract(month from dd)::int], p_booking);
    end if;
    /* värva en vän: vännens första betalda session ger den som bjöd in poäng, och en notis */
    if cu.referred_by is not null and bs_rbool('referral','enabled',true) then
      select * into rf from members where id = cu.referred_by and role::text = 'customer' and active;
      rp := bs_bonus(rf.id, 'referral:' || cu.id, bs_rnum('referral','points',0)::int, 'Värva en vän: ' || cu.name);
      if rp > 0 then
        perform bs_notify(rf.id, null, 'Du fick ' || rp || ' poäng — tack för att du bjöd in ' || split_part(cu.name, ' ', 1),
          split_part(cu.name, ' ', 1) || ' har gjort sin första session hos Bando. Tack för att du bjöd in! Du har fått '
          || rp || ' poäng i Bando Rewards.', 'points', 'referral:' || cu.id);
      end if;
    end if;
  end if;
  perform bs_update_level(cu.id);
  return jsonb_build_object('points', pts, 'bonus', bonus, 'campaign', cmp->>'label',
    'available', (select available from bs_balance(cu.id)));
end $$;

/* Omdöme i efterhand (samma regler som när passet avslutas). */
create or replace function add_artist_note(p_booking text, p_note jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare d jsonb; cu members;
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del;
  if d is null then raise exception 'Passet finns inte'; end if;
  select * into cu from members where role::text = 'customer' and lower(name) = lower(d->>'who') limit 1;
  if cu.id is null then raise exception 'Passet är inte bokat av en kund'; end if;
  if not bs_may_close(d, cu) then raise exception 'Bara producenter som var med på passet kan skriva omdöme'; end if;
  if bs_note_text(p_note) = '' then raise exception 'Skriv något först'; end if;
  insert into artist_notes(member_id, booking_id, author_id, went, created, strengths, develop, next, other)
  values (cu.id, p_booking, bs_my_id(), p_note->>'went', p_note->>'created', p_note->>'strengths', p_note->>'develop', p_note->>'next', p_note->>'other');
end $$;

/* Omdömena om en artist som den inloggade får se: admin och artist_intel allt; producenter
   sina egna och de på pass där de var med eller är kundens producent. */
create or replace function artist_notes_for(p_member text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'at', n.created_at, 'author', a.name, 'mine', n.author_id = bs_my_id(),
      'booking', n.booking_id, 'date', r.data->>'date', 'start', r.data->>'start', 'end', r.data->>'end',
      'went', n.went, 'created', n.created, 'strengths', n.strengths, 'develop', n.develop, 'next', n.next, 'other', n.other)
      order by n.created_at desc), '[]'::jsonb)
    from artist_notes n
    left join members a on a.id = n.author_id
    left join records r on r.kind = 'booking' and r.id = n.booking_id
    left join members cu on cu.id = n.member_id
   where n.member_id = p_member and bs_is_crew()
     and (bs_has_perm('artist_intel') or n.author_id = bs_my_id() or cu.producer = bs_my_id()
          or coalesce(r.data->'with','[]'::jsonb) ? (bs_me()).name or r.data->>'closedBy' = (bs_me()).name)
$$;

/* Katalogen: belöningar (aktiva — admin ser alla), nivåer och poängtrappan. */
create or replace function rewards_catalog() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when bs_my_id() is null or not (bs_is_crew() or (bs_me()).role::text = 'customer') then null else jsonb_build_object(
    'rewards', coalesce((select jsonb_agg(to_jsonb(w) order by w.cost) from rewards w where w.active or bs_has_perm('artist_intel')), '[]'::jsonb),
    'levels', coalesce((select jsonb_agg(to_jsonb(l) order by l.rank) from levels l where l.active or bs_has_perm('artist_intel')), '[]'::jsonb),
    'tiers', bs_rcfg('tiers'), 'bonuses', bs_rcfg('bonuses'),
    'rules', jsonb_build_object('perHour', bs_rtop('perHour',100)::int, 'lateCancel', bs_rtop('lateCancel',500)::int,
                                'lateHours', bs_rtop('lateHours',24)::int, 'expiryMonths', bs_rtop('expiryMonths',12)::int),
    'referral', jsonb_build_object('enabled', bs_rbool('referral','enabled',true), 'points', bs_rnum('referral','points',0)::int,
                                   'maxOpen', bs_rnum('referral','maxOpen',3)::int),
    'campaign', bs_campaign(current_date),
    /* kunderna ser pågående och kommande kampanjer, admin alla */
    'campaigns', coalesce((select jsonb_agg(c order by c->>'from') from jsonb_array_elements(
        case when jsonb_typeof(bs_rcfg('campaigns')) = 'array' then bs_rcfg('campaigns') else '[]'::jsonb end) c
       where jsonb_typeof(c) = 'object' and (bs_has_perm('artist_intel') or coalesce(c->>'to','') >= to_char(current_date, 'YYYY-MM-DD'))), '[]'::jsonb)) end
$$;
/* Bando Rewards för en artist — artisten själv, admin och artist_intel: poängen (netto), nivån,
   förloppet till nästa nivå, alla nivåer med förmåner, upplåsta och använda belöningar,
   historiken (även avdrag) och värvningarna. */
create or replace function points_summary(p_member text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare mid text := coalesce(p_member, bs_my_id()); b record; lv levels; nx levels; net int; lo numeric; hi numeric;
begin
  if mid is null or not coalesce(mid = bs_my_id() or bs_has_perm('artist_intel'), false) then raise exception 'Inte behörig'; end if;
  select * into b from bs_balance(mid);
  net := bs_net(mid); lv := bs_member_level(mid);
  select * into nx from levels where active and rank > coalesce(lv.rank, 0) order by rank limit 1;
  lo := coalesce((lv.criteria->>'minPoints')::numeric, 0); hi := (nx.criteria->>'minPoints')::numeric;
  return jsonb_build_object('total', net, 'earned', b.earned, 'spent', 0, 'available', net,
    'level', case when lv.id is null then null else jsonb_build_object('id', lv.id, 'name', lv.name, 'rank', lv.rank, 'min', lo) end,
    'next', case when nx.id is null then null else jsonb_build_object('id', nx.id, 'name', nx.name, 'rank', nx.rank, 'min', hi) end,
    'toNext', case when hi is null then null else greatest(0, hi - net) end,
    'progress', case when hi is null then 1 else greatest(0, least(1, (net - lo) / nullif(hi - lo, 0))) end,
    'levels', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'name', l.name, 'rank', l.rank,
        'min', coalesce((l.criteria->>'minPoints')::numeric, 0), 'benefits', l.benefits,
        'reached', l.rank <= coalesce(lv.rank, 0)) order by l.rank) from levels l where l.active), '[]'::jsonb),
    'unlocks', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'benefit_id', u.benefit_id, 'title', u.title, 'benefit', u.benefit,
        'level', u.level_name, 'uses_total', u.uses_total, 'uses_left', u.uses_left, 'unlocked_at', u.unlocked_at, 'expires_at', u.expires_at,
        'expired', u.expires_at <= now(),
        'claims', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'status', c.status, 'booking', c.booking_id, 'choice', c.choice,
            'note', c.note, 'at', c.at, 'reason', c.reason) order by c.at desc) from reward_claims c where c.unlock_id = u.id), '[]'::jsonb))
        order by u.unlocked_at, u.id) from reward_unlocks u where u.member_id = mid), '[]'::jsonb),
    'history', coalesce((select jsonb_agg(jsonb_build_object('at', at, 'kind', kind, 'points', points, 'note', note, 'ref', ref) order by at desc)
                           from (select * from points where member_id = mid order by at desc limit 50) x), '[]'::jsonb),
    'redemptions', '[]'::jsonb,
    'refCode', (select ref_code from members where id = mid),
    /* värvningar: de som gått med (klar = första sessionen gav poäng) och inbjudningar som väntar */
    'friends', coalesce((select jsonb_agg(f order by f->>'at' desc) from (
        select jsonb_build_object('name', m.name, 'at', m.registered_at, 'status', case when p.id is not null then 'done' else 'joined' end,
                                  'points', p.points) f
          from members m left join points p on p.member_id = mid and p.ref = 'referral:' || m.id
         where m.referred_by = mid
        union all
        select jsonb_build_object('name', i.name, 'at', i.created_at,
                                  'status', case when i.closed or i.expires_at <= now() then 'expired' else 'waiting' end)
          from invites i where i.referrer = mid and i.uses = 0) x), '[]'::jsonb));
end $$;

/* Lös in: kunden själv, eller admin åt en kund. Poängen dras direkt. */
create or replace function redeem_reward(p_reward text, p_member text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); mid text; w rewards; bal int; rid bigint; cname text; adm members;
begin
  raise exception 'Poäng är inte pengar — belöningarna låses upp med nivåerna';
  if p_member is null then
    if me.id is null or me.role::text is distinct from 'customer' then raise exception 'Bara kunder löser in poäng'; end if;
    mid := me.id;
  else
    if not bs_is_admin() then raise exception 'Bara admin löser in åt en kund'; end if;
    mid := p_member;
  end if;
  select * into w from rewards where id = p_reward and active;
  if w.id is null then raise exception 'Belöningen finns inte'; end if;
  perform pg_advisory_xact_lock(hashtext('points:' || mid));
  select available into bal from bs_balance(mid);
  if bal < w.cost then raise exception 'För få poäng — % av %', bal, w.cost; end if;
  insert into redemptions(member_id, reward_id, title, cost, by_id) values (mid, w.id, w.title, w.cost, me.id) returning id into rid;
  insert into points(member_id, redemption_id, kind, points, note, by_id) values (mid, rid, 'redeem', -w.cost, w.title, me.id);
  cname := (select name from members where id = mid);
  for adm in select * from members where active and role::text in ('manager','admin') loop
    perform bs_notify(adm.id, null, cname || ' löste in ' || w.title, cname || ' löste in ' || w.title || ' (' || w.cost || ' poäng). Lämna ut den och markera det i BANDOHQ.',
      'reward', 'reward:' || rid || ':' || adm.id);
  end loop;
  return jsonb_build_object('redemption', rid, 'available', bal - w.cost);
end $$;
create or replace function handle_redemption(p_id bigint, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare r redemptions;
begin
  if not bs_is_admin() then raise exception 'Bara admin hanterar inlösningar'; end if;
  if p_status not in ('delivered','cancelled') then raise exception 'Ogiltig status'; end if;
  select * into r from redemptions where id = p_id for update;
  if r.id is null or r.status <> 'waiting' then raise exception 'Inlösningen är redan hanterad'; end if;
  update redemptions set status = p_status, handled_by = bs_my_id(), handled_at = now() where id = p_id;
  if p_status = 'cancelled' then
    insert into points(member_id, redemption_id, kind, points, note, by_id) values (r.member_id, r.id, 'refund', r.cost, 'Makulerad: ' || r.title, bs_my_id());
  end if;
end $$;
create or replace function pending_redemptions() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not bs_has_perm('artist_intel') then '[]'::jsonb else coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object('name', m.name) order by r.at), '[]'::jsonb) end
    from redemptions r left join members m on m.id = r.member_id where r.status = 'waiting'
$$;
create or replace function adjust_points(p_member text, p_points int, p_note text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not bs_is_admin() then raise exception 'Bara admin justerar saldon'; end if;
  if coalesce(p_points, 0) = 0 then raise exception 'Ange hur många poäng'; end if;
  if length(trim(coalesce(p_note,''))) < 3 then raise exception 'Skriv varför saldot justeras'; end if;
  if not exists (select 1 from members where id = p_member and role::text = 'customer') then raise exception 'Bara kunder har poäng'; end if;
  perform pg_advisory_xact_lock(hashtext('points:' || p_member));
  if (select available from bs_balance(p_member)) + p_points < 0 then raise exception 'Saldot kan inte bli negativt'; end if;
  insert into points(member_id, kind, points, note, by_id) values (p_member, 'adjust', p_points, left(trim(p_note), 200), bs_my_id());
  perform bs_update_level(p_member);
  return jsonb_build_object('available', (select available from bs_balance(p_member)));
end $$;

/* Belöningar och nivåer — admin. */
create or replace function save_reward(p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare rid text := coalesce(nullif(p->>'id',''), bs_uid('rw_'));
begin
  if not bs_is_admin() then raise exception 'Bara admin hanterar belöningar'; end if;
  if length(trim(coalesce(p->>'title',''))) < 2 then raise exception 'Belöningen behöver ett namn'; end if;
  if coalesce((p->>'cost')::int, 0) <= 0 then raise exception 'Poängkravet måste vara större än 0'; end if;
  insert into rewards(id, title, description, cost, active) values (rid, trim(p->>'title'), p->>'description', (p->>'cost')::int, coalesce((p->>'active')::boolean, true))
  on conflict (id) do update set title = excluded.title, description = excluded.description, cost = excluded.cost, active = excluded.active;
  return rid;
end $$;
create or replace function delete_reward(p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_is_admin() then raise exception 'Bara admin hanterar belöningar'; end if;
  delete from rewards where id = p_id;            -- inlösningarna behåller namn och poäng
end $$;
create or replace function save_level(p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare lid text := coalesce(nullif(p->>'id',''), bs_uid('lv_'));
begin
  if not bs_is_admin() then raise exception 'Bara admin hanterar nivåer'; end if;
  if length(trim(coalesce(p->>'name',''))) < 2 then raise exception 'Nivån behöver ett namn'; end if;
  if jsonb_typeof(coalesce(p->'benefits','[]'::jsonb)) <> 'array' then raise exception 'Förmånerna ska vara en lista'; end if;
  if exists (select 1 from jsonb_array_elements(coalesce(p->'benefits','[]'::jsonb)) b where coalesce(trim(b->>'id'),'') = '' or coalesce(trim(b->>'title'),'') = '') then
    raise exception 'Varje förmån behöver ett namn';
  end if;
  insert into levels(id, name, rank, criteria, perks, active, benefits)
  values (lid, trim(p->>'name'), coalesce((p->>'rank')::int, 0), coalesce(p->'criteria','{}'::jsonb), p->>'perks', coalesce((p->>'active')::boolean, true),
          coalesce(p->'benefits','[]'::jsonb))
  on conflict (id) do update set name = excluded.name, rank = excluded.rank, criteria = excluded.criteria, perks = excluded.perks,
    active = excluded.active, benefits = excluded.benefits;
  return lid;
end $$;
create or replace function delete_level(p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_is_admin() then raise exception 'Bara admin hanterar nivåer'; end if;
  delete from levels where id = p_id;
end $$;
/* Nivåerna i Bando Rewards 2.0: sex nivåer med belöningar. De fyra första exempelnivåerna
   (Member–Platinum) tas bort; level_history behåller deras namn. Nivåer admin ändrat skrivs
   aldrig över (on conflict do nothing). */
delete from levels where id in ('lv_member','lv_silver','lv_gold','lv_platinum');
insert into levels(id, name, rank, criteria, perks, benefits) values
      ('lv_access', 'Bando Access', 1, '{"minPoints":3500}', null, '[{"id": "access-pkg20", "title": "20 % rabatt på ett sessionspaket med minst 4 sessions", "kind": "discount", "pct": 20, "scope": "package", "minSessions": 4, "uses": 1}]'::jsonb),
      ('lv_rising', 'Bando Rising', 2, '{"minPoints":7000}', null, '[{"id": "rising-extra30", "title": "30 minuter extra studiotid på 3 sessions", "kind": "extra_time", "minutes": 30, "scope": "session", "uses": 3}, {"id": "rising-mix25", "title": "25 % rabatt på mix & master för en låt", "kind": "discount", "pct": 25, "scope": "mixmaster", "uses": 1}]'::jsonb),
      ('lv_verified', 'Bando Verified', 3, '{"minPoints":10000}', null, '[{"id": "verified-extra60", "title": "1 timme extra studiotid på 3 sessions", "kind": "extra_time", "minutes": 60, "scope": "session", "uses": 3}, {"id": "verified-media25", "title": "25 % rabatt på valfri foto-/videotjänst eller ett beat", "kind": "discount", "pct": 25, "scope": "media", "uses": 1}]'::jsonb),
      ('lv_pro', 'Bando Pro', 4, '{"minPoints":15000}', null, '[{"id": "pro-pkg30", "title": "30 % rabatt på ett sessionspaket med minst 4 sessions", "kind": "discount", "pct": 30, "scope": "package", "minSessions": 4, "uses": 1}, {"id": "pro-clip", "title": "Ett kostnadsfritt kort TikTok-/studioklipp från befintligt material", "kind": "free", "scope": "clip", "uses": 1}]'::jsonb),
      ('lv_elite', 'Bando Elite', 5, '{"minPoints":20000}', null, '[{"id": "elite-pkg40", "title": "40 % rabatt på ett paket med minst 3 sessions", "kind": "discount", "pct": 40, "scope": "package", "minSessions": 3, "uses": 1}, {"id": "elite-extra60", "title": "1 extra studiotimme på en session", "kind": "extra_time", "minutes": 60, "scope": "session", "uses": 1}, {"id": "elite-choice", "title": "Valfri bonus", "kind": "choice", "uses": 1, "options": [{"id": "media35", "title": "35 % rabatt på foto/video"}, {"id": "mix50", "title": "50 % rabatt på mix/master för en låt"}, {"id": "clip", "title": "Ett TikTok-klipp med artistens ljud"}]}]'::jsonb),
      ('lv_legacy', 'Bando Legacy', 6, '{"minPoints":30000}', null, '[{"id": "legacy-release50", "title": "50 % rabatt på ett komplett släppaket — beat, mix/master, foto, video och TikTok-marknadsföring", "kind": "discount", "pct": 50, "scope": "release", "capKr": 5000, "uses": 1, "note": "Rabattak 5 000 kr. Externa kostnader och annonsbudget ingår inte."}, {"id": "legacy-sessions50", "title": "50 % rabatt på upp till 3 sessions under 20 dagar", "kind": "discount", "pct": 50, "scope": "session", "uses": 3, "windowDays": 20}]'::jsonb)
on conflict (id) do nothing;

/* Intern uppföljning per artist. */
create or replace function save_artist_crm(p_member text, p jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_has_perm('artist_intel') then raise exception 'Inte behörig'; end if;
  insert into artist_crm(member_id, projects, goals, followup, followup_note, updated_by, updated_at)
  values (p_member, p->>'projects', p->>'goals', nullif(p->>'followup','')::date, p->>'followup_note', bs_my_id(), now())
  on conflict (member_id) do update set projects = excluded.projects, goals = excluded.goals, followup = excluded.followup,
    followup_note = excluded.followup_note, updated_by = excluded.updated_by, updated_at = now();
end $$;
create or replace function set_member_perms(p_member text, p_perms jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_is_admin() then raise exception 'Bara admin delar ut behörigheter'; end if;
  update members set perms = array(select jsonb_array_elements_text(coalesce(p_perms,'[]'::jsonb))) where id = p_member;
end $$;

/* Artist Intelligence: en rad per kund med aktivitet, nivå, poäng och uppföljning. */
create or replace function artist_intel() returns jsonb
language sql stable security definer set search_path = public as $$
  with cu as (select * from members where role::text = 'customer' and active),
  bk as (select m.id mid, r.data d from cu m join records r on r.kind = 'booking' and not r.del
           and lower(r.data->>'who') = lower(m.name) and coalesce(r.data->>'circleId','') = ''
           and coalesce(r.data->>'status','') not in ('request','declined'))
  select case when not bs_has_perm('artist_intel') then '[]'::jsonb else coalesce(jsonb_agg(row order by row->>'name'), '[]'::jsonb) end
  from (select jsonb_build_object(
      'id', m.id, 'name', m.name, 'email', m.email, 'phone', m.phone,
      'producer', (select name from members where id = m.producer),
      'bookings', (select count(*) from bk where bk.mid = m.id and (bk.d->>'date')::date <= current_date),
      'hours', coalesce((select sum(bs_len_h(bk.d)) from bk where bk.mid = m.id and (bk.d->>'date')::date <= current_date), 0),
      'last', (select max(bk.d->>'date') from bk where bk.mid = m.id and (bk.d->>'date')::date <= current_date),
      'next', (select min(bk.d->>'date') from bk where bk.mid = m.id and (bk.d->>'date')::date > current_date),
      'months', (select jsonb_agg(coalesce((select count(*) from bk where bk.mid = m.id
                   and date_trunc('month', (bk.d->>'date')::date) = date_trunc('month', current_date) - make_interval(months => g)), 0) order by g desc)
                 from generate_series(0, 5) g),
      'recent', (select count(*) from bk where bk.mid = m.id and (bk.d->>'date')::date between current_date - (bs_rcfg('recurringWindow'))::text::int and current_date),
      'producers', (select coalesce(jsonb_agg(distinct p), '[]'::jsonb) from (
          select jsonb_array_elements_text(coalesce(bk.d->'with','[]'::jsonb)) p from bk where bk.mid = m.id
          union select bk.d->>'closedBy' from bk where bk.mid = m.id and bk.d->>'closedBy' is not null
          union select name from members where id = m.producer
          union select name from members where id = any(m.producers)) x where p is not null),
      'available', (select available from bs_balance(m.id)), 'earned', (select earned from bs_balance(m.id)),
      'level', (select name from bs_member_level(m.id)),
      'notes', (select count(*) from artist_notes n where n.member_id = m.id),
      'crm', (select to_jsonb(c) - 'member_id' from artist_crm c where c.member_id = m.id),
      'status', case
         when (select count(*) from bk where bk.mid = m.id and (bk.d->>'date')::date <= current_date) <= 1 then 'ny'
         when not exists (select 1 from bk where bk.mid = m.id and (bk.d->>'date')::date between current_date - (bs_rcfg('activeDays'))::text::int and current_date + 365) then 'inaktiv'
         when (select count(*) from bk where bk.mid = m.id and (bk.d->>'date')::date between current_date - (bs_rcfg('recurringWindow'))::text::int and current_date)
              >= (bs_rcfg('recurringMin'))::text::int then 'återkommande'
         else 'aktiv' end) as row
    from cu m) x
$$;

revoke all on function bs_rcfg(text) from public, anon, authenticated;
revoke all on function bs_rnum(text, text, numeric), bs_rbool(text, text, boolean), bs_campaign(date), bs_mult_text(numeric),
  bs_bonus(text, text, int, text, text) from public, anon, authenticated;
revoke all on function bs_points_for(numeric) from public, anon, authenticated;
revoke all on function bs_balance(text) from public, anon, authenticated;
revoke all on function bs_level_stats(text) from public, anon, authenticated;
revoke all on function bs_member_level(text) from public, anon, authenticated;
revoke all on function bs_update_level(text) from public, anon, authenticated;
revoke all on function bs_note_text(jsonb) from public, anon, authenticated;
revoke all on function bs_may_close(jsonb, members) from public, anon, authenticated;
revoke all on function bs_has_perm(text) from public, anon, authenticated;
-- ---------------------------------------------------------------------
--  BANDO REWARDS 2.0: avdrag, uttag av belöningar, värvningskod och statistik
-- ---------------------------------------------------------------------
/* Sen avbokning: ett bokat kundpass som avbokas inom lateHours före start ger −lateCancel
   (en gång per pass — nyckeln). Intern: cancel_my_booking och late_cancel. */
create or replace function bs_late_penalty(p_booking text, d jsonb, p_by text) returns int
language plpgsql security definer set search_path = public as $$
declare cu members; pts int := bs_rtop('lateCancel', 500)::int; n int;
begin
  if d is null or coalesce(d->>'circleId','') <> '' or coalesce(d->>'type','') = 'meeting' or pts <= 0 then return 0; end if;
  if bs_starts(d) is null or bs_starts(d) <= now() or bs_starts(d) > now() + make_interval(hours => bs_rtop('lateHours', 24)::int) then return 0; end if;
  select * into cu from members where role::text = 'customer' and lower(name) = lower(d->>'who') limit 1;
  if cu.id is null then return 0; end if;
  insert into points(member_id, booking_id, kind, points, note, by_id, ref)
  values (cu.id, p_booking, 'penalty', -pts, 'Sen avbokning: ' || bs_when(d), p_by, 'late:' || p_booking)
  on conflict (member_id, ref) where ref is not null do nothing;
  get diagnostics n = row_count;
  if n = 0 then return 0; end if;
  perform bs_update_level(cu.id);
  if p_by is distinct from cu.id then
    perform bs_notify(cu.id, null, 'Sen avbokning: −' || pts || ' poäng',
      'Din session ' || bs_when(d) || ' avbokades mindre än ' || bs_rtop('lateHours', 24)::int || ' timmar innan. Det ger −' || pts
      || ' poäng i Bando Rewards.', 'points', 'late:' || p_booking);
  end if;
  return pts;
end $$;
/* Crewet tar bort ett kundpass och kryssar i "sen avbokning från kunden". */
create or replace function late_cancel(p_booking text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb; cu members;
begin
  select data into d from records where kind = 'booking' and id = p_booking;
  if d is null then raise exception 'Passet finns inte'; end if;
  select * into cu from members where role::text = 'customer' and lower(name) = lower(d->>'who') limit 1;
  if cu.id is null then raise exception 'Passet är inte bokat av en kund'; end if;
  if not coalesce(bs_is_admin() or (bs_is_crew() and bs_may_close(d, cu)), false) then raise exception 'Bara kundens producent eller admin'; end if;
  return jsonb_build_object('points', -bs_late_penalty(p_booking, d, bs_my_id()));
end $$;

/* Använd en belöning: kunden väljer pass (när förmånen gäller ett pass) eller skriver vad den gäller.
   Belöningar kombineras inte — högst ett uttag per pass. Admin godkänner (handle_claim). */
create or replace function claim_reward(p_unlock bigint, p_booking text default null, p_choice text default null, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); u reward_unlocks; b jsonb; d jsonb; waiting int; first_d date; cid bigint; adm record;
        needs boolean; note text := left(nullif(trim(coalesce(p_note,'')),''), 400); bk text := nullif(trim(coalesce(p_booking,'')),'');
begin
  if me.id is null or me.role::text is distinct from 'customer' then raise exception 'Bara artister använder belöningar'; end if;
  select * into u from reward_unlocks where id = p_unlock and member_id = me.id for update;
  if u.id is null then raise exception 'Belöningen finns inte'; end if;
  if u.expires_at <= now() then raise exception 'Belöningen har gått ut'; end if;
  select count(*) into waiting from reward_claims where unlock_id = u.id and status = 'waiting';
  if u.uses_left - waiting <= 0 then raise exception 'Belöningen är redan använd'; end if;
  b := u.benefit;
  needs := b->>'kind' = 'extra_time' or b->>'scope' = 'session';
  if needs and bk is null then raise exception 'Välj vilket pass belöningen gäller'; end if;
  if bk is not null then
    select data into d from records where kind = 'booking' and id = bk and not del;
    if d is null or lower(coalesce(d->>'who','')) <> lower(me.name) or coalesce(d->>'status','') <> '' then raise exception 'Välj ett av dina bokade pass'; end if;
    if bs_starts(d) <= now() then raise exception 'Passet har redan börjat'; end if;
    if exists (select 1 from reward_claims where booking_id = bk and status <> 'declined') then
      raise exception 'Passet har redan en belöning — belöningar kan inte kombineras';
    end if;
    /* "under 20 dagar": alla pass inom windowDays från det första */
    if coalesce((b->>'windowDays')::int, 0) > 0 then
      select min((r.data->>'date')::date) into first_d from reward_claims c join records r on r.kind = 'booking' and r.id = c.booking_id
       where c.unlock_id = u.id and c.status <> 'declined';
      if first_d is not null and abs((d->>'date')::date - first_d) > (b->>'windowDays')::int then
        raise exception 'Passen ska ligga inom % dagar från det första', (b->>'windowDays')::int;
      end if;
    end if;
  end if;
  if b->>'kind' = 'choice' and not exists (select 1 from jsonb_array_elements(coalesce(b->'options','[]'::jsonb)) o where o->>'id' = p_choice) then
    raise exception 'Välj din bonus';
  end if;
  if not needs and b->>'kind' <> 'choice' and note is null then raise exception 'Skriv vad du vill använda belöningen till'; end if;
  insert into reward_claims(unlock_id, member_id, benefit_id, title, level_name, booking_id, choice, note, minutes)
  values (u.id, me.id, u.benefit_id, u.title, u.level_name, bk, case when b->>'kind' = 'choice' then p_choice end, note,
          case when b->>'kind' = 'extra_time' then greatest(0, coalesce((b->>'minutes')::int, 0)) else 0 end)
  returning id into cid;
  for adm in select id from members where active and role::text in ('manager','admin') loop
    perform bs_notify(adm.id, null, me.name || ' vill använda ' || u.title,
      me.name || ' (' || coalesce(u.level_name,'') || ') vill använda belöningen "' || u.title || '"'
      || coalesce(' till passet ' || bs_when(d), '') || coalesce('. ' || note, '') || '. Godkänn under Rewards → Uttag.',
      'reward', 'claim:' || cid || ':' || adm.id);
  end loop;
  return jsonb_build_object('claim', cid);
end $$;

/* Admin godkänner eller nekar ett uttag. Extra tid förlänger passet om studion är ledig efteråt
   (gratistiden ger inga poäng — freeMin). value_kr = vad förmånen kostar Bando, för statistiken. */
create or replace function handle_claim(p_id bigint, p_approve boolean, p_value_kr numeric default 0, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c reward_claims; u reward_unlocks; d jsonb; ne text; sp tsrange; cap numeric; v numeric := greatest(0, coalesce(p_value_kr, 0));
begin
  if not coalesce(bs_is_admin(), false) then raise exception 'Bara admin godkänner belöningar'; end if;
  select * into c from reward_claims where id = p_id for update;
  if c.id is null or c.status <> 'waiting' then raise exception 'Uttaget är redan hanterat'; end if;
  select * into u from reward_unlocks where id = c.unlock_id for update;
  if not coalesce(p_approve, false) then
    update reward_claims set status = 'declined', reason = left(nullif(trim(coalesce(p_reason,'')),''), 300), handled_by = bs_my_id(), handled_at = now() where id = p_id;
    perform bs_notify(c.member_id, null, 'Belöningen kunde inte användas', 'Din begäran att använda "' || c.title || '" gick inte igenom'
      || coalesce(': ' || nullif(trim(coalesce(p_reason,'')),''), '') || '. Belöningen finns kvar att använda.', 'points', 'claim-no:' || p_id);
    return jsonb_build_object('status', 'declined');
  end if;
  if u.uses_left <= 0 then raise exception 'Belöningen är redan använd'; end if;
  if u.expires_at <= now() then raise exception 'Belöningen har gått ut'; end if;
  cap := (u.benefit->>'capKr')::numeric;
  if cap is not null and v > cap then raise exception 'Värdet är över taket på % kr', cap; end if;
  if c.minutes > 0 then
    select data into d from records where kind = 'booking' and id = c.booking_id and not del for update;
    if d is null or coalesce(d->>'status','') <> '' then raise exception 'Passet finns inte längre'; end if;
    ne := to_char((d->>'end')::time + make_interval(mins => c.minutes), 'HH24:MI');
    sp := tsrange(upper(bs_span(d)), upper(bs_span(d)) + make_interval(mins => c.minutes));
    if bs_clash(d->>'studio', sp, c.booking_id) then raise exception 'Studion är upptagen efter passet — den extra tiden går inte att lägga till'; end if;
    perform bs_put_booking(d || jsonb_build_object('end', ne, 'freeMin', coalesce((d->>'freeMin')::int, 0) + c.minutes));
  end if;
  update reward_unlocks set uses_left = uses_left - 1 where id = u.id;
  update reward_claims set status = 'approved', value_kr = v, handled_by = bs_my_id(), handled_at = now() where id = p_id;
  perform bs_notify(c.member_id, null, 'Belöningen är godkänd: ' || c.title,
    'Din belöning "' || c.title || '" är godkänd' || case when c.minutes > 0 then ' — passet ' || bs_when(d) || ' är förlängt med ' || c.minutes || ' minuter' else '' end || '.',
    'points', 'claim-ok:' || p_id);
  return jsonb_build_object('status', 'approved');
end $$;

/* Uttagen som väntar (admin), med kundens namn och passet. */
create or replace function pending_claims() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not coalesce(bs_is_admin(), false) then '[]'::jsonb else coalesce(jsonb_agg(to_jsonb(c) || jsonb_build_object('name', m.name,
      'benefit', u.benefit, 'uses_left', u.uses_left, 'booking', case when r.id is null then null else r.data end) order by c.at), '[]'::jsonb) end
    from reward_claims c join members m on m.id = c.member_id join reward_unlocks u on u.id = c.unlock_id
    left join records r on r.kind = 'booking' and r.id = c.booking_id
   where c.status = 'waiting'
$$;

/* Kundens personliga värvningskod (skapas första gången). Länken: bandohq.se/access?ref=KOD */
create or replace function my_ref_code() returns text
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); code text; i int := 0;
begin
  if me.id is null or me.role::text is distinct from 'customer' then raise exception 'Bara artister har en värvningslänk'; end if;
  if me.ref_code is not null then return me.ref_code; end if;
  loop
    code := upper(substr(md5(random()::text || clock_timestamp()::text || me.id), 1, 6));
    exit when length(code) = 6 and not exists (select 1 from members where ref_code = code);
    i := i + 1; if i > 20 then raise exception 'Försök igen'; end if;
  end loop;
  perform set_config('bs.link', '1', true);
  update members set ref_code = code where id = me.id;
  perform set_config('bs.link', '', true);
  return code;
end $$;

/* Vem som värvat vem, och bonusen som betalats (admin). */
create or replace function referrals_admin() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not coalesce(bs_is_admin() or bs_has_perm('artist_intel'), false) then '[]'::jsonb else
    coalesce(jsonb_agg(jsonb_build_object('member', m.id, 'name', m.name, 'joined', m.registered_at,
      'referrer', r.id, 'referrer_name', r.name, 'points', p.points, 'paid_at', p.at) order by m.registered_at desc nulls last), '[]'::jsonb) end
    from members m join members r on r.id = m.referred_by
    left join points p on p.member_id = r.id and p.ref = 'referral:' || m.id
$$;

/* Lönsamheten i en period (admin): kunderna per nivå, poäng, sessioner, värvningar, intäkter och
   vad belöningarna kostat — totalt, per nivå och per förmån. Intäkt = passets eget pris, annars timmar × pris (setting/rates). */
create or replace function rewards_stats(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare rates jsonb := (select data from records where kind = 'setting' and id = 'rates' and not del);
        f date := coalesce(p_from, current_date - 30); t date := coalesce(p_to, current_date); res jsonb;
begin
  if not coalesce(bs_is_admin() or bs_has_perm('artist_intel'), false) then raise exception 'Inte behörig'; end if;
  with cust as (select m.id, m.name, (bs_member_level(m.id)).name lvl, (bs_member_level(m.id)).rank rnk
                  from members m where m.role::text = 'customer' and m.active),
  bk as (select r.id, r.data d, bs_len_h(r.data) h, coalesce((r.data->>'pkg')::boolean, false) pkg,
                coalesce((rates->'per'->>(r.data->>'who'))::numeric, (rates->>'default')::numeric, 0) rate
           from records r join cust c on lower(c.name) = lower(r.data->>'who')
          where r.kind = 'booking' and not r.del and coalesce(r.data->>'circleId','') = ''
            and (r.data->>'closed')::boolean and (r.data->>'paid')::boolean
            and (r.data->>'date')::date between f and t),
  cl as (select c.*, u.level_name lv from reward_claims c join reward_unlocks u on u.id = c.unlock_id
          where c.status = 'approved' and c.handled_at::date between f and t)
  select jsonb_build_object('from', f, 'to', t,
    'levels', coalesce((select jsonb_agg(jsonb_build_object('name', coalesce(lvl, 'Ingen nivå än'), 'rank', coalesce(rnk, 0), 'n', n) order by coalesce(rnk, 0))
                        from (select lvl, rnk, count(*) n from cust group by lvl, rnk) x), '[]'::jsonb),
    'customers', (select count(*) from cust),
    'earned', coalesce((select sum(points) from points where points > 0 and kind in ('earn','bonus','adjust') and at::date between f and t), 0),
    'penalties', coalesce((select -sum(points) from points where kind = 'penalty' and at::date between f and t), 0),
    'bs', (select count(*) from bk where not pkg), 'pkgBs', (select count(*) from bk where pkg),
    'hours', coalesce((select sum(h - coalesce((d->>'freeMin')::numeric, 0) / 60) from bk), 0),
    /* passets eget pris (satt i bokningen) när det finns, annars betalda timmar × timpris */
    'revenue', round(coalesce((select sum(case when jsonb_typeof(d->'price') = 'number' then (d->>'price')::numeric
                                          else (h - coalesce((d->>'freeMin')::numeric, 0) / 60) * rate end) from bk), 0)),
    'referrals', (select count(*) from members where referred_by is not null and registered_at::date between f and t),
    'referralPoints', coalesce((select sum(points) from points where ref like 'referral:%' and at::date between f and t), 0),
    'claims', (select count(*) from cl), 'discount', round(coalesce((select sum(value_kr) from cl), 0)),
    'discountByLevel', coalesce((select jsonb_agg(jsonb_build_object('name', lv, 'kr', round(kr), 'n', n) order by kr desc)
                                 from (select coalesce(lv, '—') lv, sum(value_kr) kr, count(*) n from cl group by lv) x), '[]'::jsonb),
    'topRewards', coalesce((select jsonb_agg(jsonb_build_object('title', title, 'n', n, 'kr', round(kr)) order by n desc, kr desc)
                            from (select title, count(*) n, sum(value_kr) kr from cl group by title order by count(*) desc, sum(value_kr) desc limit 10) x), '[]'::jsonb),
    'waiting', (select count(*) from reward_claims where status = 'waiting'))
  into res;
  return res;
end $$;

revoke all on function bs_late_penalty(text, jsonb, text), bs_unlock_rewards(text, int), bs_net(text), bs_rtop(text, numeric) from public, anon, authenticated;
revoke all on function late_cancel(text), claim_reward(bigint, text, text, text), handle_claim(bigint, boolean, numeric, text), pending_claims(),
  my_ref_code(), referrals_admin(), rewards_stats(date, date) from public, anon;
grant execute on function late_cancel(text), claim_reward(bigint, text, text, text), handle_claim(bigint, boolean, numeric, text), pending_claims(),
  my_ref_code(), referrals_admin(), rewards_stats(date, date) to authenticated;

revoke all on function close_session(text, boolean, jsonb, boolean), add_artist_note(text, jsonb), artist_notes_for(text), rewards_catalog(),
  points_summary(text), redeem_reward(text, text), handle_redemption(bigint, text), pending_redemptions(), adjust_points(text, int, text),
  save_reward(jsonb), delete_reward(text), save_level(jsonb), delete_level(text), save_artist_crm(text, jsonb),
  set_member_perms(text, jsonb), artist_intel() from public, anon;
grant execute on function close_session(text, boolean, jsonb, boolean), add_artist_note(text, jsonb), artist_notes_for(text), rewards_catalog(),
  points_summary(text), redeem_reward(text, text), handle_redemption(bigint, text), pending_redemptions(), adjust_points(text, int, text),
  save_reward(jsonb), delete_reward(text), save_level(jsonb), delete_level(text), save_artist_crm(text, jsonb),
  set_member_perms(text, jsonb), artist_intel() to authenticated;

/* Välkomstbonusen även till kunderna som registrerade sig innan den fanns (en gång — nyckeln). */
do $$ declare m record; begin
  for m in select id from members mm where role::text = 'customer' and active and consent_at is not null
              and exists (select 1 from member_pnr x where x.member_id = mm.id) loop
    perform bs_bonus(m.id, 'welcome', bs_rnum('bonuses','welcome',0)::int, 'Välkomstbonus');
  end loop;
end $$;

-- =====================================================================
--  BANDO HQ ACCESS — registreringen bakom QR-koden (bandohq.se/access)
--  Den som registrerar sig blir kund OCH cirkeldeltagare: bokar studiotid som
--  kunder gör och placeras av admin i en studiocirkel. Personnumret behövs för
--  rapporteringen av studiecirklarna till studieförbundet. Det lagras krypterat
--  (member_pnr), syns bara för admin och då maskerat; varje visning loggas.
-- =====================================================================
/* Inriktningar, förmåner och tjänstepriser. Admin ändrar dem i appen (Mer → Rewards →
   Access); det som saknas i setting/access tas härifrån. */
create or replace function bs_access_default() returns jsonb
language sql immutable as $$
  select jsonb_build_object(
    'interests', jsonb_build_array(
      jsonb_build_object('id','songwriting','label','Låtskrivning & textförfattande','subject','Musikproduktion'),
      jsonb_build_object('id','rap','label','Rap, flow & delivery','subject','Artistutveckling'),
      jsonb_build_object('id','vocals','label','Sång & vokalteknik','subject','Artistutveckling'),
      jsonb_build_object('id','production','label','Musikproduktion & beatmaking','subject','Musikproduktion'),
      jsonb_build_object('id','recording','label','Inspelning & studioteknik','subject','Musikproduktion'),
      jsonb_build_object('id','mixing','label','Mixning & mastering','subject','Musikproduktion'),
      jsonb_build_object('id','artistdev','label','Artistutveckling & sound','subject','Artistutveckling'),
      jsonb_build_object('id','performance','label','Scennärvaro & performance','subject','Artistutveckling'),
      jsonb_build_object('id','content','label','Content & sociala medier','subject','Marknadsföring'),
      jsonb_build_object('id','film','label','Foto, film & musikvideo','subject','Foto och film'),
      jsonb_build_object('id','marketing','label','Marknadsföring & release','subject','Marknadsföring'),
      jsonb_build_object('id','industry','label','A&R, management & musikbranschen','subject','Management')),
    'perks', jsonb_build_array(
      jsonb_build_object('title','Studiobokningar','text','Boka sessions smidigt och till förmånliga priser.'),
      jsonb_build_object('title','Rabatter på tjänster','text','Ta del av bättre priser på mix & master, foto, musikvideo, content och marknadsföring.'),
      jsonb_build_object('title','Kreativa samarbeten','text','Få tillgång till erbjudanden från producenter, filmare och andra kreatörer inom Bandos nätverk.'),
      jsonb_build_object('title','Strategi & artistutveckling','text','Få vägledning kring din musik, dina projekt och kommande releaser.'),
      jsonb_build_object('title','A&R-feedback','text','Möjlighet att skicka in musik för professionell feedback, även från A&R-kontakter på stora skivbolag.'),
      jsonb_build_object('title','Merch & egna projekt','text','Få hjälp med att utveckla och producera egna kläder, merchandise och kreativa produkter.')),
    /* studiopaketen — Bandos prislista (2026-10): 1 session = 3 timmar */
    'packages', (select jsonb_agg(jsonb_build_object('sessions', n, 'hours', n * 3, 'price', p) order by n)
                   from unnest(array[1500,2200,2900,3800,4500,5200,5800,6500]) with ordinality x(p, n)),
    'notes', jsonb_build_array('1 session är 3 timmar.',
      '2 st mix & mastering ingår vid paketköp över 8 sessions (ordinarie pris 1 500 kr/låt).'),
    /* tjänstepriserna: price = ordinarie, access = med Bando HQ Access (null = fråga oss) */
    'services', jsonb_build_array(
      jsonb_build_object('id','mix','name','Mix & master','price',1500,'access',null,'unit','per låt'),
      jsonb_build_object('id','photo','name','Foto','price',null,'access',null,'unit',''),
      jsonb_build_object('id','video','name','Musikvideo','price',null,'access',null,'unit',''),
      jsonb_build_object('id','content','name','Content','price',null,'access',null,'unit',''),
      jsonb_build_object('id','marketing','name','Marknadsföring','price',null,'access',null,'unit','')))
$$;
create or replace function bs_acfg() returns jsonb
language sql stable security definer set search_path = public as $$
  select bs_access_default() || coalesce((select jsonb_strip_nulls(jsonb_build_object(
           'interests', data->'interests', 'perks', data->'perks', 'services', data->'services',
           'packages', data->'packages', 'notes', data->'notes'))
         from records where kind = 'setting' and id = 'access' and not del), '{}'::jsonb)
$$;
/* Inriktningarna som går att välja (dolda ligger kvar för dem som redan valt dem). */
create or replace function bs_interest_ids() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(i->>'id'), '{}') from jsonb_array_elements(bs_acfg()->'interests') i
   where not coalesce((i->>'off')::boolean, false)
$$;

/* Registreringssidan: inriktningar och förmåner. Inga priser — de syns inloggad. */
create or replace function access_info() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'interests', coalesce((select jsonb_agg(jsonb_build_object('id', i->>'id', 'label', i->>'label')) from jsonb_array_elements(bs_acfg()->'interests') i
                            where not coalesce((i->>'off')::boolean, false)), '[]'::jsonb),
    'perks', bs_acfg()->'perks')
$$;

/* Nyckeln: Supabase Vault (skapas på servern första gången och lämnar den aldrig).
   Utan Vault (testerna) ligger den i bs_secrets. */
create or replace function bs_pnr_key() returns text
language plpgsql stable security definer set search_path = public as $$
declare k text;
begin
  if to_regclass('vault.decrypted_secrets') is not null then
    execute 'select decrypted_secret from vault.decrypted_secrets where name = ''bandohq_pnr'' limit 1' into k;
  end if;
  if k is null then select value into k from bs_secrets where name = 'pnr_key'; end if;
  if k is null or length(k) < 32 then raise exception 'Personnummernyckeln saknas — kör db/03-funktioner.sql igen'; end if;
  return k;
end $$;
do $$ begin
  if to_regclass('vault.secrets') is not null then
    if not exists (select 1 from vault.secrets where name = 'bandohq_pnr') then
      perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'bandohq_pnr', 'BANDOHQ: nyckeln till personnumren');
    end if;
  elsif not exists (select 1 from bs_secrets where name = 'pnr_key') then
    insert into bs_secrets(name, value) values ('pnr_key', encode(extensions.gen_random_bytes(32), 'hex'));
  end if;
end $$;

/* "19900101-1234", "900101-1234", "199001011234" → "199001011234", eller null om det inte
   är ett giltigt personnummer (datum och kontrollsiffra). Samordningsnummer (dag + 60) går. */
create or replace function bs_pnr(p text) returns text
language plpgsql stable as $$
declare raw text := regexp_replace(coalesce(p,''), '[\s]', '', 'g'); d text; full_ text; y int; mo int; dd int; s int := 0; k int; x int;
begin
  if raw !~ '^(\d{6}|\d{8})[-+]?\d{4}$' then return null; end if;
  d := regexp_replace(raw, '[-+]', '', 'g');
  if length(d) = 10 then
    /* sekelskiftet: '+' betyder 100 år eller äldre, annars det senaste sekel som inte ligger i framtiden */
    y := substr(d,1,2)::int;
    full_ := (case when y > extract(year from current_date)::int % 100 then 19 else 20 end
              - case when raw like '%+%' then 1 else 0 end)::text || d;
  else full_ := d; end if;
  y := substr(full_,1,4)::int; mo := substr(full_,5,2)::int; dd := substr(full_,7,2)::int;
  if dd > 60 then dd := dd - 60; end if;
  if mo < 1 or mo > 12 or dd < 1 then return null; end if;
  begin
    if make_date(y, mo, dd) > current_date or y < extract(year from current_date)::int - 120 then return null; end if;
  exception when others then return null; end;
  for k in 3..12 loop
    x := substr(full_, k, 1)::int * case when k % 2 = 1 then 2 else 1 end;
    s := s + x / 10 + x % 10;
  end loop;
  if s % 10 <> 0 then return null; end if;
  return full_;
end $$;
create or replace function bs_pnr_hash(p12 text) returns text
language sql stable security definer set search_path = public as $$
  select encode(extensions.hmac(p12, bs_pnr_key(), 'sha256'), 'hex')
$$;
create or replace function bs_put_pnr(p_member text, p12 text) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into member_pnr(member_id, pnr_enc, pnr_hash, birth)
  values (p_member, extensions.pgp_sym_encrypt(p12, bs_pnr_key()), bs_pnr_hash(p12), substr(p12, 3, 6))
  on conflict (member_id) do update set pnr_enc = excluded.pnr_enc, pnr_hash = excluded.pnr_hash,
    birth = excluded.birth, created_at = now();
end $$;
/* "Ali  hassan-berg " → "Ali Hassan-Berg"? Nej — namnet skrivs som personen skrev det, bara
   utan dubbla mellanslag. Jämförelser görs på gemener. */
create or replace function bs_clean_name(p text) returns text
language sql immutable as $$ select regexp_replace(trim(coalesce(p,'')), '\s+', ' ', 'g') $$;

/* Är personen cirkeldeltagare? Rollen deltagare, eller kund (Access) som är deltagare. */
create or replace function bs_is_part(p_member text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where id = p_member and active
                    and (role::text = 'participant' or (role::text = 'customer' and participant)))
$$;

/* Registreringen. Körs av den som just skapat sin inloggning och bekräftat e-posten med
   koden. Skapar kunden (och deltagaren), eller kopplar inloggningen till en person som
   redan finns utan inloggning (inlagd av crewet eller via anmälningskön). Samma funktion
   fyller i det som saknas för en befintlig kund ("Komplettera din profil").
   Dubbletter: samma personnummer, eller e-post på ett konto som redan loggar in, ger
   inget nytt konto — då tas den nya inloggningen bort igen och personen får logga in. */
drop function if exists register_access(text, text, text, jsonb, boolean, text);
drop function if exists register_access(text, text, text, jsonb, boolean, text, text);
create or replace function register_access(p_name text, p_phone text, p_pnr text, p_interests jsonb,
  p_consent boolean, p_url text default null, p_invite text default null, p_avail jsonb default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); em text; me members; nm text := bs_clean_name(p_name); ph text; p12 text; h text;
        ints text[]; bad text; cand members; owner text; mid text; base text; n int := 1; linked boolean := false;
        labels text; a record; inv invites; wb int := 0;
begin
  if uid is null then raise exception 'Skapa kontot först'; end if;
  select lower(email) into em from auth.users where id = uid;
  select * into me from members where user_id = uid;
  if me.id is not null and not me.active then raise exception 'Kontot är avstängt — hör av dig till oss'; end if;
  /* Nya konton kräver en inbjudan (efter en godkänd förfrågan, eller direkt från crewet).
     Befintliga kunder som kompletterar profilen behöver ingen. */
  if me.id is null then
    select * into inv from invites where token = upper(trim(coalesce(p_invite,''))) for update;
    if inv.token is null or inv.role::text <> 'customer' then
      raise exception 'Bando HQ Access kräver en inbjudan — skicka en förfrågan på bandohq.se/access';
    end if;
    if inv.closed or inv.expires_at <= now() or (inv.max_uses is not null and inv.uses >= inv.max_uses) then
      raise exception 'Inbjudan har gått ut eller är redan använd — skicka en ny förfrågan på bandohq.se/access';
    end if;
  end if;

  /* ---- kontrollerna (samma som på sidan) ---- */
  if me.id is null then
    if length(nm) < 3 or nm !~ '\S+\s+\S' then raise exception 'Fyll i för- och efternamn'; end if;
    if length(nm) > 60 then raise exception 'Namnet är för långt'; end if;
    if nm ~ '[0-9@#$%^&*_=+<>?/\\|{}\[\]:;"!]' then raise exception 'Namnet får bara innehålla bokstäver'; end if;
  end if;
  ph := bs_phone(p_phone);
  if ph is null and (me.id is null or nullif(trim(coalesce(p_phone,'')),'') is not null or bs_phone(me.phone) is null) then
    raise exception 'Fyll i ett giltigt mobilnummer';
  end if;
  p12 := bs_pnr(p_pnr);
  if p12 is null then raise exception 'Personnumret stämmer inte — skriv ÅÅÅÅMMDD-XXXX'; end if;
  /* inriktningen är valfri sedan nov 2026 (registreringssidan frågar inte längre) */
  ints := array(select distinct x from jsonb_array_elements_text(case when jsonb_typeof(p_interests) = 'array' then p_interests else '[]'::jsonb end) x order by x);
  select x into bad from unnest(ints) x where x <> all(bs_interest_ids()) limit 1;
  if bad is not null then raise exception 'Okänd inriktning: %', bad; end if;
  if not coalesce(p_consent, false) then raise exception 'Godkänn hur vi hanterar dina personuppgifter'; end if;
  h := bs_pnr_hash(p12);
  select member_id into owner from member_pnr where pnr_hash = h;

  /* ---- befintlig kund: komplettera profilen ---- */
  if me.id is not null then
    if me.role::text not in ('customer','participant') then raise exception 'Ditt konto är ett crewkonto — Access gäller kunder'; end if;
    if owner is not null and owner <> me.id then
      raise exception 'Personnumret finns redan på ett annat konto — hör av dig till oss';
    end if;
    perform set_config('bs.link', '1', true);
    update members set phone = coalesce(ph, phone), interests = ints, participant = true,
           consent_at = now(), registered_at = coalesce(registered_at, now()),
           source = coalesce(source, 'app'), up = now_ms()
     where id = me.id;
    perform set_config('bs.link', '', true);
    perform bs_put_pnr(me.id, p12);
    if me.role::text = 'customer' then
      wb := bs_bonus(me.id, 'welcome', bs_rnum('bonuses','welcome',0)::int, 'Välkomstbonus');
    end if;
    return jsonb_build_object('ok', true, 'id', me.id, 'name', me.name, 'completed', true, 'bonus', wb);
  end if;

  /* ---- ny: finns personen redan? ---- */
  if owner is not null then
    select * into cand from members where id = owner;
    if cand.user_id is not null then
      delete from auth.users where id = uid;          /* den nya inloggningen behövs inte */
      return jsonb_build_object('ok', false, 'exists', true,
        'why', 'Du har redan ett konto hos oss. Logga in med det — har du glömt lösenordet kan du få ett nytt.');
    end if;
  end if;
  if exists (select 1 from members where user_id is not null and lower(email) = em) then
    delete from auth.users where id = uid;
    return jsonb_build_object('ok', false, 'exists', true,
      'why', 'Det finns redan ett konto med den e-postadressen. Logga in med det.');
  end if;
  /* inbjudan till en person som redan finns (crewet lade in hen): just den raden */
  if cand.id is null and inv.member_id is not null then
    select * into cand from members where id = inv.member_id;
    if cand.user_id is not null then raise exception 'Inbjudan gäller ett konto som redan finns — logga in med det'; end if;
  end if;
  /* en person utan inloggning: personnummer, e-post, telefon + namn, eller bara namnet
     om crewet inte lagt in några kontaktuppgifter */
  if cand.id is null then
    select * into cand from members m where m.user_id is null and m.active and m.role::text in ('customer','participant')
       and ((em is not null and lower(m.email) = em)
         or (bs_phone(m.phone) = ph and lower(bs_clean_name(m.name)) = lower(nm))
         or (lower(bs_clean_name(m.name)) = lower(nm) and coalesce(m.email,'') = '' and coalesce(m.phone,'') = ''))
       and not exists (select 1 from member_pnr x where x.member_id = m.id and x.pnr_hash <> h)
     order by (lower(m.email) = em) desc nulls last, (bs_phone(m.phone) = ph) desc nulls last limit 1;
  end if;

  if cand.id is not null then
    perform set_config('bs.link', '1', true);
    update members set user_id = uid, email = em, phone = ph, role = 'customer', participant = true,
           interests = ints, registered_at = now(), consent_at = now(), source = 'access', active = true, up = now_ms()
     where id = cand.id;
    perform set_config('bs.link', '', true);
    mid := cand.id; nm := cand.name; linked := true;
  else
    /* namnet är nyckeln på passen — finns det redan någon med samma namn får det en siffra */
    base := nm;
    while exists (select 1 from members where lower(name) = lower(nm)) loop
      n := n + 1; nm := base || ' ' || n;
    end loop;
    mid := bs_uid('m_');
    insert into members(id, user_id, role, name, email, phone, participant, interests, registered_at, consent_at, source, up)
    values (mid, uid, 'customer', nm, em, ph, true, ints, now(), now(), 'access', now_ms());
  end if;
  perform bs_put_pnr(mid, p12);
  /* värva en vän: inbjudan kom från en kund (räknas inte om personen redan fanns hos oss) */
  if inv.referrer is not null and inv.referrer <> mid and not linked then
    perform set_config('bs.link', '1', true);
    update members set referred_by = inv.referrer where id = mid and referred_by is null;
    perform set_config('bs.link', '', true);
  end if;
  wb := bs_bonus(mid, 'welcome', bs_rnum('bonuses','welcome',0)::int, 'Välkomstbonus');
  /* cirkelmodellen: tiderna personen kan, och en plats i en grupp (eller väntelistan) */
  if p_avail is not null then
    perform set_config('bs.link', '1', true);
    update members set avail = bs_clean_avail(p_avail) where id = mid;
    perform set_config('bs.link', '', true);
  end if;
  perform bs_auto_assign(mid);
  /* inbjudan förbrukas; en producent som bjöd in blir artistens producent */
  update invites set uses = uses + 1 where token = inv.token;
  if inv.created_by is not null and bs_is_producer(inv.created_by) then
    perform set_config('bs.link', '1', true);
    update members set producers = case when cardinality(producers) = 0 then array[inv.created_by] else producers end,
           producer = coalesce(nullif(producer,''), inv.created_by), up = now_ms() where id = mid;
    perform set_config('bs.link', '', true);
  end if;
  /* en godkänd förfrågan från bokningssidan (före Access): bokningen blir personens */
  if inv.lead_id is not null then
    update records set data = data || jsonb_build_object('who', nm, 'reqBy', mid, 'up', now_ms()), up = now_ms()
     where kind = 'booking' and data->>'leadId' = inv.lead_id;
  end if;

  /* ---- mejlen ---- */
  select string_agg(i->>'label', ', ') into labels from jsonb_array_elements(bs_acfg()->'interests') i where i->>'id' = any(ints);
  perform bs_notify(mid, em, 'Välkommen till Bando HQ',
    'Hej ' || split_part(nm, ' ', 1) || '!' || E'\n\n'
    || 'Ditt konto är klart. Du har nu tillgång till Bando HQ Access: boka sessions, se dina bokningar, priser och förmåner.'
    || E'\n\n' || 'Du är också deltagare i våra studiocirklar. Vi placerar dig i en grupp utifrån '
    || case when labels is not null then 'det du valt (' || labels || ') och ' else '' end
    || 'de tider du kan, och du ser din grupp och ansvariga producent i Bando HQ.'
    || case when wb > 0 then E'\n\n' || 'Välkomstgåva: ' || wb || ' poäng i Bando Rewards. Du samlar fler på varje betald session'
         || ' och löser in dem mot belöningar.' else '' end
    || E'\n\n' || 'Logga in med din e-postadress och lösenordet du valde.',
    'welcome', 'welcome:' || mid, '0', coalesce(p_url, 'https://www.bandohq.se/'));
  for a in select id from members where active and role::text in ('manager','admin') loop
    perform bs_notify(a.id, null, 'Ny registrering: ' || nm,
      'Ny registrering i Bando HQ Access: ' || nm || ' (' || concat_ws(', ', em, ph) || ').'
      || coalesce(E'\n\n' || 'Inriktning: ' || labels || '.', '')
      || case when linked then E'\n\n' || 'Personen fanns redan i BANDOHQ — inloggningen är kopplad till den raden.' else '' end
      || E'\n\n' || 'Får personen ingen plats automatiskt står hen på väntelistan under Cirklar → Grupper.',
      'access', 'access:' || mid || ':' || a.id, '0', coalesce(p_url, 'https://www.bandohq.se/'));
  end loop;
  return jsonb_build_object('ok', true, 'id', mid, 'name', nm, 'linked', linked, 'bonus', wb);
end $$;

/* Är inloggningen kopplad till ett konto, och saknas något i profilen? (Registreringssidan
   och appen frågar innan de visar formuläret.) */
create or replace function access_status() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then jsonb_build_object('login', false)
    else coalesce((select jsonb_build_object('login', true, 'member', true, 'name', m.name, 'role', m.role,
        'complete', m.role::text not in ('customer','participant')
                    or (m.consent_at is not null and exists (select 1 from member_pnr where member_id = m.id)),
        'missing', jsonb_strip_nulls(jsonb_build_object(
           'pnr', case when not exists (select 1 from member_pnr where member_id = m.id) then true end,
           'phone', case when bs_phone(m.phone) is null then true end,
           'consent', case when m.consent_at is null then true end)))
      from members m where m.user_id = auth.uid()), jsonb_build_object('login', true, 'member', false)) end
$$;

/* Kunden ändrar sina inriktningar. Admin ändrar dem på personen (vanlig synk). */
create or replace function set_my_interests(p_interests jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); ints text[]; bad text;
begin
  if me.id is null then raise exception 'Inget konto'; end if;
  ints := array(select distinct x from jsonb_array_elements_text(coalesce(p_interests,'[]'::jsonb)) x order by x);
  if coalesce(array_length(ints, 1), 0) = 0 then raise exception 'Välj minst en inriktning'; end if;
  select x into bad from unnest(ints) x where x <> all(bs_interest_ids()) and x <> all(me.interests) limit 1;
  if bad is not null then raise exception 'Okänd inriktning: %', bad; end if;
  perform set_config('bs.link', '1', true);
  update members set interests = ints, up = now_ms() where id = me.id;
  perform set_config('bs.link', '', true);
  return to_jsonb(ints);
end $$;

/* Admin: vem har personnummer, och det maskerade (ÅÅMMDD-••••). Inget dekrypteras. */
create or replace function pnr_masks() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not bs_is_admin() then '{}'::jsonb
    else coalesce(jsonb_object_agg(member_id, birth || '-••••'), '{}'::jsonb) end from member_pnr
$$;
/* Admin visar ett personnummer. Varje visning loggas i historiken. */
create or replace function reveal_pnr(p_member text) returns text
language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not bs_is_admin() then raise exception 'Bara admin ser personnummer'; end if;
  select extensions.pgp_sym_decrypt(pnr_enc, bs_pnr_key()) into v from member_pnr where member_id = p_member;
  if v is null then raise exception 'Inget personnummer registrerat'; end if;
  insert into record_history(kind, rec_id, op, by_id) values ('member', p_member, 'personnummer visat', bs_my_id());
  return substr(v, 1, 8) || '-' || substr(v, 9, 4);
end $$;
/* Personnumren till rapportunderlaget (CSV till studieförbundet) — bara admin, loggas per person. */
create or replace function report_pnrs(p_members jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare out jsonb := '{}'; r record;
begin
  if not bs_is_admin() then raise exception 'Bara admin tar ut rapportunderlaget'; end if;
  for r in select member_id, extensions.pgp_sym_decrypt(pnr_enc, bs_pnr_key()) v from member_pnr
            where member_id in (select jsonb_array_elements_text(coalesce(p_members,'[]'::jsonb))) loop
    out := out || jsonb_build_object(r.member_id, substr(r.v, 1, 8) || '-' || substr(r.v, 9, 4));
    insert into record_history(kind, rec_id, op, by_id) values ('member', r.member_id, 'personnummer i rapport', bs_my_id());
  end loop;
  return out;
end $$;
/* Admin: registreringarna — när, källa och samtycke (det som inte synkas med kontona). */
create or replace function access_people() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not bs_is_admin() then '[]'::jsonb else coalesce(jsonb_agg(jsonb_build_object(
      'id', m.id, 'registered', m.registered_at, 'consent', m.consent_at, 'source', m.source,
      'pnr', (select birth || '-••••' from member_pnr where member_id = m.id)) order by m.registered_at desc nulls last), '[]'::jsonb) end
    from members m where m.role::text in ('customer','participant')
$$;

revoke all on function bs_person_busy(text, tsrange, text) from public, anon, authenticated;
revoke all on function bs_is_producer(text) from public, anon, authenticated;
revoke all on function bs_access_default() from public, anon, authenticated;
revoke all on function bs_acfg() from public, anon, authenticated;
revoke all on function bs_interest_ids() from public, anon, authenticated;
revoke all on function bs_pnr_key() from public, anon, authenticated;
revoke all on function bs_pnr(text) from public, anon, authenticated;
revoke all on function bs_pnr_hash(text) from public, anon, authenticated;
revoke all on function bs_put_pnr(text, text) from public, anon, authenticated;
revoke all on function bs_clean_name(text) from public, anon, authenticated;
revoke all on function bs_is_part(text) from public, anon, authenticated;
revoke all on function access_info() from public;
grant execute on function access_info() to anon, authenticated;
revoke all on function register_access(text, text, text, jsonb, boolean, text, text, jsonb), access_status(), set_my_interests(jsonb),
  pnr_masks(), reveal_pnr(text), report_pnrs(jsonb), access_people() from public, anon;
grant execute on function register_access(text, text, text, jsonb, boolean, text, text, jsonb), access_status(), set_my_interests(jsonb),
  pnr_masks(), reveal_pnr(text), report_pnrs(jsonb), access_people() to authenticated;

-- =====================================================================
--  ACCESS VIA FÖRFRÅGAN ELLER INBJUDAN (2026-10)
--  Man skickar en förfrågan (request_access, utan konto). Admin eller en producent godkänner
--  (approve_access) — då skapas en kundinbjudan och personen får en länk till Access-sidan, där
--  kontot skapas (register_access kräver inbjudan). Crewet kan också bjuda in direkt (invite_access).
-- =====================================================================
/* Länken till Access-sidan med inbjudan, byggd på appens adress (utan filnamn, fråga och #). */
create or replace function bs_access_link(p_url text, p_tok text) returns text
language sql immutable as $$
  select regexp_replace(regexp_replace(coalesce(p_url,''), '[?#].*$', ''), '[^/]*$', '') || 'access.html?inbjudan=' || p_tok
$$;
create or replace function bs_invite_token() returns text
language sql volatile as $$
  select upper(substr(md5(random()::text || clock_timestamp()::text), 1, 4) || '-' ||
               substr(md5(clock_timestamp()::text || random()::text), 1, 6))
$$;
/* Inriktningarna som en giltig lista (okända tas bort). */
create or replace function bs_clean_interests(p jsonb) returns text[]
language sql stable security definer set search_path = public as $$
  select array(select distinct x from jsonb_array_elements_text(case when jsonb_typeof(p) = 'array' then p else '[]'::jsonb end) x
                where x = any(bs_interest_ids()) order by x)
$$;

/* Förfrågan från Access-sidan, utan konto. p_hp är ett dolt fält som bara robotar fyller i.
   Svaret är alltid "tack" — om e-posten redan har ett konto får den adressen ett mejl om det
   (ingen kan på så sätt ta reda på vilka som finns). */
drop function if exists request_access(text, text, text, jsonb, text, boolean, text);
/* p_ref: värvningskoden ur länken bandohq.se/access?ref=KOD — den som värvade får poäng när den
   nya artistens första betalda session är klar. En kod till sig själv (samma e-post) räknas inte. */
create or replace function request_access(p_name text, p_email text, p_phone text, p_interests jsonb,
  p_message text, p_consent boolean, p_hp text default '', p_ref text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare nm text := bs_clean_name(p_name); em text := lower(trim(coalesce(p_email,''))); ph text := bs_phone(p_phone);
        ints text[] := bs_clean_interests(p_interests); id text; ex text; labels text; a record;
        refm text := (select m.id from members m where m.ref_code = upper(trim(coalesce(p_ref,''))) and m.role::text = 'customer'
                        and m.active and lower(coalesce(m.email,'')) <> lower(trim(coalesce(p_email,''))) limit 1);
begin
  if coalesce(p_hp,'') <> '' then return jsonb_build_object('ok', true); end if;          -- robot: säg ok, gör inget
  if length(nm) < 3 or nm !~ '\S+\s+\S' then raise exception 'Fyll i för- och efternamn'; end if;
  if length(nm) > 60 then raise exception 'Namnet är för långt'; end if;
  if nm ~ '[0-9@#$%^&*_=+<>?/\\|{}\[\]:;"!]' then raise exception 'Namnet får bara innehålla bokstäver'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(em) > 120 then raise exception 'Fyll i en giltig e-postadress'; end if;
  if ph is null then raise exception 'Fyll i ett giltigt mobilnummer'; end if;
  if not coalesce(p_consent, false) then raise exception 'Godkänn hur vi hanterar dina uppgifter'; end if;
  if (select count(*) from access_requests where created_at > now() - interval '1 day') >= 100 then
    raise exception 'Många förfrågningar just nu — försök igen imorgon';
  end if;
  /* gamla besvarade förfrågningar sparas inte längre än ett år */
  delete from access_requests where status <> 'new' and created_at < now() - interval '365 days';
  if exists (select 1 from members where user_id is not null and lower(email) = em) then
    perform bs_notify(null, em, 'Du har redan ett konto i Bando HQ',
      'Hej! Vi fick en förfrågan om Bando HQ Access med din e-postadress, men du har redan ett konto.'
      || E'\n\n' || 'Logga in med din e-post — har du glömt lösenordet kan du få ett nytt där.',
      'received', 'acc-exists:' || em || ':' || to_char(now(), 'YYYYMMDD'));
    return jsonb_build_object('ok', true);
  end if;
  /* samma e-post som redan väntar: uppdatera den i stället för en ny rad */
  select r.id into ex from access_requests r where r.status = 'new' and lower(r.email) = em limit 1;
  if ex is not null then
    update access_requests set name = left(nm,60), phone = ph, interests = ints, ref_member = coalesce(ref_member, refm),
           message = left(coalesce(nullif(trim(p_message),''), message, ''), 600) where access_requests.id = ex;
    return jsonb_build_object('ok', true);
  end if;
  id := bs_uid('ar_');
  insert into access_requests(id, name, email, phone, interests, message, ref_member)
  values (id, left(nm,60), em, ph, ints, left(nullif(trim(coalesce(p_message,'')),''), 600), refm);
  select string_agg(i->>'label', ', ') into labels from jsonb_array_elements(bs_acfg()->'interests') i where i->>'id' = any(ints);
  for a in select m.id from members m where m.active and role::text in ('manager','admin','producer') loop
    perform bs_notify(a.id, null, 'Förfrågan om Bando HQ Access: ' || nm,
      nm || ' (' || em || ', ' || ph || ') vill ha Bando HQ Access.' || coalesce(E'\n\n' || 'Inriktning: ' || labels || '.', '')
      || coalesce(E'\n\n' || 'Meddelande: ' || nullif(trim(p_message),''), '') || E'\n\n' || 'Godkänn eller avböj i BANDOHQ.',
      'access-req', 'access-req:' || id || ':' || a.id);
  end loop;
  perform bs_notify(null, em, 'Vi har tagit emot din förfrågan',
    'Hej ' || split_part(nm,' ',1) || '! Tack för din förfrågan om Bando HQ Access.' || E'\n\n'
    || 'Vi går igenom den och mejlar dig en inbjudan när den är godkänd. Du behöver inte göra något mer just nu.'
    || E'\n\n' || 'I inbjudan finns en knapp, Skapa ditt konto. Tryck på den, så visar vi dig steg för steg hur du skapar kontot.',
    'received', 'acc-rcv:' || id);
  return jsonb_build_object('ok', true);
end $$;

/* Kundinbjudan till Access-sidan, med mejl. Intern: approve_access och invite_access. */
drop function if exists bs_make_access_invite(text, text, text, text[], text, text, text, text);
create or replace function bs_make_access_invite(p_name text, p_email text, p_phone text, p_interests text[],
  p_request text, p_url text, p_by text, p_note text, p_referrer text default null) returns text
language plpgsql security definer set search_path = public as $$
declare tok text := bs_invite_token(); byname text := (select name from members where id = p_by);
begin
  insert into invites(token, role, created_by, expires_at, max_uses, name, email, phone, interests, request_id, referrer)
  values (tok, 'customer', p_by, now() + interval '30 days', 1, p_name, lower(p_email), p_phone, coalesce(p_interests,'{}'), p_request, p_referrer);
  perform bs_notify(null, lower(p_email), 'Välkommen till Bando HQ Access',
    'Hej ' || split_part(coalesce(p_name,''),' ',1) || '!' || E'\n\n' || coalesce(p_note,
      'Du är inbjuden till Bando HQ Access' || coalesce(' av ' || byname, '') || '.')
    || ' Med Bando HQ Access bokar du sessions, ser dina priser och förmåner, och blir deltagare i Bandos studiocirklar.'
    || E'\n\n' || 'Tryck på knappen Skapa ditt konto här nedanför. Då öppnas en sida som tar dig igenom allt, en fråga i taget.'
    || ' Det tar ungefär tre minuter. Ha din mobil och ditt personnummer nära till hands.'
    || E'\n\n' || 'Länken gäller i 30 dagar och bara för dig.',
    'invite-access', 'invite:' || tok, '0', bs_access_link(p_url, tok));
  return tok;
end $$;

/* Godkänn en förfrågan — admin eller en producent. Personen får en inbjudan på mejlen. */
create or replace function approve_access(p_id text, p_url text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r access_requests; tok text;
begin
  if not bs_is_crew() then raise exception 'Bara admin och producenter svarar på förfrågningar'; end if;
  select * into r from access_requests where id = p_id for update;
  if r.id is null or r.status <> 'new' then raise exception 'Förfrågan finns inte längre'; end if;
  if exists (select 1 from members where user_id is not null and lower(email) = lower(r.email)) then
    update access_requests set status = 'declined', handled_by = bs_my_id(), handled_at = now() where id = r.id;
    raise exception '% har redan ett konto', r.name;
  end if;
  tok := bs_make_access_invite(r.name, r.email, r.phone, r.interests, r.id, p_url, bs_my_id(),
           'Din förfrågan om Bando HQ Access är godkänd.', r.ref_member);
  update access_requests set status = 'approved', invite = tok, handled_by = bs_my_id(), handled_at = now() where id = r.id;
  return jsonb_build_object('invite', tok);
end $$;

/* Avböj en förfrågan — med ett vänligt mejl (och en egen rad om man vill). */
create or replace function decline_access(p_id text, p_reason text default '') returns void
language plpgsql security definer set search_path = public as $$
declare r access_requests;
begin
  if not bs_is_crew() then raise exception 'Bara admin och producenter svarar på förfrågningar'; end if;
  select * into r from access_requests where id = p_id for update;
  if r.id is null or r.status <> 'new' then raise exception 'Förfrågan finns inte längre'; end if;
  update access_requests set status = 'declined', handled_by = bs_my_id(), handled_at = now() where id = r.id;
  perform bs_notify(null, r.email, 'Din förfrågan om Bando HQ Access',
    'Hej ' || split_part(r.name,' ',1) || '! Tack för din förfrågan om Bando HQ Access. Just nu kan vi tyvärr inte erbjuda dig en plats.'
    || case when coalesce(trim(p_reason),'') <> '' then E'\n\n' || trim(p_reason) else '' end
    || E'\n\n' || 'Hör gärna av dig igen längre fram.',
    'answer', 'acc-no:' || r.id);
end $$;

/* Bjud in direkt — admin och producenter. En producent som bjuder in blir artistens producent. */
create or replace function invite_access(p_name text, p_email text, p_phone text, p_interests jsonb, p_url text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare nm text := bs_clean_name(p_name); em text := lower(trim(coalesce(p_email,''))); tok text;
begin
  if not bs_is_crew() then raise exception 'Bara admin och producenter bjuder in'; end if;
  if length(nm) < 2 then raise exception 'Fyll i namnet'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Fyll i en giltig e-postadress'; end if;
  if nullif(trim(coalesce(p_phone,'')),'') is not null and bs_phone(p_phone) is null then raise exception 'Telefonnumret ser fel ut'; end if;
  if exists (select 1 from members where user_id is not null and lower(email) = em) then
    raise exception 'Det finns redan ett konto med den e-postadressen';
  end if;
  /* en tidigare öppen inbjudan till samma adress stängs */
  update invites set closed = true where lower(email) = em and role::text = 'customer' and not closed and uses = 0;
  tok := bs_make_access_invite(nm, em, bs_phone(p_phone), bs_clean_interests(p_interests), null, p_url, bs_my_id(), null);
  /* väntar personen redan med en förfrågan är den besvarad nu */
  update access_requests set status = 'approved', invite = tok, handled_by = bs_my_id(), handled_at = now()
   where status = 'new' and lower(email) = em;
  return jsonb_build_object('invite', tok);
end $$;

/* Värva en vän: en kund bjuder in en vän till Bando HQ Access. Vännen får en inbjudan på
   mejlen (gäller 30 dagar); när vännens första betalda session är klar får kunden poäng
   (close_session). Högst referral.maxOpen inbjudningar väntar samtidigt, högst 10 per dygn. */
create or replace function invite_friend(p_name text, p_email text, p_url text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me members := bs_me(); nm text := bs_clean_name(p_name); em text := lower(trim(coalesce(p_email,'')));
        mx int := greatest(1, bs_rnum('referral','maxOpen',3)::int); n_open int; tok text; fname text;
begin
  if me.id is null or me.role::text <> 'customer' or not me.active then raise exception 'Bara artister bjuder in vänner'; end if;
  if not bs_rbool('referral','enabled',true) then raise exception 'Värva en vän är avstängt just nu'; end if;
  if not coalesce((access_status()->>'complete')::boolean, false) then raise exception 'Komplettera din profil först'; end if;
  if length(nm) < 3 or nm !~ '\S+\s+\S' then raise exception 'Fyll i vännens för- och efternamn'; end if;
  if length(nm) > 60 then raise exception 'Namnet är för långt'; end if;
  if nm ~ '[0-9@#$%^&*_=+<>?/\\|{}\[\]:;"!]' then raise exception 'Namnet får bara innehålla bokstäver'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(em) > 120 then raise exception 'Fyll i en giltig e-postadress'; end if;
  if em = lower(coalesce(me.email,'')) then raise exception 'Det är din egen e-postadress'; end if;
  perform pg_advisory_xact_lock(hashtext('friends:' || me.id));
  if exists (select 1 from members where lower(email) = em) then raise exception '% finns redan hos Bando', split_part(nm,' ',1); end if;
  if exists (select 1 from invites where lower(email) = em and role::text = 'customer' and not closed and expires_at > now()
               and (max_uses is null or uses < max_uses)) then
    raise exception '% har redan fått en inbjudan', split_part(nm,' ',1);
  end if;
  select count(*) into n_open from invites where referrer = me.id and not closed and expires_at > now() and uses = 0;
  if n_open >= mx then raise exception 'Du har % inbjudningar som väntar — när någon gått med kan du bjuda in fler', n_open; end if;
  if (select count(*) from invites where referrer = me.id and created_at > now() - interval '1 day') >= 10 then
    raise exception 'Du har bjudit in många i dag — försök igen imorgon';
  end if;
  tok := bs_invite_token(); fname := split_part(me.name, ' ', 1);
  insert into invites(token, role, created_by, expires_at, max_uses, name, email, referrer)
  values (tok, 'customer', me.id, now() + interval '30 days', 1, nm, em, me.id);
  perform bs_notify(null, em, me.name || ' bjuder in dig till Bando HQ Access',
    'Hej ' || split_part(nm,' ',1) || '!' || E'\n\n' || fname || ' bjuder in dig till Bando HQ Access — Bandos system för artister och kreatörer.'
    || ' Där bokar du sessions i studion, ser dina priser och förmåner, och samlar poäng i Bando Rewards.'
    || E'\n\n' || 'Tryck på knappen Skapa ditt konto här nedanför. Då öppnas en sida som tar dig igenom allt, en fråga i taget.'
    || ' Det tar ungefär tre minuter. Ha din mobil och ditt personnummer nära till hands.'
    || E'\n\n' || 'Länken gäller i 30 dagar och bara för dig.',
    'invite-access', 'invite:' || tok, '0', bs_access_link(p_url, tok));
  /* väntar vännen redan med en förfrågan är den besvarad nu */
  update access_requests set status = 'approved', invite = tok, handled_by = me.id, handled_at = now()
   where status = 'new' and lower(email) = em;
  return jsonb_build_object('invite', tok, 'open', n_open + 1, 'max', mx);
end $$;

revoke all on function bs_access_link(text, text) from public, anon, authenticated;
revoke all on function bs_invite_token() from public, anon, authenticated;
revoke all on function bs_clean_interests(jsonb) from public, anon, authenticated;
revoke all on function bs_make_access_invite(text, text, text, text[], text, text, text, text, text) from public, anon, authenticated;
revoke all on function request_access(text, text, text, jsonb, text, boolean, text, text) from public;
grant execute on function request_access(text, text, text, jsonb, text, boolean, text, text) to anon, authenticated;
revoke all on function approve_access(text, text), decline_access(text, text), invite_access(text, text, text, jsonb, text) from public, anon;
grant execute on function approve_access(text, text), decline_access(text, text), invite_access(text, text, text, jsonb, text) to authenticated;
revoke all on function invite_friend(text, text, text) from public, anon;
grant execute on function invite_friend(text, text, text) to authenticated;


-- =====================================================================
--  BANDO EDUCATION — läroplaner till cirkelledare
--  Admin, managern och den med behörigheten 'education' (Gio, Oscar) ser alla tilldelningar och
--  tilldelar. En ledare ser och skriver bara sina egna tilldelningar och anteckningar. Inga
--  personnummer eller andra känsliga uppgifter lämnas ut här.
-- =====================================================================
create or replace function bs_edu_admin() returns boolean
language sql stable security definer set search_path = public as $$ select bs_has_perm('education') $$;
/* Vem kan få en läroplan: aktiva cirkelledare, och crewet (producenter leder också grupper). */
create or replace function bs_edu_leader_ok(p_member text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where id = p_member and active and role::text in ('leader','producer','admin','manager'))
$$;
/* Får jag skriva i tilldelningen: ledaren själv medan den pågår, eller en Education-admin. */
create or replace function bs_edu_may_write(a education_assignments) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(bs_edu_admin() or (a.leader_id = bs_my_id() and a.status = 'active'), false)
$$;

create or replace function edu_assign(p_code text, p_leader text, p_label text default null,
  p_start date default null, p_url text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c education_curricula; id text := bs_uid('ea_'); lbl text := nullif(left(trim(coalesce(p_label,'')), 80), '');
begin
  if not bs_edu_admin() then raise exception 'Bara admin tilldelar läroplaner'; end if;
  select * into c from education_curricula where code = upper(trim(coalesce(p_code,''))) and active;
  if c.code is null then raise exception 'Läroplanen finns inte'; end if;
  if not bs_edu_leader_ok(p_leader) then raise exception 'Välj en cirkelledare'; end if;
  insert into education_assignments(id, curriculum_code, leader_id, group_label, start_date, created_by)
  values (id, c.code, p_leader, lbl, p_start, bs_my_id());
  if p_leader <> coalesce(bs_my_id(), '') then
    perform bs_notify(p_leader, null, 'Ny läroplan: ' || c.name,
      'Du har fått läroplanen ' || c.code || ' ' || c.name || coalesce(' för ' || lbl, '') || '.' || E'\n\n'
      || 'Öppna den i BANDOHQ under Mina läroplaner. Där ser du vad gruppen ska arbeta med varje månad, och arbetsplanen till SV.',
      'edu', 'edu:' || id, '0', p_url);
  end if;
  return jsonb_build_object('id', id);
end $$;

/* Ändra en tilldelning: gruppens namn, startdatum, avsluta eller öppna igen (admin). */
create or replace function edu_update(p_id text, p_label text, p_start date, p_status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not bs_edu_admin() then raise exception 'Bara admin ändrar tilldelningar'; end if;
  if p_status is null or p_status not in ('active','ended') then raise exception 'Ogiltig status'; end if;
  update education_assignments set group_label = nullif(left(trim(coalesce(p_label,'')), 80), ''), start_date = p_start,
         ended_at = case when p_status = 'ended' then coalesce(ended_at, now()) end, status = p_status, updated_at = now()
   where id = p_id;
  if not found then raise exception 'Tilldelningen finns inte'; end if;
end $$;

/* Tilldelningarna med anteckningar: Education-admin ser alla, en ledare sina egna. */
create or replace function edu_assignments() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', a.id, 'code', a.curriculum_code, 'name', c.name, 'category', c.category_name,
      'leader_id', a.leader_id, 'leader', m.name, 'group_label', a.group_label, 'start_date', a.start_date,
      'status', a.status, 'sv_answers', a.sv_answers, 'final_project_url', a.final_project_url,
      'created_at', a.created_at, 'ended_at', a.ended_at, 'mine', a.leader_id = bs_my_id(),
      'notes', coalesce((select jsonb_agg(jsonb_build_object('month', n.month_number, 'learned', n.learned,
                 'created', n.created, 'updated_at', n.updated_at) order by n.month_number)
                 from education_monthly_notes n where n.assignment_id = a.id), '[]'::jsonb))
    order by a.status, a.created_at desc), '[]'::jsonb)
  from education_assignments a
  join education_curricula c on c.code = a.curriculum_code
  left join members m on m.id = a.leader_id
  where bs_my_id() is not null and (bs_edu_admin() or a.leader_id = bs_my_id())
$$;

/* Månadens två frågor: vad gruppen lärt sig och vad den arbetat med eller skapat. */
create or replace function edu_save_note(p_id text, p_month int, p_learned text, p_created text) returns void
language plpgsql security definer set search_path = public as $$
declare a education_assignments;
begin
  select * into a from education_assignments where id = p_id;
  if a.id is null or not coalesce(bs_edu_admin() or a.leader_id = bs_my_id(), false) then raise exception 'Tilldelningen finns inte'; end if;
  if not bs_edu_may_write(a) then raise exception 'Utbildningen är avslutad'; end if;
  if p_month is null or p_month not between 1 and 6 then raise exception 'Månaden ska vara 1–6'; end if;
  if length(coalesce(p_learned,'')) > 4000 or length(coalesce(p_created,'')) > 4000 then raise exception 'Texten är för lång'; end if;
  insert into education_monthly_notes(assignment_id, month_number, learned, created, updated_at, updated_by)
  values (a.id, p_month, nullif(trim(coalesce(p_learned,'')), ''), nullif(trim(coalesce(p_created,'')), ''), now(), bs_my_id())
  on conflict (assignment_id, month_number) do update set learned = excluded.learned, created = excluded.created,
    updated_at = now(), updated_by = excluded.updated_by;
end $$;

/* Gruppens egen version av SV-arbetsplanen (de sex fälten) och länken till slutprojektet.
   null = lämna orört; en tom länk tar bort den. */
create or replace function edu_save_plan(p_id text, p_sv jsonb default null, p_url text default null) returns void
language plpgsql security definer set search_path = public as $$
declare a education_assignments; k text; u text := trim(coalesce(p_url,''));
begin
  select * into a from education_assignments where id = p_id;
  if a.id is null or not coalesce(bs_edu_admin() or a.leader_id = bs_my_id(), false) then raise exception 'Tilldelningen finns inte'; end if;
  if not bs_edu_may_write(a) then raise exception 'Utbildningen är avslutad'; end if;
  if p_sv is not null then
    if jsonb_typeof(p_sv) <> 'object' then raise exception 'Arbetsplanen ska vara sex fält'; end if;
    for k in select jsonb_object_keys(p_sv) loop
      if k <> all(array['period','mal','hur','material','delaktighet','utvardering']) then raise exception 'Okänt fält i arbetsplanen: %', k; end if;
      if jsonb_typeof(p_sv->k) <> 'string' or length(p_sv->>k) > 4000 then raise exception 'Fältet % är för långt eller felaktigt', k; end if;
    end loop;
  end if;
  if p_url is not null and u <> '' and (u !~* '^https?://[^\s]+$' or length(u) > 500) then
    raise exception 'Länken ska börja med https://';
  end if;
  update education_assignments set sv_answers = coalesce(p_sv, sv_answers),
         final_project_url = case when p_url is null then final_project_url else nullif(u, '') end, updated_at = now()
   where id = a.id;
end $$;

revoke all on function bs_edu_admin(), bs_edu_leader_ok(text), bs_edu_may_write(education_assignments) from public, anon, authenticated;
revoke all on function edu_assign(text, text, text, date, text), edu_update(text, text, date, text), edu_assignments(),
  edu_save_note(text, int, text, text), edu_save_plan(text, jsonb, text) from public, anon;
grant execute on function edu_assign(text, text, text, date, text), edu_update(text, text, date, text), edu_assignments(),
  edu_save_note(text, int, text, text), edu_save_plan(text, jsonb, text) to authenticated;


-- =====================================================================
--  STUDIOKONTROLL — obligatorisk checklista efter varje genomförd session
--  Den ansvariga producenten (eller någon annan i passet, eller admin) bockar av de elva
--  punkterna och skickar in. En punkt som inte gick kräver en kommentar (avvikelse); en
--  skada kräver en beskrivning och går till admins. Admin ser vilka pass som har och saknar
--  kontroll. Påminnelse till den ansvariga när passet slutat (reminders_tick).
-- =====================================================================
create or replace function bs_ends(d jsonb) returns timestamptz
language sql stable as $$ select upper(bs_span(d)) at time zone 'Europe/Stockholm' $$;
create or replace function bs_check_items() returns text[]
language sql immutable as $$ select array['pant','bord','soffor','meck','spill','sladdar','platser','sopor','soppase','dorrar','skador'] $$;
/* Vem som är ansvarig för studiokontrollen: cirkelpassets ledare, crewets eget pass, eller för
   ett kundpass den första producenten i passet (annars den som avslutade, annars kundens producent). */
create or replace function bs_check_responsible(d jsonb) returns text
language plpgsql stable security definer set search_path = public as $$
begin
  return coalesce(
    case when coalesce(d->>'circleId','') <> '' then coalesce(nullif(d->>'leaderId',''),
      bs_member_by_name((select data->>'leader' from records where kind = 'circle' and id = d->>'circleId'))) end,
    (select id from members where lower(name) = lower(d->>'who') and role::text in ('producer','admin','manager') limit 1),
    bs_member_by_name(d->'with'->>0),
    bs_member_by_name(d->>'closedBy'),
    (select producer from members where role::text = 'customer' and lower(name) = lower(d->>'who') limit 1));
end $$;
/* Får jag skicka in kontrollen: admin, den ansvariga (även en cirkelledare), eller crew som var med i passet. */
create or replace function bs_check_may(d jsonb) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(bs_is_admin() or bs_check_responsible(d) = bs_my_id() or (bs_is_crew() and (
    lower(d->>'who') = lower((bs_me()).name) or coalesce(d->'with','[]'::jsonb) ? (bs_me()).name
    or d->>'closedBy' = (bs_me()).name)), false)
$$;
/* Pass som ska ha studiokontroll: bokade pass i en studio som har börjat. */
create or replace function bs_check_needed(d jsonb) returns boolean
language sql stable as $$
  select coalesce(d->>'status','') in ('', 'done') and bs_is_room(d->>'studio') and coalesce(d->>'busy','') = ''
     and coalesce(d->>'type','') <> 'meeting'
     and coalesce(d->>'date','') ~ '^\d{4}-\d\d-\d\d$'
$$;

create or replace function submit_studio_check(p_booking text, p_items jsonb, p_comment text default null,
  p_damage boolean default false, p_damage_text text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb; me members := bs_me(); k text; done text[] := '{}'; missing text[]; ok boolean; cmt text := nullif(trim(coalesce(p_comment,'')), '');
        dmg text := nullif(trim(coalesce(p_damage_text,'')), ''); a record;
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del;
  if d is null or not bs_check_needed(d) then raise exception 'Passet finns inte'; end if;
  if not bs_check_may(d) then raise exception 'Bara passets producent eller admin skickar in studiokontrollen'; end if;
  if bs_starts(d) > now() then raise exception 'Passet har inte börjat än'; end if;
  if jsonb_typeof(coalesce(p_items,'null'::jsonb)) <> 'object' then raise exception 'Bocka av punkterna'; end if;
  for k in select jsonb_object_keys(p_items) loop
    if k <> all(bs_check_items()) then raise exception 'Okänd punkt: %', k; end if;
    if (p_items->>k)::boolean then done := done || k; end if;
  end loop;
  missing := array(select x from unnest(bs_check_items()) x where x <> all(done));
  if cardinality(missing) > 0 and cmt is null then raise exception 'Skriv en kommentar om det som inte gick att bocka av'; end if;
  if coalesce(p_damage, false) and dmg is null then raise exception 'Beskriv skadan eller felet'; end if;
  if length(coalesce(cmt,'')) > 2000 or length(coalesce(dmg,'')) > 2000 then raise exception 'Texten är för lång'; end if;
  ok := cardinality(missing) = 0 and not coalesce(p_damage, false);
  insert into studio_checks(booking_id, items, missing, comment, damage, damage_text, checked_by, checked_by_name,
                            booking_date, booking_start, studio, all_ok, submitted_at)
  values (p_booking, to_jsonb(done), missing, cmt, coalesce(p_damage, false), dmg, me.id, me.name,
          (d->>'date')::date, d->>'start', d->>'studio', ok, now())
  on conflict (booking_id) do update set items = excluded.items, missing = excluded.missing, comment = excluded.comment,
    damage = excluded.damage, damage_text = excluded.damage_text, checked_by = excluded.checked_by,
    checked_by_name = excluded.checked_by_name, all_ok = excluded.all_ok, submitted_at = now();
  if not ok then
    for a in select id from members where active and role::text in ('manager','admin') loop
      perform bs_notify(a.id, null, case when coalesce(p_damage,false) then 'Skada rapporterad: ' else 'Avvikelse i studiokontrollen: ' end || bs_when(d),
        me.name || ' skickade in studiokontrollen för ' || bs_when(d) || ' · ' || bs_studio(d->>'studio') || '.'
        || case when cardinality(missing) > 0 then E'\n\n' || 'Inte avbockat: ' || array_length(missing,1) || ' punkt(er).' else '' end
        || coalesce(E'\n\n' || 'Kommentar: ' || cmt, '') || coalesce(E'\n\n' || 'Skada eller fel: ' || dmg, ''),
        'check', 'check:' || p_booking || ':' || a.id || ':' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS'));
    end loop;
  end if;
  return jsonb_build_object('ok', true, 'all_ok', ok);
end $$;

/* Studiokontrollerna: admin ser alla, övriga sina egna pass (som ansvarig, ledare eller med i passet). */
create or replace function studio_checks(p_from date default null, p_to date default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('booking', c.booking_id, 'by', c.checked_by_name, 'at', c.submitted_at,
      'all_ok', c.all_ok, 'missing', to_jsonb(c.missing), 'comment', c.comment, 'damage', c.damage, 'damage_text', c.damage_text,
      'date', c.booking_date, 'start', c.booking_start, 'studio', c.studio) order by c.booking_date desc, c.booking_start desc), '[]'::jsonb)
  from studio_checks c left join records r on r.kind = 'booking' and r.id = c.booking_id
  where (p_from is null or c.booking_date >= p_from) and (p_to is null or c.booking_date <= p_to)
    and coalesce(bs_is_admin() or c.checked_by = bs_my_id() or (r.data is not null and bs_check_may(r.data)), false)
$$;

/* Påminnelse till den ansvariga en kvart efter passet, om kontrollen saknas (en gång per pass). */
create or replace function studio_check_reminders() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; mid text;
begin
  for r in select id, data from records
            where kind = 'booking' and not del and bs_check_needed(data)
              and (data->>'date')::date between current_date - 2 and current_date
              and not exists (select 1 from studio_checks c where c.booking_id = records.id) loop
    if bs_ends(r.data) > now() - interval '15 minutes' or bs_ends(r.data) < now() - interval '36 hours' then continue; end if;
    mid := bs_check_responsible(r.data);
    if mid is null then continue; end if;
    perform bs_notify(mid, null, 'Studiokontroll: ' || bs_when(r.data),
      'Passet ' || bs_when(r.data) || ' · ' || bs_studio(r.data->>'studio') || ' är slut. Fyll i studiokontrollen i BANDOHQ — den är obligatorisk efter varje session.',
      'check', 'check-rem:' || r.id);
    n := n + 1;
  end loop;
  return n;
end $$;

revoke all on function bs_ends(jsonb), bs_check_items(), bs_check_responsible(jsonb), bs_check_may(jsonb), bs_check_needed(jsonb),
  studio_check_reminders() from public, anon, authenticated;
revoke all on function submit_studio_check(text, jsonb, text, boolean, text), studio_checks(date, date) from public, anon;
grant execute on function submit_studio_check(text, jsonb, text, boolean, text), studio_checks(date, date) to authenticated;

-- ---------------------------------------------------------------------
--  Rättigheter för funktioner som saknade dem (säkerhetsgranskningen 2026-10-23): bara inloggade.
-- ---------------------------------------------------------------------
revoke all on function request_session(text, date, text, text), book_circle_session(text, date, text, text, text),
  answer_request(text, boolean, text), complete_session(text, numeric, jsonb, text, text, text) from public, anon;
grant execute on function request_session(text, date, text, text), book_circle_session(text, date, text, text, text),
  answer_request(text, boolean, text), complete_session(text, numeric, jsonb, text, text, text) to authenticated;


-- =====================================================================
--  CIRKELMODELLEN (2026-11)
--  Fem personer per grupp: ledaren är person 1, deltagarna 2–5 (gruppens roles). Högst fem
--  grupper per ledare. Nya deltagare placeras automatiskt (intresse, tider, lediga platser) —
--  annars väntelista. Två rotationsfaser; gruppens rotation (rot) går ett steg per genomförd
--  träff och börjar aldrig om av sig själv. Planerad närvaro blir aldrig faktisk närvaro.
-- =====================================================================
/* rotationsstegen: vilka roller (utöver ledaren) som är med på en träff */
create or replace function bs_rot_steps(p_phase int) returns jsonb
language sql immutable as $$
  select case when p_phase = 2 then '[[2,3,4],[2,3,5],[2,4,5],[3,4,5]]'::jsonb
              else '[[2,3],[4,5],[2,4],[3,5],[2,5],[3,4]]'::jsonb end
$$;
/* rollerna 2–5 → deltagarnas id. Grupper från före rollerna: i medlemslistans ordning. */
create or replace function bs_circle_roles(c jsonb) returns jsonb
language sql immutable as $$
  select case when jsonb_typeof(c->'roles') = 'object' then c->'roles'
    else coalesce((select jsonb_object_agg((o + 1)::text, x) from jsonb_array_elements_text(coalesce(c->'members','[]'::jsonb)) with ordinality t(x, o)), '{}'::jsonb) end
$$;
/* Planerade till en träff: frysta på en genomförd träff; annars gruppens nästa steg plus
   antalet bokade (ej genomförda, ej inställda) träffar före den här — med dokumenterade byten. */
create or replace function bs_planned(p_booking text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d jsonb; c jsonb; ph int; steps jsonb; n int; nxt int; k int; st int; roles jsonb; ids jsonb := '[]'; r text; sw jsonb;
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del;
  if d is null or coalesce(d->>'circleId','') = '' then return null; end if;
  if d ? 'rot' then return d->'rot'; end if;
  select data into c from records where kind = 'circle' and id = d->>'circleId' and not del;
  if c is null then return null; end if;
  ph := coalesce((c->>'phase')::int, 1); steps := bs_rot_steps(ph); n := jsonb_array_length(steps);
  nxt := coalesce((c->'rot'->>ph::text)::int, 0);
  select count(*) into k from records b where b.kind = 'booking' and not b.del and b.data->>'circleId' = d->>'circleId'
     and coalesce(b.data->>'status','') = '' and not (b.data ? 'rot') and bs_starts(b.data) < bs_starts(d);
  st := (nxt + k) % n; roles := bs_circle_roles(c);
  for r in select jsonb_array_elements_text(steps->st) loop
    if roles ? r then ids := ids || to_jsonb(roles->>r); end if;
  end loop;
  /* byten gäller bara så länge de går ihop (t.ex. inte efter ett fasbyte där den nya redan är med) */
  for sw in select x from jsonb_array_elements(coalesce(d->'swaps','[]'::jsonb)) x where ids ? (x->>'out') and not ids ? (x->>'in') loop
    ids := (select coalesce(jsonb_agg(case when v = sw->>'out' then sw->>'in' else v end), '[]'::jsonb) from jsonb_array_elements_text(ids) v);
  end loop;
  return jsonb_build_object('phase', ph, 'step', st, 'roles', steps->st, 'ids', ids);
end $$;

create or replace function bs_planned_ids(p_booking text) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array(select jsonb_array_elements_text(coalesce(bs_planned(p_booking)->'ids','[]'::jsonb))), '{}')
$$;
create or replace function bs_planned_names(p_booking text) returns text
language sql stable security definer set search_path = public as $$
  select string_agg(m.name, ', ' order by o) from unnest(bs_planned_ids(p_booking)) with ordinality t(x, o) join members m on m.id = t.x
$$;
/* tiderna en deltagare kan */
create or replace function bs_clean_avail(p jsonb) returns text[]
language sql immutable as $$
  select coalesce(array(select distinct x from jsonb_array_elements_text(case when jsonb_typeof(p) = 'array' then p else '[]'::jsonb end) x
                         where x in ('wd-day','wd-eve','we-day','we-eve') order by x), '{}')
$$;
/* gruppens fasta tid som en av tiderna: helg/vardag, dag/kväll (från 17) */
create or replace function bs_slot_avail(c jsonb) returns text
language sql immutable as $$
  select case when c->'slot'->>'day' is null or coalesce(c->'slot'->>'start','') = '' then null
    else case when (c->'slot'->>'day')::int in (0, 6) then 'we-' else 'wd-' end
      || case when c->'slot'->>'start' >= '17:00' then 'eve' else 'day' end end
$$;
create or replace function set_my_avail(p_avail jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if bs_my_id() is null then raise exception 'Logga in först'; end if;
  perform set_config('bs.link', '1', true);
  update members set avail = bs_clean_avail(p_avail), up = now_ms() where id = bs_my_id();
  perform set_config('bs.link', '', true);
end $$;

/* Lägg en deltagare i en grupp på första lediga rollen (2–5). Intern: placeringen och den automatiska. */
create or replace function bs_place(p_member text, p_circle text, p_auto boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c jsonb; roles jsonb; r int; gs int := coalesce((bs_ccfg('groupSize'))::text::int, 4); t bigint := now_ms();
        lid text; mname text; other text;
begin
  perform set_config('bs.circle', '1', true);
  select data into c from records where kind = 'circle' and id = p_circle and not del for update;
  if c is null then raise exception 'Gruppen finns inte'; end if;
  if coalesce(c->'members','[]'::jsonb) ? p_member then return c; end if;
  /* aldrig två grupper av misstag */
  select x.data->>'n' into other from records x where x.kind = 'circle' and not x.del and x.id <> p_circle
     and coalesce(x.data->'members','[]'::jsonb) ? p_member limit 1;
  if other is not null then raise exception '% är redan med i %', (select name from members where id = p_member), other; end if;
  if jsonb_array_length(coalesce(c->'members','[]'::jsonb)) >= gs then raise exception '% är full (% personer med ledaren)', c->>'n', gs + 1; end if;
  roles := bs_circle_roles(c);
  select min(i) into r from generate_series(2, gs + 1) i where not roles ? i::text;
  if r is null then raise exception '% är full', c->>'n'; end if;
  c := c || jsonb_build_object('members', coalesce(c->'members','[]'::jsonb) || to_jsonb(p_member),
                               'roles', roles || jsonb_build_object(r::text, p_member),
                               'confirmed', coalesce(c->'confirmed','{}'::jsonb) - p_member, 'up', t);
  update records set data = c, up = t where kind = 'circle' and id = p_circle;
  insert into record_history(kind, rec_id, op, by_id, note) values ('circle', p_circle, case when p_auto then 'tilldelad automatiskt' else 'placerad' end,
    bs_my_id(), (select name from members where id = p_member) || ' som person ' || r);
  /* ledaren får veta och bekräftar */
  lid := (select id from members where lower(name) = lower(c->>'leader') and active limit 1);
  mname := (select name from members where id = p_member);
  if lid is not null and lid is distinct from bs_my_id() then
    perform bs_notify(lid, null, 'Ny deltagare i ' || (c->>'n') || ': ' || mname,
      mname || ' har ' || case when p_auto then 'tilldelats' else 'placerats i' end || ' din grupp ' || (c->>'n') || ' som person ' || r
      || '. Bekräfta medverkan i BANDOHQ under din grupp.', 'circle', 'placed:' || p_circle || ':' || p_member);
  end if;
  return c;
end $$;

/* Automatisk tilldelning vid registreringen: en aktiv grupp med ledare och ledig plats, samma
   ämne som personens inriktningar och en fast tid personen kan. Ingen passande plats = väntelista
   (personen står utan grupp), och cirkeladmin får veta. */
create or replace function bs_auto_assign(p_member text) returns text
language plpgsql security definer set search_path = public as $$
declare m members; subs text[]; cid text; gs int := coalesce((bs_ccfg('groupSize'))::text::int, 4); a record;
begin
  select * into m from members where id = p_member and active;
  if m.id is null or not bs_is_part(p_member) then return null; end if;
  if exists (select 1 from records where kind = 'circle' and not del and coalesce(data->'members','[]'::jsonb) ? p_member) then return null; end if;
  select coalesce(array_agg(distinct lower(i->>'subject')) filter (where coalesce(i->>'subject','') <> ''), '{}') into subs
    from jsonb_array_elements(bs_acfg()->'interests') i where i->>'id' = any(m.interests);
  select c.id into cid from records c
   where c.kind = 'circle' and not c.del and coalesce((c.data->>'active')::boolean, true) and coalesce(c.data->>'leader','') <> ''
     and jsonb_array_length(coalesce(c.data->'members','[]'::jsonb)) < gs
     and (cardinality(subs) = 0 or coalesce(c.data->>'subject','') = '' or lower(c.data->>'subject') = any(subs))
     and (cardinality(m.avail) = 0 or bs_slot_avail(c.data) is null or bs_slot_avail(c.data) = any(m.avail))
   order by (lower(coalesce(c.data->>'subject','')) = any(subs)) desc, (bs_slot_avail(c.data) = any(m.avail)) desc nulls last,
            jsonb_array_length(coalesce(c.data->'members','[]'::jsonb)), c.id
   limit 1;
  if cid is not null then
    perform bs_place(p_member, cid, true);
    return cid;
  end if;
  for a in select id from members where active and (role::text in ('manager','admin') or 'circles' = any(perms)) loop
    perform bs_notify(a.id, null, 'Väntelista: ' || m.name,
      m.name || ' har registrerat sig men det finns ingen passande plats (ämne, tid eller lediga platser). '
      || 'Personen står på väntelistan under Cirklar → Fördela.', 'circle', 'queue:' || p_member || ':' || a.id);
  end loop;
  return null;
end $$;

/* Cirkeladmin placerar eller flyttar en deltagare (dubbla tilldelningar stoppas). */
create or replace function place_member(p_member text, p_circle text, p_from text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c jsonb; roles jsonb; t bigint := now_ms(); k text;
begin
  perform set_config('bs.circle', '1', true);
  if not bs_circle_admin() then raise exception 'Bara Rasmus och Gio placerar deltagare'; end if;
  if not bs_is_part(p_member) then raise exception 'Personen är inte cirkeldeltagare'; end if;
  if nullif(p_from,'') is not null then
    select data into c from records where kind = 'circle' and id = p_from and not del for update;
    if c is not null then
      roles := bs_circle_roles(c);
      select key into k from jsonb_each_text(roles) where value = p_member;
      update records set data = data || jsonb_build_object(
          'members', (select coalesce(jsonb_agg(x), '[]'::jsonb) from jsonb_array_elements_text(coalesce(c->'members','[]'::jsonb)) x where x <> p_member),
          'roles', case when k is null then roles else roles - k end, 'confirmed', coalesce(c->'confirmed','{}'::jsonb) - p_member, 'up', t), up = t
       where kind = 'circle' and id = p_from;
      insert into record_history(kind, rec_id, op, by_id, note) values ('circle', p_from, 'flyttad', bs_my_id(), (select name from members where id = p_member));
    end if;
  end if;
  if nullif(p_circle,'') is null then return null; end if;
  return bs_place(p_member, p_circle, false);
end $$;

/* Ledaren bekräftar att deltagaren är med. */
create or replace function confirm_member(p_circle text, p_member text) returns void
language plpgsql security definer set search_path = public as $$
declare c jsonb;
begin
  perform set_config('bs.circle', '1', true);
  if not bs_leads(p_circle) then raise exception 'Bara gruppens ledare bekräftar'; end if;
  select data into c from records where kind = 'circle' and id = p_circle and not del;
  if c is null or not coalesce(c->'members','[]'::jsonb) ? p_member then raise exception 'Personen är inte med i gruppen'; end if;
  update records set data = data || jsonb_build_object('confirmed', coalesce(data->'confirmed','{}'::jsonb) || jsonb_build_object(p_member, now_ms()), 'up', now_ms()),
         up = now_ms() where kind = 'circle' and id = p_circle;
end $$;

/* Fas 2 aktiveras av Gio (efter besked från Polki) — aldrig automatiskt. Ledaren och deltagarna får veta. */
create or replace function set_circle_phase(p_circle text, p_phase int, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare c jsonb; x text; mid text;
begin
  perform set_config('bs.circle', '1', true);
  if not bs_circle_admin() then raise exception 'Bara Rasmus och Gio ändrar fas'; end if;
  if p_phase not in (1, 2) then raise exception 'Fas 1 eller 2'; end if;
  select data into c from records where kind = 'circle' and id = p_circle and not del for update;
  if c is null then raise exception 'Gruppen finns inte'; end if;
  if coalesce((c->>'phase')::int, 1) = p_phase then return; end if;
  update records set data = data || jsonb_build_object('phase', p_phase, 'phaseAt', now_ms(), 'phaseNote', left(coalesce(p_note,''), 300), 'up', now_ms()),
         up = now_ms() where kind = 'circle' and id = p_circle;
  insert into record_history(kind, rec_id, op, by_id, note) values ('circle', p_circle, 'fas ' || p_phase, bs_my_id(), nullif(p_note,''));
  for mid in select distinct y from (select (select id from members where lower(name) = lower(c->>'leader') limit 1) y
                                     union all select jsonb_array_elements_text(coalesce(c->'members','[]'::jsonb))) z where y is not null loop
    perform bs_notify(mid, null, (c->>'n') || ': fas ' || p_phase,
      case when p_phase = 2 then 'Gruppen ' || (c->>'n') || ' går över till fas 2: ledaren och tre deltagare på varje träff.'
           else 'Gruppen ' || (c->>'n') || ' går tillbaka till fas 1: ledaren och två deltagare på varje träff.' end
      || ' Du ser vilka som är planerade till nästa träff i BANDOHQ.', 'circle', 'phase:' || p_circle || ':' || p_phase || ':' || mid);
  end loop;
end $$;

/* Ledaren eller Gio justerar nästa rotationssteg (t.ex. efter en inställd träff). */
create or replace function set_rotation_next(p_circle text, p_step int) returns void
language plpgsql security definer set search_path = public as $$
declare c jsonb; ph text; n int;
begin
  perform set_config('bs.circle', '1', true);
  if not bs_leads(p_circle) then raise exception 'Bara gruppens ledare eller Gio justerar rotationen'; end if;
  select data into c from records where kind = 'circle' and id = p_circle and not del for update;
  ph := coalesce(c->>'phase','1'); n := jsonb_array_length(bs_rot_steps(ph::int));
  if p_step is null or p_step < 0 or p_step >= n then raise exception 'Välj ett steg mellan 1 och %', n; end if;
  update records set data = bs_set_rot(data, ph, p_step) || jsonb_build_object('up', now_ms()), up = now_ms()
   where kind = 'circle' and id = p_circle;
  insert into record_history(kind, rec_id, op, by_id, note) values ('circle', p_circle, 'rotation', bs_my_id(), 'nästa träff: steg ' || (p_step + 1));
end $$;

/* Dokumenterat deltagarbyte på en kommande träff: vem ut, vem in, varför. */
create or replace function swap_planned(p_booking text, p_out text, p_in text, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb; c jsonb; pl jsonb; t bigint := now_ms();
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del for update;
  if d is null or coalesce(d->>'circleId','') = '' then raise exception 'Träffen finns inte'; end if;
  if not bs_leads(d->>'circleId') then raise exception 'Bara gruppens ledare eller Gio byter deltagare'; end if;
  if coalesce(d->>'status','') <> '' or bs_starts(d) <= now() then raise exception 'Bara kommande träffar'; end if;
  if length(trim(coalesce(p_reason,''))) < 3 then raise exception 'Skriv varför bytet görs'; end if;
  select data into c from records where kind = 'circle' and id = d->>'circleId';
  pl := bs_planned(p_booking);
  if not (pl->'ids') ? p_out then raise exception 'Personen är inte planerad till träffen'; end if;
  if (pl->'ids') ? p_in or not coalesce(c->'members','[]'::jsonb) ? p_in then raise exception 'Välj en annan deltagare i gruppen'; end if;
  d := d || jsonb_build_object('swaps', coalesce(d->'swaps','[]'::jsonb) || jsonb_build_object('out', p_out, 'in', p_in,
         'reason', left(trim(p_reason), 200), 'by', (bs_me()).name, 'at', t));
  perform bs_put_booking(d);
  insert into record_history(kind, rec_id, op, by_id, note) values ('booking', p_booking, 'deltagarbyte', bs_my_id(),
    (select name from members where id = p_out) || ' → ' || (select name from members where id = p_in) || ': ' || trim(p_reason));
  perform bs_notify(p_in, null, 'Du är planerad till ' || (c->>'n') || ' · ' || bs_when(d),
    'Du är planerad till träffen ' || bs_when(d) || ' med ' || (c->>'n') || ' (deltagarbyte).', 'circle', 'swap-in:' || p_booking || ':' || p_in);
  perform bs_notify(p_out, null, 'Ändring: ' || (c->>'n') || ' · ' || bs_when(d),
    'Du är inte längre planerad till träffen ' || bs_when(d) || ' med ' || (c->>'n') || '.', 'circle', 'swap-out:' || p_booking || ':' || p_out);
  return bs_planned(p_booking);
end $$;

/* SV:s e-tjänst: ledarens egen kvittens ("Rapportering inskickad") och cirkeladmins
   verifiering att SV har den — två olika saker, och bara för genomförda träffar. */
create or replace function report_receipt(p_booking text, p_undo boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  select data into d from records where kind = 'booking' and id = p_booking and not del for update;
  if d is null or coalesce(d->>'circleId','') = '' then raise exception 'Träffen finns inte'; end if;
  if not bs_leads(d->>'circleId') then raise exception 'Bara gruppens ledare kvitterar'; end if;
  if coalesce(d->>'status','') <> 'done' or bs_starts(d) > now() then raise exception 'Bara genomförda träffar kan kvitteras'; end if;
  if coalesce(p_undo, false) then return bs_put_booking(d - 'receipt'); end if;
  return bs_put_booking(d || jsonb_build_object('receipt', jsonb_build_object('by', (bs_me()).name, 'at', now_ms())));
end $$;
create or replace function sv_verify(p_booking text, p_ok boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  if not bs_circle_admin() then raise exception 'Bara Rasmus och Gio markerar verifierat av SV'; end if;
  select data into d from records where kind = 'booking' and id = p_booking and not del for update;
  if d is null or coalesce(d->>'status','') <> 'done' then raise exception 'Bara genomförda träffar'; end if;
  if not coalesce(p_ok, true) then return bs_put_booking(d - 'svVerified'); end if;
  return bs_put_booking(d || jsonb_build_object('svVerified', jsonb_build_object('by', (bs_me()).name, 'at', now_ms())));
end $$;
/* Status per grupp och rapporteringsperiod (YYYY-MM): ej påbörjad, pågår, klar, behöver hjälp —
   med kommentar, ansvarig och vem som senast ändrade. Ledaren (sin grupp) och cirkeladmin. */
create or replace function set_report_status(p_circle text, p_period text, p_status text, p_comment text default null, p_responsible text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('bs.circle', '1', true);
  if not bs_leads(p_circle) then raise exception 'Bara gruppens ledare eller Gio'; end if;
  if p_period !~ '^\d{4}-\d{2}$' then raise exception 'Ogiltig period'; end if;
  if p_status not in ('ej','pagar','klar','hjalp') then raise exception 'Ogiltig status'; end if;
  update records set data = data || jsonb_build_object('report', coalesce(data->'report','{}'::jsonb) || jsonb_build_object(p_period, jsonb_build_object('status', p_status,
      'comment', left(coalesce(nullif(trim(p_comment),''), ''), 400), 'responsible', left(coalesce(nullif(trim(p_responsible),''), ''), 60),
      'by', (bs_me()).name, 'at', now_ms()))) || jsonb_build_object('up', now_ms()), up = now_ms()
   where kind = 'circle' and id = p_circle and not del;
  if not found then raise exception 'Gruppen finns inte'; end if;
end $$;

/* Gruppernas regler när de sparas: högst fem grupper per ledare, högst fem personer per grupp,
   och en ny deltagare får inte redan vara med i en annan grupp. */
create or replace function bs_circle_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare gs int := coalesce((bs_ccfg('groupSize'))::text::int, 4); mx int := coalesce((bs_ccfg('leaderMaxGroups'))::text::int, 5);
        oldm jsonb := case when tg_op = 'UPDATE' then coalesce(old.data->'members','[]'::jsonb) else '[]'::jsonb end; x text; other text;
        mem jsonb := coalesce(new.data->'members','[]'::jsonb); roles jsonb; r int; k text;
begin
  /* roller, rotation, fas, bekräftelser och rapportstatus ändras bara via funktionerna — en
     vanlig sparning (t.ex. nytt namn från appen) skriver aldrig över dem med gamla värden */
  if tg_op = 'UPDATE' and coalesce(current_setting('bs.circle', true), '') <> '1' then
    foreach k in array array['roles','rot','phase','phaseAt','phaseNote','confirmed','report'] loop
      new.data := case when old.data ? k then new.data || jsonb_build_object(k, old.data->k) else new.data - k end;
    end loop;
  end if;
  /* rollerna 2, 3 … följer medlemslistan, hur gruppen än sparas: den som lämnat släpper sin
     roll, en ny får första lediga. Gamla grupper får roller i medlemslistans ordning. */
  if jsonb_typeof(mem) = 'array' then
    if jsonb_typeof(new.data->'roles') = 'object' then
      select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into roles from jsonb_each(new.data->'roles') where mem ? (value #>> '{}');
      for x in select jsonb_array_elements_text(mem) loop
        if not exists (select 1 from jsonb_each_text(roles) where value = x) then
          select min(i) into r from generate_series(2, jsonb_array_length(mem) + 1) i where not roles ? i::text;
          roles := roles || jsonb_build_object(r::text, x);
        end if;
      end loop;
    else
      roles := bs_circle_roles(new.data);
    end if;
    new.data := new.data || jsonb_build_object('roles', roles);
    if jsonb_typeof(new.data->'confirmed') = 'object' then
      new.data := new.data || jsonb_build_object('confirmed', (select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) from jsonb_each(new.data->'confirmed') where mem ? key));
    end if;
  end if;
  if new.del or not coalesce((new.data->>'active')::boolean, true) then return new; end if;
  if coalesce(new.data->>'leader','') <> '' and mx > 0
     and (tg_op = 'INSERT' or coalesce(old.data->>'leader','') is distinct from new.data->>'leader' or old.del) then
    if (select count(*) from records where kind = 'circle' and not del and id <> new.id and coalesce((data->>'active')::boolean, true)
          and lower(data->>'leader') = lower(new.data->>'leader')) >= mx then
      raise exception '% leder redan % grupper — högst % per ledare', new.data->>'leader', mx, mx;
    end if;
  end if;
  if jsonb_array_length(coalesce(new.data->'members','[]'::jsonb)) > gs
     and jsonb_array_length(coalesce(new.data->'members','[]'::jsonb)) > jsonb_array_length(oldm) then
    raise exception '% får högst % deltagare (% personer med ledaren)', coalesce(new.data->>'n','Gruppen'), gs, gs + 1;
  end if;
  for x in select jsonb_array_elements_text(coalesce(new.data->'members','[]'::jsonb)) except select jsonb_array_elements_text(oldm) loop
    select data->>'n' into other from records where kind = 'circle' and not del and id <> new.id and coalesce(data->'members','[]'::jsonb) ? x limit 1;
    if other is not null then raise exception '% är redan med i %', coalesce((select name from members where id = x), 'Personen'), other; end if;
  end loop;
  return new;
end $$;
drop trigger if exists records_circle_guard on records;
create trigger records_circle_guard before insert or update on records
  for each row when (new.kind = 'circle') execute function bs_circle_guard();

revoke all on function bs_meet_h(), bs_rot_steps(int), bs_circle_roles(jsonb), bs_planned(text), bs_planned_ids(text), bs_planned_names(text), bs_clean_avail(jsonb), bs_slot_avail(jsonb),
  bs_place(text, text, boolean), bs_auto_assign(text) from public, anon, authenticated;
revoke all on function set_my_avail(jsonb), place_member(text, text, text), confirm_member(text, text), set_circle_phase(text, int, text),
  set_rotation_next(text, int), swap_planned(text, text, text, text), report_receipt(text, boolean), sv_verify(text, boolean),
  set_report_status(text, text, text, text, text), complete_session(text, numeric, jsonb, text, text, text) from public, anon;
grant execute on function set_my_avail(jsonb), place_member(text, text, text), confirm_member(text, text), set_circle_phase(text, int, text),
  set_rotation_next(text, int), swap_planned(text, text, text, text), report_receipt(text, boolean), sv_verify(text, boolean),
  set_report_status(text, text, text, text, text), complete_session(text, numeric, jsonb, text, text, text) to authenticated;
