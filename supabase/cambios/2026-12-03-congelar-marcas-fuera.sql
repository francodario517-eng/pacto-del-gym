-- Pacto del Gym: las marcas "no fue en el gym" ya no se borran solas con el tiempo (03-12)
--
-- Problema: checkin_status analiza sólo las marcas de los últimos 60 días. Una marca más vieja
-- quedaba "ok" sin más, así que una marca "fuera" (que cuenta como falta) pasaba sola a contar
-- como que fue a los 60 días: bajaban las faltas y las multas de meses ya cerrados.
--
-- Arreglo: cuando una marca "fuera" cumple 45 días, su estado se guarda en checkins.frozen_status
-- y desde ahí no cambia. Lo hace checkin_status cada vez que alguien abre la app, así que hay
-- 15 días de margen antes de que la marca salga de la ventana. La aprobación del organizador
-- sigue mandando sobre el estado guardado.
--
-- Se puede correr más de una vez. Se pega entero en Supabase > SQL Editor > Run.

-- 1) Dónde se guarda el estado congelado.
alter table public.checkins add column if not exists frozen_status text;
alter table public.checkins drop constraint if exists checkins_frozen_status_check;
alter table public.checkins add constraint checkins_frozen_status_check check (frozen_status in ('fuera'));

-- 2) El análisis de siempre, ahora como función interna. Único cambio: si la marca tiene
--    estado congelado, manda ese (después de la aprobación del organizador).
create or replace function public.checkin_status_live(p_from date, p_to date)
returns table (member uuid, day date, status text)
language sql stable security definer set search_path = '' as $$
  with conf as (select c.verify_m as r from public.config c where c.id = 1),
  gym as (select g.lat, g.lng from public.gym g where g.id = 1 and g.lat is not null and g.lng is not null),
  loc as (select l.member, l.day, l.lat, l.lng from public.checkin_locations l
          where l.day >= public.py_today() - 60),
  -- Para cada marca: cuántas marcas de la misma persona hay en ese lugar.
  nb as (
    select a.member, a.day, a.lat, a.lng, count(*) as n, max(b.day) as last
    from loc a
    join loc b on b.member = a.member
              and public.distance_m(a.lat, a.lng, b.lat, b.lng) <= (select r from conf)
    group by a.member, a.day, a.lat, a.lng),
  -- Su lugar habitual: el punto con más marcas cerca (si empatan, el más reciente).
  anchor as (
    select distinct on (nb.member) nb.member, nb.lat, nb.lng, nb.n
    from nb
    order by nb.member, nb.n desc, nb.last desc, nb.day desc),
  -- Centro del lugar habitual: el promedio de sus marcas. Se mide contra el promedio y no
  -- contra una marca suelta, porque cada marca tiene su propio error de GPS.
  center as materialized (
    select an.member, avg(b.lat) as lat, avg(b.lng) as lng
    from anchor an
    join loc b on b.member = an.member
              and public.distance_m(an.lat, an.lng, b.lat, b.lng) <= (select r from conf)
    group by an.member),
  -- Cada marca: si cae en el lugar habitual.
  cls as (
    select nb.member, nb.day, nb.n,
           public.distance_m(nb.lat, nb.lng, ce.lat, ce.lng) <= (select r from conf) as main
    from nb join center ce on ce.member = nb.member),
  -- Por persona: si marcó desde más de un lugar y si ya está claro cuál es el gym.
  -- "materialized": se calcula una vez por persona y no una vez por cada marca.
  decision as materialized (
    select an.member,
           exists (select 1 from cls x where x.member = an.member and not x.main) as several,
           an.n >= 3 and an.n - coalesce((select max(x.n) from cls x where x.member = an.member and not x.main), 0) >= 2 as decided
    from anchor an)
  select k.member, k.day,
         case when k.approved then 'ok'
              when k.frozen_status is not null then k.frozen_status
              when l.member is null then 'manual'
              when exists (select 1 from gym) then
                case when public.distance_m((select lat from gym), (select lng from gym), l.lat, l.lng) <= (select r from conf)
                     then 'ok' else 'fuera' end
              when cl.member is null then 'ok'          -- marca de hace más de 60 días
              when cl.main then case when d.several and not d.decided then 'analizando' else 'ok' end
              when d.decided then 'fuera'
              else 'analizando' end
  from public.checkins k
  left join public.checkin_locations l on l.member = k.member and l.day = k.day
  left join cls cl on cl.member = k.member and cl.day = k.day
  left join decision d on d.member = k.member
  where public.is_member() and k.day between p_from and p_to
$$;

-- 3) La que llama la app: congela las marcas "fuera" de 45 a 60 días y devuelve los estados.
-- Si dos personas abren la app a la vez, congela sólo una (las demás siguen de largo).
create or replace function public.checkin_status(p_from date, p_to date)
returns table (member uuid, day date, status text)
language plpgsql volatile security definer set search_path = '' as $$
#variable_conflict use_column
begin
  if not public.is_member() then return; end if;
  if pg_try_advisory_xact_lock(hashtext('pacto-congelar-marcas')) then
    update public.checkins k set frozen_status = s.status
    from public.checkin_status_live(public.py_today() - 60, public.py_today() - 45) s
    where k.member = s.member and k.day = s.day
      and k.frozen_status is null and s.status = 'fuera';
  end if;
  return query select s.member, s.day, s.status from public.checkin_status_live(p_from, p_to) s;
end $$;

-- 4) Permisos: la interna no se llama desde afuera.
revoke all on function public.checkin_status_live(date, date) from public, anon, authenticated;
revoke all on function public.checkin_status(date, date) from public, anon;
grant execute on function public.checkin_status(date, date) to authenticated;

-- 5) Congelar ya las marcas "fuera" que estén por vencer, y mostrar cómo quedaron todas.
--    (checkin_status sólo responde a alguien del reto: se llama como "dario".)
select set_config('request.jwt.claims',
  json_build_object('sub', (select id from public.profiles where username = 'dario'), 'role', 'authenticated')::text, false);
select count(*) as marcas_revisadas from public.checkin_status(public.py_today() - 400, public.py_today());
select set_config('request.jwt.claims', '', false);

select p.username, k.day, k.frozen_status, k.approved
from public.checkins k join public.profiles p on p.id = k.member
where k.frozen_status is not null
order by k.day, p.username;
