-- =====================================================================
--  BANDOHQ — notiser (köas här, skickas av 05-utskick.sql)
--
--  Notiserna går inte att stänga av. De köas av triggers när något händer:
--    · ett pass bokas (orderbekräftelse till alla i sessionen)
--    · förfrågningar (cirkel, kund, ny kund), kvitton och svaren på dem
--    · avbokningar som kunder och deltagare gör själva (till crewet och de andra i passet)
--    · timmar som närmar sig 480 (vid 400, 440, 470 och 480)
--    · ändringar i agendan (samlade — högst en notis per halvtimme)
--    · påminnelse dagen innan ett pass (körs kl 17)
--  Utskicket väljer kanal: bekräftelser, förfrågningar, svar och inbjudningar
--  går alltid som mejl (och push till den som har det); påminnelser, timmar,
--  agenda och avbokningar går som push och bara som mejl om personen saknar push.
-- =====================================================================

/* v9: SMS-versionerna av funktionerna tas bort. */
drop function if exists sms_claim(int);
drop function if exists sms_done(bigint, boolean, int, text);
drop function if exists sms_done(bigint, boolean, int, text, text);
drop function if exists sms_stats();
drop function if exists sms_reminders_tick();
drop function if exists sms_reminders(date);
drop function if exists notify_policy();

/* Timmar i cirklarna, samma regel som appens hoursFor() och my_view. */
create or replace function bs_hours(p_member text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum((r.data->>'hours')::numeric), 0)
    from records r, jsonb_array_elements_text(coalesce(r.data->'present','[]')) p(pid)
   where r.kind = 'booking' and not r.del and r.data->>'status' = 'done' and p.pid = p_member
$$;
create or replace function bs_member_by_name(p_name text) returns text
language sql stable security definer set search_path = public as $$
  select id from members where lower(name) = lower(trim(coalesce(p_name,''))) and active limit 1
$$;
create or replace function bs_studio(p text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select data->>p from records where kind='setting' and id='studios'), 'studio ' || coalesce(p,''))
$$;
/* Rummet för ett pass: studions namn, eller den övriga studion (X) som skrivits in i place. */
create or replace function bs_room(d jsonb) returns text
language sql stable security definer set search_path = public as $$
  select case when d->>'studio' = 'X' then coalesce(nullif(trim(d->>'place'),''), 'övrig studio') else bs_studio(d->>'studio') end
$$;
/* ", THE BOOTH" — eller inget alls när studion inte är vald än (kundförfrågningar) */
create or replace function bs_studio_opt(p text) returns text
language sql stable security definer set search_path = public as $$
  select case when coalesce(p,'') = '' then '' else ', ' || bs_studio(p) end
$$;
create or replace function bs_when(d jsonb) returns text
language sql immutable as $$
  select bs_day((d->>'date')::date) || ' ' || (d->>'start') || '-' || (d->>'end')
$$;
create or replace function bs_first(p_member text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(split_part((select name from members where id = p_member), ' ', 1), '')
$$;

-- ---------------------------------------------------------------------
--  Händelser i posterna
-- ---------------------------------------------------------------------
/* Studioreglerna (artisten får dem när en session bekräftas, och ser dem i sina bokningar — STUDIO_RULES i appen). */
create or replace function bs_studio_rules_text() returns text
language sql immutable as $$
  select '📍 Råsundavägen 102' || E'\n\n' || 'Regler:' || E'\n'
    || '• Håll er i rummet. Chilla inte runt i lokalen.' || E'\n'
    || '• Ingen rökning utanför porten. Gå över gatan eller mot parken.' || E'\n'
    || '• Ingen nedskräpning.' || E'\n'
    || '• Kom i tid. Din tid börjar exakt när den börjar.' || E'\n'
    || '• Max 2 extra personer.'
$$;
create or replace function bs_notify_record() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  d jsonb := new.data;
  o jsonb := case when tg_op = 'UPDATE' then old.data else null end;
  actor text := bs_my_id();
  who text; rq text; rqname text; circ text; pid text; h numeric; th int; m record; win bigint;
  ids text[]; mid text; line text; lid text; yr int; tot numeric; mx numeric; lh record;
begin
  /* avbokning: en kund eller deltagare tar själv bort ett bokat pass (cancel_my_booking).
     De som fick orderbekräftelsen får veta det — och kundens producent (eller admins),
     så att crewet ser att tiden är ledig igen. */
  if new.del then
    /* ett inställt möte: deltagarna får veta (inte den som ställde in) */
    if new.kind = 'booking' and tg_op = 'UPDATE' and not old.del and coalesce(old.data->>'type','') = 'meeting'
       and coalesce(old.data->>'date','') ~ '^\d{4}-\d\d-\d\d$' and (old.data->>'date')::date >= (now() at time zone 'Europe/Stockholm')::date then
      d := old.data;
      for mid in select distinct x from unnest(array[bs_member_by_name(d->>'who')]
                   || array(select bs_member_by_name(x) from jsonb_array_elements_text(coalesce(d->'with','[]')) x)) x
                 where x is not null and x is distinct from actor loop
        perform bs_notify(mid, null, 'Inställt möte: ' || coalesce(nullif(d->>'title',''), 'Möte'),
          'Mötet ' || bs_when(d) || ' (' || coalesce(nullif(d->>'title',''), 'Möte') || ') är inställt.', 'meeting', 'meeting-del:' || new.id || ':' || mid);
      end loop;
      return new;
    end if;
    if new.kind = 'booking' and tg_op = 'UPDATE' and not old.del and coalesce(old.data->>'status','') = ''
       and coalesce(old.data->>'date','') ~ '^\d{4}-\d\d-\d\d$'
       and (old.data->>'date')::date >= (now() at time zone 'Europe/Stockholm')::date
       and (select role::text from members where id = actor) in ('customer','participant') then
      d := old.data; rq := d->>'reqBy';
      ids := array[bs_member_by_name(d->>'who'), rq]
          || array(select bs_member_by_name(x) from jsonb_array_elements_text(coalesce(d->'with','[]')) x);
      if coalesce(d->>'circleId','') <> '' then
        ids := ids || array(select jsonb_array_elements_text(coalesce(data->'members','[]'))
                              from records where kind='circle' and id = d->>'circleId');
      else
        ids := ids || coalesce((select array[producer] from members where id = actor and producer is not null),
                               array(select id from members where active and role::text in ('manager','admin')));
      end if;
      rqname := coalesce((select name from members where id = actor), 'Någon');
      for mid in select distinct x from unnest(ids) x where x is not null and x <> actor loop
        perform bs_notify(mid, null, 'Avbokat: ' || bs_when(d),
          rqname || ' har avbokat ' || bs_when(d) || case when coalesce(d->>'studio','') = '' then '' else ', ' || bs_room(d) end
          || coalesce(' (' || nullif(d->>'title','') || ')', '') || '. Tiden är ledig igen.',
          'cancel', 'cancel:' || new.id || ':' || mid);
      end loop;
    end if;
    return new;
  end if;

  if new.kind = 'booking' then
    if coalesce(d->>'date','') !~ '^\d{4}-\d\d-\d\d$' then return new; end if;
    /* möte: deltagarna får en notis när det bokas eller flyttas — inget av sessionernas flöden */
    if coalesce(d->>'type','') = 'meeting' then
      if (d->>'date')::date >= (now() at time zone 'Europe/Stockholm')::date
         and (o is null or (o->>'date', o->>'start', o->>'end', coalesce(o->>'studio',''), coalesce(o->>'place',''))
                is distinct from (d->>'date', d->>'start', d->>'end', coalesce(d->>'studio',''), coalesce(d->>'place','')))
      then
        line := bs_when(d) || ' · ' || case when coalesce(d->>'studio','') <> '' then bs_room(d)
                                            else coalesce(nullif(d->>'place',''), 'annan plats') end;
        for mid in select distinct x from unnest(array[bs_member_by_name(d->>'who')]
                     || array(select bs_member_by_name(x) from jsonb_array_elements_text(coalesce(d->'with','[]')) x)) x
                   where x is not null and x is distinct from actor loop
          perform bs_notify(mid, null, 'Möte: ' || coalesce(nullif(d->>'title',''), 'Möte') || ' · ' || bs_when(d),
            coalesce((select name from members where id = actor), d->>'who', 'Någon') || ' har bokat ett möte med dig: '
            || coalesce(nullif(d->>'title',''), 'Möte') || ' — ' || line || '.' || coalesce(E'\n\n' || nullif(d->>'note',''), ''),
            'meeting', 'meeting:' || new.id || ':' || mid || ':' || md5(line));
        end loop;
      end if;
      return new;
    end if;
    rq := d->>'reqBy';
    rqname := coalesce((select name from members where id = rq), d->>'who', 'Någon');

    /* orderbekräftelse: ett nytt bokat pass, eller en förfrågan som godkänns — till
       alla i sessionen. Bara pass från idag och framåt (en import av gamla pass
       ska inte mejla någon). Flera pass på en gång blir ett mejl per person. */
    if coalesce(d->>'status','') = '' and (o is null or o->>'status' = 'request')
       and (d->>'date')::date >= (now() at time zone 'Europe/Stockholm')::date then
      line := bs_when(d) || ' · ' || case when coalesce(d->>'studio','') <> '' then bs_room(d) else 'studio ej vald' end
              || coalesce(' · ' || nullif(d->>'title',''), '');
      ids := array[bs_member_by_name(d->>'who'), rq]
          || array(select bs_member_by_name(x) from jsonb_array_elements_text(coalesce(d->'with','[]')) x);
      if coalesce(d->>'circleId','') <> '' then
        /* cirkelträff: ledaren och de som är planerade enligt rotationen */
        ids := ids || bs_planned_ids(new.id);
        line := line || coalesce(' · planerade: ' || nullif(bs_planned_names(new.id), ''), '');
      end if;
      win := floor(extract(epoch from now()) / 120);
      for mid in select distinct x from unnest(ids) x where x is not null loop
        if exists (select 1 from members where id = mid and role::text = 'customer') then
          /* artisten: "Session bekräftad" med adressen och studioreglerna */
          perform bs_notify(mid, null, 'Session bekräftad ✅ ' || bs_when(d),
            'Hej ' || bs_first(mid) || '! Din session är bekräftad: ' || line || '.' || E'\n\n' || bs_studio_rules_text(),
            'confirmed', 'confirmed:' || new.id || ':' || mid);
          continue;
        end if;
        perform bs_notify_append(mid, null, 'Bokningsbekräftelse: ' || bs_when(d), 'Bokningsbekräftelse: %s sessioner',
          'Hej ' || bs_first(mid) || '! Det här är bokat i BANDOHQ:', line,
          'booked', 'booked:' || mid || ':' || win, interval '2 minutes');
      end loop;
    end if;

    /* ny förfrågan */
    if d->>'status' = 'request' and (o is null or coalesce(o->>'status','') <> 'request') then
      if coalesce(d->>'circleId','') <> '' then
        circ := (select data->>'n' from records where kind='circle' and id = d->>'circleId');
        who := bs_member_by_name(d->>'who');
        perform bs_notify(who, null, rqname || ' föreslår en tid för ' || coalesce(circ,'cirkeln'),
          rqname || ' föreslår ' || bs_when(d) || ' för ' || coalesce(circ,'cirkeln') || '. Svara i BANDOHQ.',
          'request', 'req:' || new.id || ':' || coalesce(who,''));
      else
        /* admins, och de producenter artisten valt — har hen inte valt någon: huvudproducenten */
        for m in select id from members where active and (role::text in ('manager','admin')
                   or (jsonb_array_length(coalesce(d->'with','[]'::jsonb)) > 0 and coalesce(d->'with','[]'::jsonb) ? name)
                   or (jsonb_array_length(coalesce(d->'with','[]'::jsonb)) = 0 and id = (select producer from members where id = rq))) loop
          perform bs_notify(m.id, null, 'Ny bokningsförfrågan från ' || rqname,
            'Ny bokningsförfrågan från ' || rqname || ': ' || bs_when(d) || bs_studio_opt(d->>'studio')
            || case when coalesce(d->>'note','') <> '' then '.' || E'\n\n' || 'Meddelande: ' || (d->>'note') else '' end
            || E'\n\n' || 'Svara i BANDOHQ.',
            'request', 'req:' || new.id || ':' || m.id);
        end loop;
        /* kvitto till kunden */
        if rq is not null then
          perform bs_notify(rq, null, 'Vi har tagit emot din förfrågan',
            'Hej ' || bs_first(rq) || '! Vi har tagit emot din förfrågan om ' || bs_when(d) || bs_studio_opt(d->>'studio')
            || '. Du får ett mejl när den är besvarad.',
            'received', 'rcv:' || new.id);
        end if;
      end if;
    end if;

    /* nej på en förfrågan (ett ja är en orderbekräftelse, ovan) */
    if o is not null and o->>'status' = 'request' and d->>'status' = 'declined' and rq is not null then
      perform bs_notify(rq, null, 'Tiden gick tyvärr inte',
        'Hej ' || bs_first(rq) || '! Tyvärr gick ' || bs_when(d) || ' inte. Föreslå gärna en annan tid i BANDOHQ.',
        'answer', 'ans:' || new.id);
    end if;

    /* timmar som närmar sig ramen — bara den högsta gränsen man passerat */
    if d->>'status' = 'done' and (o is null or o->>'status' is distinct from 'done'
        or o->'present' is distinct from d->'present' or o->>'hours' is distinct from d->>'hours') then
      for pid in select jsonb_array_elements_text(coalesce(d->'present','[]')) loop
        h := bs_hours(pid);
        th := case when h >= 480 then 480 when h >= 470 then 470 when h >= 440 then 440 when h >= 400 then 400 else null end;
        if th is not null then
          perform bs_notify(pid, null, 'Dina timmar i studiecirkeln', case when th = 480
              then 'Du har nått 480 timmar i studiecirkeln. Prata med din cirkelledare om vad som gäller nu.'
              else 'Du har ' || replace(regexp_replace(to_char(480 - h, 'FM9990.9'), '\.0?$', ''), '.', ',') || ' h kvar av dina 480 timmar i studiecirkeln.' end,
            'hours', 'hours:' || pid || ':' || th);
          if th = 480 then
            perform bs_notify(bs_member_by_name(d->>'who'), null, 'En deltagare har nått 480 timmar',
              coalesce((select name from members where id = pid), 'En deltagare') || ' har nått 480 timmar.',
              'hours', 'hours:' || pid || ':480:leader');
          end if;
        end if;
      end loop;
    end if;

    /* ledarens timbank (från leaderMaxFrom): bokade + genomförda timmar i år. Ledaren och
       admins får veta när en gräns passeras — en gång per gräns och år. */
    lid := nullif(d->>'leaderId','');
    if lid is not null and coalesce(d->>'status','') in ('','done') and coalesce(d->>'date','') ~ '^\d{4}-' then
      yr := left(d->>'date',4)::int; mx := (bs_ccfg('leaderMaxFrom'))::text::numeric;
      if yr >= mx then
        mx := (bs_ccfg('leaderYearMax'))::text::numeric;
        select * into lh from bs_leader_hours(lid, yr, null);
        tot := lh.done + lh.planned;
        select max(x::numeric) into h from (select jsonb_array_elements_text(bs_ccfg('warn')) x
                                              union all select mx::text) g where x::numeric <= tot;
        if h is not null then
          line := (select name from members where id = lid);
          for mid in select id from members where active and (id = lid or role::text in ('manager','admin')) loop
            perform bs_notify(mid, null, case when h >= mx then 'Timbanken är full' else 'Timbanken närmar sig gränsen' end,
              case when mid = lid then 'Du har ' else coalesce(line,'Ledaren') || ' har ' end
              || bs_fmt_h(tot) || ' av ' || bs_fmt_h(mx) || ' timmar ' || yr || ' bokade eller genomförda i studiecirklarna.'
              || case when h >= mx then ' Inga fler pass kan planeras i år.' else '' end,
              'hours', 'lhours:' || lid || ':' || yr || ':' || h || ':' || mid);
          end loop;
        end if;
      end if;
    end if;

  elsif new.kind = 'agenda' then
    /* bara nya eller ändrade uppgifter — att bocka av är ingen nyhet */
    if o is not null and o->>'text' is not distinct from d->>'text' and o->>'who' is not distinct from d->>'who' then
      return new;
    end if;
    win := floor(extract(epoch from now()) / 1800);
    /* allmänna agendan är gemensam: hela teamet får veta, aldrig en enskild */
    if coalesce(d->>'kind','') = 'general' then
      for m in select id from members where active and role::text in ('manager','admin','producer','camera')
                 and id is distinct from actor loop
        perform bs_notify_digest(m.id, 'Allmänna agendan har uppdaterats',
          'Allmänna agendan har uppdaterats: %s nya eller ändrade punkter. Se BANDOHQ.',
          'agenda', 'agenda-gen:' || m.id || ':' || floor(extract(epoch from now()) / 7200), interval '10 minutes');
      end loop;
    elsif coalesce(d->>'who','') <> '' then
      who := bs_member_by_name(d->>'who');
      if who is not null and who is distinct from actor then
        perform bs_notify_digest(who, 'Agendan har uppdaterats',
          'Agendan har uppdaterats: %s nya eller ändrade uppgifter för dig. Se BANDOHQ.',
          'agenda', 'agenda:' || who || ':' || win, interval '10 minutes');
      end if;
    else
      for m in select id from members where active and role::text in ('manager','admin','producer','camera')
                 and id is distinct from actor loop
        perform bs_notify_digest(m.id, 'Gemensamma agendan har uppdaterats',
          'Gemensamma agendan har uppdaterats: %s ändringar. Se BANDOHQ.',
          'agenda', 'agenda-all:' || m.id || ':' || floor(extract(epoch from now()) / 7200), interval '10 minutes');
      end loop;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists records_notify on records;
create trigger records_notify after insert or update on records for each row execute function bs_notify_record();

/* Ny kund via bokningssidan → admins och managern, och ett kvitto till kunden. */
create or replace function bs_notify_lead() returns trigger
language plpgsql security definer set search_path = public as $$
declare m record; tid text := bs_day(new.date) || ' ' || new.start_t || '-' || new.end_t;
begin
  for m in select id from members where active and role::text in ('manager','admin') loop
    perform bs_notify(m.id, null, 'Ny kund vill boka: ' || new.name,
      'Ny kund vill boka: ' || new.name || coalesce(' (' || nullif(concat_ws(', ', new.email, new.phone), '') || ')', '') || ', ' || tid
      || case when coalesce(new.message,'') <> '' then '.' || E'\n\n' || 'Meddelande: ' || new.message else '' end
      || E'\n\n' || 'Svara i BANDOHQ.',
      'lead', 'lead:' || new.id || ':' || m.id);
  end loop;
  perform bs_notify(null, new.email, 'Vi har tagit emot din förfrågan',
    'Hej ' || split_part(new.name,' ',1) || '! Tack — vi har tagit emot din förfrågan om ' || tid
    || '. Du får svar på mejlen så snart vi har tittat på den.',
    'received', 'lead-rcv:' || new.id);
  return new;
end $$;
drop trigger if exists leads_notify on leads;
create trigger leads_notify after insert on leads for each row execute function bs_notify_lead();

-- ---------------------------------------------------------------------
--  Påminnelser dagen innan
-- ---------------------------------------------------------------------
/* Alla som har ett pass dagen p_day: den som bokat, de som är med, cirkelns
   ledare och medlemmar, och kunden. Nyckeln innehåller datum och tid — flyttas
   passet kommer en ny påminnelse. */
create or replace function reminders(p_day date default null) returns int
language plpgsql security definer set search_path = public as $$
declare day date := coalesce(p_day, (now() at time zone 'Europe/Stockholm')::date + 1);
        b record; mid text; n int := 0; title text; ids text[];
begin
  for b in select id, data from records
            where kind = 'booking' and not del and data->>'date' = day::text
              and coalesce(data->>'status','') not in ('request','declined') loop
    ids := array[bs_member_by_name(b.data->>'who')]
        || array(select bs_member_by_name(x) from jsonb_array_elements_text(coalesce(b.data->'with','[]')) x);
    title := coalesce(nullif(b.data->>'title',''), 'Session');
    if coalesce(b.data->>'circleId','') <> '' then
      ids := ids || bs_planned_ids(b.id);
      title := title || coalesce(E'\n\n' || 'Planerade enligt rotationen: ' || nullif(bs_planned_names(b.id), ''), '');
    end if;
    for mid in select distinct x from unnest(ids) x where x is not null loop
      perform bs_notify(mid, null, 'Påminnelse: imorgon ' || (b.data->>'start') || '-' || (b.data->>'end'),
        'Påminnelse: imorgon ' || (b.data->>'start') || '-' || (b.data->>'end') || ' i '
        || bs_room(b.data) || ' - ' || title || '.', 'reminder',
        'remind:' || b.id || ':' || day || ':' || (b.data->>'start') || ':' || mid);
      n := n + 1;
    end loop;
  end loop;
  return n;
end $$;
/* Rapporteringen i SV:s e-tjänst: en genomförd träff utan ledarens kvittens ("Rapportering
   inskickad"). Två dagar före tidsgränsen (reportDays, 14) får ledaren och Gio (behörigheten
   circles — finns ingen, admin) en påminnelse; på dagen en brådskande. Efter det syns den som
   försenad i appen. Varje nivå skickas en gång per träff (dedupe-nyckeln). */
create or replace function report_reminders() returns int
language plpgsql security definer set search_path = public as $$
declare dl int := greatest(1, coalesce((bs_ccfg('reportDays'))::text::int, 14)); tod date := (now() at time zone 'Europe/Stockholm')::date;
        b record; c jsonb; lid text; age int; lvl text; n int := 0; mid text; subj text; body text; adm text[];
begin
  adm := array(select id from members where active and 'circles' = any(perms));
  if cardinality(adm) = 0 then adm := array(select id from members where active and role::text in ('manager','admin')); end if;
  for b in select r.id, r.data from records r
            where r.kind = 'booking' and not r.del and r.data->>'status' = 'done' and coalesce(r.data->>'circleId','') <> ''
              and not (r.data ? 'receipt') and coalesce(r.data->>'date','') ~ '^\d{4}-\d\d-\d\d$' loop
    age := tod - (b.data->>'date')::date;
    if age < dl - 2 or age > dl then continue; end if;
    lvl := case when age >= dl then 'urgent' else 'warn' end;
    select data into c from records where kind = 'circle' and id = b.data->>'circleId';
    lid := coalesce(nullif(b.data->>'leaderId',''), (select id from members where lower(name) = lower(c->>'leader') and active limit 1));
    subj := case when lvl = 'urgent' then 'Brådskande: rapportera ' else 'Påminnelse: rapportera ' end || coalesce(c->>'n', 'träffen') || ' · ' || bs_when(b.data);
    body := 'Träffen ' || bs_when(b.data) || ' med ' || coalesce(c->>'n', 'gruppen') || ' är inte rapporterad i SV:s e-tjänst ('
      || age || ' dagar sedan, tidsgränsen är ' || dl || ' dagar). Rapportera i e-tjänsten och tryck sedan "Rapportering inskickad" i BANDOHQ.';
    for mid in select distinct x from unnest(array[lid] || adm) x where x is not null loop
      perform bs_notify(mid, null, subj, body, 'report', 'rep-' || lvl || ':' || b.id || ':' || mid);
      n := n + 1;
    end loop;
  end loop;
  return n;
end $$;
/* Inför fredagsmötet (torsdag kväll): varje ledare med orapporterade träffar, och Gio med en sammanfattning. */
create or replace function friday_reminders(p_day date default null) returns int
language plpgsql security definer set search_path = public as $$
declare tod date := coalesce(p_day, (now() at time zone 'Europe/Stockholm')::date); l record; n int := 0; mid text; tot int; adm text[];
begin
  if extract(isodow from tod) <> 4 then return 0; end if;
  for l in select coalesce(nullif(r.data->>'leaderId',''), m.id) lid, count(*) k, min(r.data->>'date') oldest
             from records r left join records c on c.kind = 'circle' and c.id = r.data->>'circleId'
             left join members m on lower(m.name) = lower(c.data->>'leader')
            where r.kind = 'booking' and not r.del and r.data->>'status' = 'done' and coalesce(r.data->>'circleId','') <> '' and not (r.data ? 'receipt')
            group by 1 loop
    if l.lid is null then continue; end if;
    perform bs_notify(l.lid, null, 'Inför fredagsmötet: ' || l.k || case when l.k = 1 then ' träff' else ' träffar' end || ' att rapportera',
      'Du har ' || l.k || case when l.k = 1 then ' genomförd träff' else ' genomförda träffar' end || ' som inte är rapporterade i SV:s e-tjänst — den äldsta från '
      || to_char(l.oldest::date, 'YYYY-MM-DD') || '. Rapportera och kvittera i BANDOHQ före fredagsmötet.', 'report', 'fri:' || tod || ':' || l.lid);
    n := n + 1;
  end loop;
  select count(*) into tot from records where kind = 'booking' and not del and data->>'status' = 'done' and coalesce(data->>'circleId','') <> '' and not (data ? 'receipt');
  adm := array(select id from members where active and 'circles' = any(perms));
  if tot > 0 then
    foreach mid in array adm loop
      perform bs_notify(mid, null, 'Fredagsmötet: ' || tot || ' orapporterade träffar', 'Inför fredagsmötet: ' || tot
        || ' genomförda träffar är inte rapporterade i SV:s e-tjänst. Öppna Cirklar → Fredag i BANDOHQ.', 'report', 'fri-gio:' || tod || ':' || mid);
      n := n + 1;
    end loop;
  end if;
  return n;
end $$;
revoke all on function report_reminders(), friday_reminders(date) from public, anon, authenticated;
/* Körs varje timme av pg_cron; gör något först från kl 17 svensk tid.
   Dubbletter stoppas av dedupe-nyckeln, så det gör inget att den körs flera gånger. */
create or replace function reminders_tick() returns int
language plpgsql security definer set search_path = public as $$
declare n int := studio_check_reminders();            -- studiokontrollen: varje timme, efter passet
begin
  if extract(hour from now() at time zone 'Europe/Stockholm') < 9 then return n; end if;
  n := n + report_reminders();                          -- rapporteringen i SV:s e-tjänst: dag 12 och 14
  if extract(hour from now() at time zone 'Europe/Stockholm') < 17 then return n; end if;
  return n + reminders() + friday_reminders();
end $$;

-- ---------------------------------------------------------------------
--  För utskicket (edge-funktionen notify-send, med service_role)
-- ---------------------------------------------------------------------
/* Plockar ut det som ska skickas nu och låser det, så två körningar aldrig
   skickar samma notis. */
create or replace function outbox_claim(p_limit int default 50) returns setof outbox
language sql security definer set search_path = public as $$
  update outbox set attempts = attempts + 1, error = 'skickas', claimed_at = now()
   where id in (select id from outbox
                 where sent_at is null and send_after <= now() and attempts < 5
                   and (claimed_at is null or claimed_at < now() - interval '10 minutes')
                 order by id limit p_limit for update skip locked)
  returning *
$$;
create or replace function outbox_done(p_id bigint, p_ok boolean, p_error text, p_channel text default null)
returns void language sql security definer set search_path = public as $$
  update outbox set sent_at = case when p_ok then now() end, claimed_at = null, channel = p_channel,
         error = case when p_ok then null else left(p_error, 300) end
   where id = p_id
$$;

-- ---------------------------------------------------------------------
--  PUSH
--  Påminnelser, timmar och agenda går först som push till personens enheter,
--  och som mejl bara om ingen enhet tar emot dem. Allt annat går som mejl.
-- ---------------------------------------------------------------------
/* Enheten sparar sin prenumeration. Samma enhet med ett annat konto tar över raden. */
create or replace function save_push_sub(p_endpoint text, p_p256dh text, p_auth text, p_ua text default '')
returns void language plpgsql security definer set search_path = public as $$
declare mid text := bs_my_id();
begin
  if mid is null then raise exception 'Logga in först'; end if;
  if coalesce(p_endpoint !~ '^https://' or length(p_p256dh) < 80 or length(p_auth) < 16, true) then raise exception 'Ogiltig prenumeration'; end if;
  insert into push_subs(member_id, endpoint, p256dh, auth, ua) values (mid, p_endpoint, p_p256dh, p_auth, left(coalesce(p_ua,''),200))
  on conflict (endpoint) do update set member_id = mid, p256dh = excluded.p256dh, auth = excluded.auth,
    ua = excluded.ua, fails = 0, created_at = now();
end $$;
/* iPhone-appen sparar sin APNs-token. p_env = 'sandbox' för utvecklingsbyggen från Xcode,
   annars 'production' (TestFlight och App Store). */
create or replace function save_device_token(p_token text, p_env text default 'production')
returns void language plpgsql security definer set search_path = public as $$
declare mid text := bs_my_id(); tok text := lower(regexp_replace(coalesce(p_token,''), '[\s<>]', '', 'g'));
begin
  if mid is null then raise exception 'Logga in först'; end if;
  if tok !~ '^[0-9a-f]{64,200}$' then raise exception 'Ogiltig enhetstoken'; end if;
  insert into push_subs(member_id, endpoint, kind, ua)
  values (mid, 'apns:' || tok, case when p_env = 'sandbox' then 'apns-sandbox' else 'apns' end, 'iPhone-appen')
  on conflict (endpoint) do update set member_id = mid, kind = excluded.kind, fails = 0, created_at = now();
end $$;
create or replace function remove_push_sub(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from push_subs where endpoint = p_endpoint and member_id = bs_my_id()
$$;
/* Live Activity: telefonens push-to-start-token (inte samma som notistoken). */
create or replace function save_live_token(p_token text)
returns void language plpgsql security definer set search_path = public as $$
declare mid text := bs_my_id(); tok text := lower(regexp_replace(coalesce(p_token,''), '[\s<>]', '', 'g'));
begin
  if mid is null then raise exception 'Logga in först'; end if;
  if tok !~ '^[0-9a-f]{64,200}$' then raise exception 'Ogiltig enhetstoken'; end if;
  insert into live_tokens(token, member_id) values (tok, mid)
  on conflict (token) do update set member_id = mid, fails = 0, created_at = now();
end $$;
/* Av i profilen (eller utloggning): inga fler Live Activity till mina telefoner. */
create or replace function remove_live_tokens() returns void
language sql security definer set search_path = public as $$
  delete from live_tokens where member_id = bs_my_id()
$$;
/* För utskicket (varje minut): pass som just börjat, en rad per person i passet och telefon.
   I passet = den som bokat, de som är med, och för cirkelpass ledaren och deltagarna.
   Tio minuters fönster, så att en försenad körning inte tappar passet. */
create or replace function live_due() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('token', t.token, 'member', m.id, 'booking', r.id,
      'title', coalesce(nullif(r.data->>'title', ''), 'Session'), 'studio', bs_room(r.data),
      'color', case r.data->>'studio' when 'A' then '#7c3aed' when 'B' then '#0284c7' when 'C' then '#d97706' else '#ff3ebf' end,
      'who', coalesce(r.data->>'who', ''), 'start', extract(epoch from bs_starts(r.data)), 'end', extract(epoch from bs_ends(r.data)))
      order by r.id, m.id), '[]'::jsonb)
  from records r
  join members m on m.active and (lower(m.name) = lower(r.data->>'who')
       or coalesce(r.data->'with', '[]'::jsonb) ? m.name
       or (coalesce(r.data->>'circleId', '') <> '' and exists (select 1 from records c where c.kind = 'circle' and not c.del
             and c.id = r.data->>'circleId'
             and (coalesce(c.data->'members', '[]'::jsonb) ? m.id or lower(c.data->>'leader') = lower(m.name)))))
  join live_tokens t on t.member_id = m.id and t.fails < 5
  where r.kind = 'booking' and not r.del and bs_check_needed(r.data)
    and bs_starts(r.data) between now() - interval '10 minutes' and now() + interval '30 seconds'
    and bs_ends(r.data) > now() + interval '1 minute'
    and not exists (select 1 from live_sent s where s.booking_id = r.id and s.member_id = m.id)
$$;
/* Utskicket svarar per telefon: passet är skickat till personen, och token räknas som fungerande eller borta. */
create or replace function live_mark(p_booking text, p_member text, p_token text, p_ok boolean, p_gone boolean)
returns void language sql security definer set search_path = public as $$
  insert into live_sent(booking_id, member_id) values (p_booking, p_member) on conflict do nothing;
  delete from live_tokens where token = p_token and coalesce(p_gone, false);
  update live_tokens set last_ok = case when p_ok then now() else last_ok end,
         fails = case when p_ok then 0 else fails + 1 end
   where token = p_token;
$$;
/* Servernyckeln (publik) — enheten behöver den för att prenumerera. */
create or replace function push_public_key() returns text
language sql stable security definer set search_path = public as $$
  select data->>'publicKey' from records where kind = 'setting' and id = 'push' and not del
$$;
/* "Skicka en testnotis" i profilen — push om det är påslaget, annars mejl. */
create or replace function notify_test() returns void
language plpgsql security definer set search_path = public as $$
declare mid text := bs_my_id();
begin
  if mid is null then raise exception 'Logga in först'; end if;
  perform bs_notify(mid, null, 'Testnotis från BANDOHQ', 'Testnotis från BANDOHQ — det fungerar!', 'test', 'test:' || mid || ':' || now_ms());
end $$;

/* För utskicket (service_role): enheterna att skicka till, och resultatet. */
create or replace function push_targets(p_member text) returns setof push_subs
language sql stable security definer set search_path = public as $$
  select * from push_subs where member_id = p_member and fails < 5 order by id
$$;
create or replace function push_result(p_id bigint, p_ok boolean, p_gone boolean) returns void
language sql security definer set search_path = public as $$
  delete from push_subs where id = p_id and p_gone;
  update push_subs set last_ok = case when p_ok then now() else last_ok end,
         fails = case when p_ok then 0 else fails + 1 end
   where id = p_id and not p_gone;
$$;

/* Antal den här månaden, och vilka som får mejl i stället för push, för Crew-vyn. */
create or replace function notify_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not bs_is_admin() then raise exception 'Bara admin och manager'; end if;
  return (select jsonb_build_object(
      'mail', count(*) filter (where sent_at is not null and channel like '%mail%'),
      'push', count(*) filter (where sent_at is not null and channel like 'push%'),
      'queued', count(*) filter (where sent_at is null and attempts < 5),
      'failed', count(*) filter (where sent_at is null and attempts >= 5),
      'withPush', (select count(distinct member_id) from push_subs where fails < 5),
      'members', (select count(*) from members where active and user_id is not null),
      'noPush', (select coalesce(jsonb_agg(name order by name), '[]') from members m where active and user_id is not null
                   and not exists (select 1 from push_subs p where p.member_id = m.id and p.fails < 5)))
    from outbox where created_at >= date_trunc('month', now()));
end $$;

-- ---------------------------------------------------------------------
--  Stäng de interna funktionerna
--  Supabase låter alla anropa alla funktioner via API:t om man inte säger
--  annat. De här skriver eller läser förbi behörigheterna och får bara
--  användas inifrån andra funktioner — aldrig direkt.
-- ---------------------------------------------------------------------
revoke all on function bs_put_booking(jsonb) from public, anon, authenticated;
revoke all on function bs_clash(text, tsrange, text) from public, anon, authenticated;
revoke all on function bs_any_free(tsrange, text) from public, anon, authenticated;
revoke all on function bs_starts(jsonb) from public, anon, authenticated;
revoke all on function bs_three_hours(jsonb), bs_free_len(jsonb) from public, anon, authenticated;
revoke all on function bs_notify(text,text,text,text,text,text,interval,text) from public, anon, authenticated;
revoke all on function bs_notify_digest(text,text,text,text,text,interval) from public, anon, authenticated;
revoke all on function bs_notify_append(text,text,text,text,text,text,text,text,interval) from public, anon, authenticated;
revoke all on function bs_hours(text) from public, anon, authenticated;
revoke all on function bs_member_by_name(text) from public, anon, authenticated;
revoke all on function bs_first(text) from public, anon, authenticated;
revoke all on function bs_studio_opt(text) from public, anon, authenticated;
revoke all on function bs_room(jsonb) from public, anon, authenticated;
revoke all on function outbox_claim(int) from public, anon, authenticated;
revoke all on function outbox_done(bigint, boolean, text, text) from public, anon, authenticated;
revoke all on function push_targets(text) from public, anon, authenticated;
revoke all on function push_result(bigint, boolean, boolean) from public, anon, authenticated;
revoke all on function live_due() from public, anon, authenticated;
revoke all on function live_mark(text, text, text, boolean, boolean) from public, anon, authenticated;
revoke all on function save_live_token(text), remove_live_tokens() from public, anon;
grant execute on function save_live_token(text), remove_live_tokens() to authenticated;
revoke all on function push_public_key() from public;
grant execute on function push_public_key() to anon, authenticated;
revoke all on function reminders(date) from public, anon, authenticated;
revoke all on function reminders_tick() from public, anon, authenticated;
revoke all on function bs_notify_record() from public, anon, authenticated;
revoke all on function bs_studio_rules_text() from public, anon, authenticated;
revoke all on function bs_notify_lead() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function outbox_claim(int) to service_role;
    grant execute on function outbox_done(bigint, boolean, text, text) to service_role;
    grant execute on function push_targets(text) to service_role;
    grant execute on function push_result(bigint, boolean, boolean) to service_role;
    grant execute on function live_due(), live_mark(text, text, text, boolean, boolean) to service_role;
    grant select, update on outbox to service_role;
  end if;
end $$;
