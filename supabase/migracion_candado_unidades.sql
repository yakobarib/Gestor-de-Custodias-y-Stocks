-- Candado en la base de datos para las unidades entregadas (v8.21.0)
-- Ejecutar UNA vez en Supabase → SQL Editor, ANTES de publicar la v8.21.0.
-- Es seguro ejecutarlo más de una vez.
--
-- Qué arregla: hasta ahora cada PC calculaba el nuevo nº de unidades entregadas con lo que
-- tenía en pantalla y lo escribía tal cual. Si dos personas entregaban a la vez (o una pantalla
-- se había quedado antigua), una pisaba a la otra: de ahí vienen las entregadas que no cuadran
-- y las entregas de más. A partir de ahora:
--   1) La base de datos NO acepta unidades entregadas negativas ni mayores que las compradas.
--   2) Las unidades se SUMAN dentro de la base de datos (nunca se sobrescriben con un valor
--      calculado en pantalla), y la entrega y su suma se guardan juntas o no se guarda nada.
--   3) El nº de entrega lo asigna la base de datos con una secuencia: nunca se repite ni se
--      reutiliza, aunque dos personas entreguen en el mismo segundo o se borre una entrega.
--
-- Si algún dato actual incumple una regla, el script se detiene sin cambiar nada y lo explica.

begin;

-- 0) COMPROBACIÓN PREVIA: los datos actuales deben cumplir las reglas ---------------------
do $$
declare v integer;
begin
  select count(*) into v from public.custodias
    where uds_entregadas < 0 or uds_entregadas > uds_totales;
  if v > 0 then
    raise exception 'Hay % custodia(s) con unidades entregadas negativas o mayores que las totales. Corrígelas (Diagnóstico → Datos imposibles) y vuelve a ejecutar este script.', v;
  end if;

  select count(*) into v from public.entregas where uds <= 0;
  if v > 0 then
    raise exception 'Hay % entrega(s) con 0 o menos unidades. Corrígelas y vuelve a ejecutar este script.', v;
  end if;

  select count(*) into v from public.prestamos where uds <= 0;
  if v > 0 then
    raise exception 'Hay % préstamo(s) con 0 o menos unidades. Corrígelos y vuelve a ejecutar este script.', v;
  end if;

  select count(*) into v from (
    select num_entrega from public.entregas
    where anulada = false and num_entrega is not null and num_entrega <> ''
    group by num_entrega having count(*) > 1
  ) t;
  if v > 0 then
    raise exception 'Hay % número(s) de entrega repetido(s) entre las entregas vigentes. Corrígelos y vuelve a ejecutar este script.', v;
  end if;
end $$;

-- 1) REGLAS QUE LA BASE DE DATOS HACE CUMPLIR ---------------------------------------------
alter table public.custodias drop constraint if exists custodias_uds_entregadas_rango;
alter table public.custodias add constraint custodias_uds_entregadas_rango
  check (uds_entregadas >= 0 and uds_entregadas <= uds_totales);

alter table public.entregas drop constraint if exists entregas_uds_positivas;
alter table public.entregas add constraint entregas_uds_positivas check (uds > 0);

alter table public.prestamos drop constraint if exists prestamos_uds_positivas;
alter table public.prestamos add constraint prestamos_uds_positivas check (uds > 0);

-- Un nº de entrega solo puede estar en una entrega vigente (las anuladas conservan el del original)
create unique index if not exists entregas_num_entrega_vigente_uk
  on public.entregas (num_entrega)
  where anulada = false and num_entrega is not null and num_entrega <> '';

-- 2) SECUENCIA DE Nº DE ENTREGA -----------------------------------------------------------
create sequence if not exists public.seq_num_entrega;

-- Solo se inicializa la primera vez (después del número más alto que exista, anuladas incluidas)
do $$
begin
  if not (select is_called from public.seq_num_entrega) then
    perform setval(
      'public.seq_num_entrega',
      coalesce((select max(num_entrega::integer) from public.entregas where num_entrega ~ '^[0-9]+$'), 0) + 1,
      false
    );
  end if;
end $$;

-- 3) FUNCIONES: cada operación es una sola transacción ------------------------------------

-- Registra una o varias entregas (una entrega múltiple = varias líneas) y suma sus unidades a
-- cada custodia. Si alguna custodia se quedara sin unidades, no se guarda NADA.
-- p_sumar = false crea la entrega sin tocar el contador (regularizar una entrega que faltaba).
create or replace function public.registrar_entregas(p_entregas jsonb, p_sumar boolean default true)
returns jsonb
language plpgsql
as $$
declare
  r record;
  v_fila public.entregas%rowtype;
  v_entregas jsonb := '[]'::jsonb;
  v_contadores jsonb;
begin
  for r in
    select * from jsonb_to_recordset(p_entregas) as x(
      id text, custodia_id text, fecha text, uds integer, albaran text,
      operario text, notas text, grupo_entrega text)
  loop
    insert into public.entregas (id, custodia_id, fecha, uds, albaran, operario, notas, num_entrega, grupo_entrega)
    values (r.id, r.custodia_id, r.fecha, r.uds, r.albaran, r.operario, r.notas,
            lpad(nextval('public.seq_num_entrega')::text, 6, '0'), r.grupo_entrega)
    returning * into v_fila;
    v_entregas := v_entregas || to_jsonb(v_fila);

    if p_sumar then
      update public.custodias set uds_entregadas = uds_entregadas + r.uds where id = r.custodia_id;
      if not found then
        raise exception 'La custodia % ya no existe', r.custodia_id using errcode = 'P0002';
      end if;
    end if;
  end loop;

  select coalesce(jsonb_object_agg(c.id, c.uds_entregadas), '{}'::jsonb) into v_contadores
    from public.custodias c
    where c.id in (select y.custodia_id from jsonb_to_recordset(p_entregas) as y(custodia_id text));

  return jsonb_build_object('entregas', v_entregas, 'contadores', v_contadores);
end $$;

-- Registra un préstamo y suma sus unidades a la custodia.
create or replace function public.registrar_prestamo(p_prestamo jsonb)
returns jsonb
language plpgsql
as $$
declare
  r record;
  v_fila public.prestamos%rowtype;
  v_cont integer;
begin
  select * into r from jsonb_to_record(p_prestamo) as x(
    id text, custodia_id text, uds integer, cliente_deudor text, motivo text, fecha text, saldado boolean);

  insert into public.prestamos (id, custodia_id, uds, cliente_deudor, motivo, fecha, saldado)
  values (r.id, r.custodia_id, r.uds, r.cliente_deudor, r.motivo, r.fecha, coalesce(r.saldado, false))
  returning * into v_fila;

  update public.custodias set uds_entregadas = uds_entregadas + r.uds
    where id = r.custodia_id returning uds_entregadas into v_cont;
  if not found then
    raise exception 'La custodia % ya no existe', r.custodia_id using errcode = 'P0002';
  end if;

  return jsonb_build_object('prestamo', to_jsonb(v_fila), 'contador', v_cont);
end $$;

-- Salda un préstamo (solo una vez) y devuelve sus unidades a la custodia.
create or replace function public.saldar_prestamo(p_id text)
returns jsonb
language plpgsql
as $$
declare
  v_fila public.prestamos%rowtype;
  v_cont integer;
begin
  update public.prestamos set saldado = true
    where id = p_id and saldado = false returning * into v_fila;
  if not found then
    return jsonb_build_object('saldado', false);
  end if;

  update public.custodias set uds_entregadas = greatest(0, uds_entregadas - v_fila.uds)
    where id = v_fila.custodia_id returning uds_entregadas into v_cont;

  return jsonb_build_object('saldado', true, 'custodia_id', v_fila.custodia_id, 'contador', v_cont);
end $$;

-- Elimina una entrega y devuelve sus unidades a la custodia.
create or replace function public.eliminar_entrega(p_id text)
returns jsonb
language plpgsql
as $$
declare
  v_fila public.entregas%rowtype;
  v_cont integer;
begin
  delete from public.entregas where id = p_id returning * into v_fila;
  if not found then
    return jsonb_build_object('eliminada', false);
  end if;

  -- una línea anulada ya no contaba en el contador
  if not coalesce(v_fila.anulada, false) then
    update public.custodias set uds_entregadas = greatest(0, uds_entregadas - v_fila.uds)
      where id = v_fila.custodia_id returning uds_entregadas into v_cont;
  end if;

  return jsonb_build_object('eliminada', true, 'custodia_id', v_fila.custodia_id, 'contador', v_cont);
end $$;

-- Suma (o resta, con un nº negativo) unidades al contador de una custodia, de forma atómica.
-- Si se pasara de las compradas, la regla 1) lo rechaza; por debajo de 0 se queda en 0.
create or replace function public.ajustar_entregadas(p_custodia_id text, p_delta integer)
returns integer
language plpgsql
as $$
declare
  v_cont integer;
begin
  update public.custodias set uds_entregadas = greatest(0, uds_entregadas + p_delta)
    where id = p_custodia_id returning uds_entregadas into v_cont;
  if not found then
    raise exception 'La custodia % ya no existe', p_custodia_id using errcode = 'P0002';
  end if;
  return v_cont;
end $$;

-- 4) PERMISOS: solo usuarios con sesión iniciada pueden llamar a las funciones -------------
revoke all on function public.registrar_entregas(jsonb, boolean) from public, anon;
revoke all on function public.registrar_prestamo(jsonb)          from public, anon;
revoke all on function public.saldar_prestamo(text)              from public, anon;
revoke all on function public.eliminar_entrega(text)             from public, anon;
revoke all on function public.ajustar_entregadas(text, integer)  from public, anon;

grant execute on function public.registrar_entregas(jsonb, boolean) to authenticated;
grant execute on function public.registrar_prestamo(jsonb)          to authenticated;
grant execute on function public.saldar_prestamo(text)              to authenticated;
grant execute on function public.eliminar_entrega(text)             to authenticated;
grant execute on function public.ajustar_entregadas(text, integer)  to authenticated;

commit;

-- Para que la API reconozca las funciones nuevas sin esperar
notify pgrst, 'reload schema';
