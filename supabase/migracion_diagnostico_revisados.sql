-- Hallazgos del Diagnóstico marcados como revisados (v8.19.0)
-- Ejecutar UNA vez en Supabase → SQL Editor, ANTES de publicar la v8.19.0.
--
-- Cuando alguien pulsa «✓ Marcar como revisado» en un hallazgo de nivel REVISAR o INFO,
-- se guarda aquí quién lo revisó, cuándo y una nota opcional. La columna «clave» identifica
-- el hallazgo por los registros a los que afecta y su texto: si los datos cambian, la clave
-- cambia y el hallazgo vuelve a avisar.
-- Si esta tabla no existe, la app funciona igual y el botón sale desactivado.

create table if not exists diagnostico_revisados (
  id            text primary key,
  clave         text not null unique,
  categoria     text,
  titulo        text,
  nota          text,
  revisado_por  text,
  created_at    timestamptz not null default now()
);

alter table diagnostico_revisados enable row level security;

drop policy if exists "auth_all_diagnostico_revisados" on diagnostico_revisados;
create policy "auth_all_diagnostico_revisados" on diagnostico_revisados for all
  using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
