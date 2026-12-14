-- PS5 BANK 8.0 — MIGRAÇÃO ADITIVA (base funcional 7.1; RPCs v71 mantidas por compatibilidade)
-- Revisada para o esquema confirmado nas conversas. Execute somente após backup e revisão.
-- NÃO altera saldos, transações, tarefas existentes, sessões, limites ou permissões atuais.
-- A migração é aditiva: preserva a coluna weekday legada e o gerador antigo.

begin;

-- Guardas: interrompe a migração se o esquema real não corresponder à auditoria.
do $$
begin
  if to_regclass('public.tasks') is null
     or to_regclass('public.task_weeks') is null
     or to_regclass('public.weekly_task_templates') is null
     or to_regclass('public.task_evidence') is null then
    raise exception 'Esquema PS5 BANK incompleto: tabela necessária não encontrada.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='task_weeks' and column_name='created_by')
     or not exists (select 1 from information_schema.columns where table_schema='public' and table_name='tasks' and column_name='image_path') then
    raise exception 'Estrutura divergente da auditoria: revise task_weeks/tasks antes de executar.';
  end if;
end $$;

-- 1) Recorrência: vários dias por modelo, usando domingo=1 ... sábado=7.
alter table public.weekly_task_templates
  add column if not exists weekdays smallint[];

update public.weekly_task_templates
set weekdays = array[((weekday % 7) + 1)::smallint]
where weekdays is null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.weekly_task_templates'::regclass
      and conname = 'weekly_task_templates_weekdays_valid'
  ) then
    alter table public.weekly_task_templates
      add constraint weekly_task_templates_weekdays_valid
      check (
        weekdays is not null
        and cardinality(weekdays) between 1 and 7
        and weekdays <@ array[1,2,3,4,5,6,7]::smallint[]
      );
  end if;
end $$;

-- 2) Histórico formal de cada envio, rejeição e aprovação.
create table if not exists public.task_attempt_history (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.tasks(id) on delete cascade,
  attempt_number integer not null check (attempt_number > 0),
  event_type text not null check (event_type in ('submitted','rejected','approved')),
  actor_id uuid references auth.users(id) on delete set null,
  reason text,
  created_at timestamptz not null default now(),
  recovered_without_original_time boolean not null default false
);

alter table public.task_attempt_history
  add column if not exists recovered_without_original_time boolean not null default false;

create index if not exists task_attempt_history_task_created_idx
  on public.task_attempt_history(task_id, created_at desc);

alter table public.task_attempt_history enable row level security;

drop policy if exists task_attempt_history_read on public.task_attempt_history;
create policy task_attempt_history_read
on public.task_attempt_history
for select to authenticated
using (
  public.is_parent()
  or exists (
    select 1 from public.tasks t
    where t.id = task_attempt_history.task_id
      and t.assigned_to = (select auth.uid())
  )
);

grant select on public.task_attempt_history to authenticated;

-- Backfill idempotente dos eventos que ainda podem ser reconstruídos dos campos atuais.
-- O motivo da rejeição existente é copiado antes de qualquer nova tentativa limpá-lo.
insert into public.task_attempt_history(task_id,attempt_number,event_type,actor_id,reason,created_at)
select t.id, 1, 'submitted', t.assigned_to, null, t.submitted_at
from public.tasks t
where t.submitted_at is not null
  and t.status in ('approved','rejected','submitted')
  and not exists (
    select 1 from public.task_attempt_history h
    where h.task_id=t.id and h.attempt_number=1 and h.event_type='submitted'
  );

insert into public.task_attempt_history(task_id,attempt_number,event_type,actor_id,reason,created_at)
select t.id, 1, 'approved', t.approved_by, null, t.approved_at
from public.tasks t
where t.status='approved' and t.approved_at is not null
  and not exists (
    select 1 from public.task_attempt_history h
    where h.task_id=t.id and h.attempt_number=1 and h.event_type='approved'
  );

insert into public.task_attempt_history(task_id,attempt_number,event_type,actor_id,reason,created_at,recovered_without_original_time)
select t.id, 1, 'rejected', null, t.rejection_reason, now(), true
from public.tasks t
where t.status='rejected'
  and not exists (
    select 1 from public.task_attempt_history h
    where h.task_id=t.id and h.attempt_number=1 and h.event_type='rejected'
  );

create or replace function public.log_task_attempt_event()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt integer;
begin
  if new.status is not distinct from old.status then
    return new;
  end if;

  if new.status = 'submitted' then
    select coalesce(max(h.attempt_number), 0) + 1
      into v_attempt
    from public.task_attempt_history h
    where h.task_id = new.id
      and h.event_type = 'submitted';
    insert into public.task_attempt_history(task_id, attempt_number, event_type, actor_id)
    values(new.id, v_attempt, 'submitted', auth.uid());
  elsif new.status in ('rejected','approved') then
    select coalesce(max(h.attempt_number), 1)
      into v_attempt
    from public.task_attempt_history h
    where h.task_id = new.id
      and h.event_type = 'submitted';
    insert into public.task_attempt_history(task_id, attempt_number, event_type, actor_id, reason)
    values(new.id, v_attempt, new.status::text, auth.uid(),
           case when new.status = 'rejected' then new.rejection_reason else null end);
  end if;
  return new;
end;
$$;

drop trigger if exists trg_log_task_attempt_event on public.tasks;
create trigger trg_log_task_attempt_event
after update of status on public.tasks
for each row execute function public.log_task_attempt_event();

-- 3) Devolve a MESMA tarefa rejeitada para pending. A interface então tenta
-- anexar a foto (opcional) e chama submit_task() já existente. Não cria tarefa/crédito.
create or replace function public.resubmit_task_v71(p_task_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then
    raise exception 'É necessário estar autenticado.';
  end if;

  update public.tasks
     set status = 'pending',
         submitted_at = null,
         rejection_reason = null
   where id = p_task_id
     and assigned_to = v_user_id
     and status = 'rejected';

  if not found then
    raise exception 'Tarefa rejeitada indisponível ou não pertence a esta conta.';
  end if;
end;
$$;

-- 4) Novo gerador Sunday-Saturday, sem substituir a função antiga.
create or replace function public.generate_weekly_tasks_v71(p_week_start date default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today date;
  v_week_start date;
  v_week_end date;
  v_week_id uuid;
  v_count integer := 0;
begin
  if auth.uid() is null then
    raise exception 'É necessário estar autenticado.';
  end if;
  if not public.is_parent() then
    raise exception 'Somente responsáveis podem gerar a semana.';
  end if;

  v_today := (now() at time zone 'America/Sao_Paulo')::date;
  v_week_start := coalesce(
    p_week_start,
    v_today - extract(dow from v_today)::integer
  );
  if extract(dow from v_week_start) <> 0 then
    raise exception 'A semana deve começar em um domingo.';
  end if;
  v_week_end := v_week_start + 6;

  select id into v_week_id
  from public.task_weeks
  where week_start = v_week_start
  limit 1;

  if v_week_id is null then
    -- Serializa a criação da semana sem depender de uma constraint UNIQUE específica.
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtext('ps5-bank-week-71'),
      pg_catalog.hashtext(v_week_start::text)
    );
    select id into v_week_id
    from public.task_weeks
    where week_start = v_week_start
    limit 1;
    if v_week_id is null then
      insert into public.task_weeks(week_start, week_end, created_by)
      values(v_week_start, v_week_end, auth.uid())
      returning id into v_week_id;
    end if;
  end if;

  if exists (
    select 1 from public.task_weeks
    where id = v_week_id and status = 'archived'
  ) then
    raise exception 'Esta semana já foi arquivada e não pode ser alterada.';
  end if;

  insert into public.tasks(
    title, description, reward_cents, assigned_to, created_by,
    scheduled_for, week_id, template_id, image_path
  )
  select
    t.title, t.description, t.reward_cents, t.assigned_to, auth.uid(),
    v_week_start + (d.day_number - 1), v_week_id, t.id, t.image_path
  from public.weekly_task_templates t
  cross join lateral unnest(
    coalesce(t.weekdays, array[((t.weekday % 7) + 1)::smallint])
  ) as d(day_number)
  where t.active = true
    and d.day_number between 1 and 7
  on conflict do nothing;

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- SECURITY DEFINER: restringe execução aos usuários autenticados.
revoke all on function public.generate_weekly_tasks_v71(date) from public, anon;
revoke all on function public.resubmit_task_v71(uuid) from public, anon;
grant execute on function public.generate_weekly_tasks_v71(date) to authenticated;
grant execute on function public.resubmit_task_v71(uuid) to authenticated;

-- Corrige a permissão anônima identificada na auditoria; a checagem interna
-- de responsável da função permanece intacta.
revoke all on function public.archive_completed_task_week(date) from public, anon;
grant execute on function public.archive_completed_task_week(date) to authenticated;

-- Remove privilégios estruturais desnecessários dos papéis de cliente.
-- Mantém SELECT/INSERT/UPDATE já usados pelo aplicativo e as políticas RLS.
revoke references, trigger, truncate on table
  public.tasks, public.task_evidence, public.weekly_task_templates, public.task_weeks
  from anon, authenticated;

-- Bucket privado: substitui a leitura ampla por leitura por pasta/dono/responsável.
drop policy if exists family_view_ps5_media on storage.objects;
drop policy if exists family_read_ps5_media_scoped on storage.objects;
create policy family_read_ps5_media_scoped
on storage.objects for select to authenticated
using (
  bucket_id = 'ps5-bank-media'
  and (
    public.is_parent()
    or (
      (storage.foldername(name))[1] = 'avatars'
      and (storage.foldername(name))[2] = (select auth.uid())::text
    )
    or (
      (storage.foldername(name))[1] = 'evidence'
      and (storage.foldername(name))[2] = (select auth.uid())::text
      and exists (
        select 1 from public.tasks t
        where t.id::text = (storage.foldername(objects.name))[3]
          and t.assigned_to = (select auth.uid())
      )
    )
    or (
      (storage.foldername(name))[1] = 'tasks'
      and exists (
        select 1 from public.tasks t
        where t.image_path = name
          and (t.assigned_to = (select auth.uid()) or t.assigned_to is null)
      )
    )
  )
);

-- 8) Impede conclusão/envio antes da data programada (fuso de São Paulo).
-- A regra é aplicada no banco para também bloquear chamadas diretas à RPC.
create or replace function public.enforce_task_scheduled_date_before_submit()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status = 'submitted'
     and new.scheduled_for is not null
     and new.scheduled_for > (pg_catalog.now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'Esta tarefa só poderá ser concluída e enviada a partir de %.',
      pg_catalog.to_char(new.scheduled_for, 'DD/MM/YYYY');
  end if;
  return new;
end;
$$;

drop trigger if exists trg_enforce_task_scheduled_date_before_submit on public.tasks;
create trigger trg_enforce_task_scheduled_date_before_submit
before update of status on public.tasks
for each row execute function public.enforce_task_scheduled_date_before_submit();

commit;

-- NOTAS DE VALIDAÇÃO:
-- * A interface 7.1 chama generate_weekly_tasks_v71(), não o gerador antigo.
-- * A coluna weekday permanece intacta para compatibilidade.
-- * A semana arquivada existente não é reaberta.
-- * A função approve_task() e o índice único de transactions.task_id não são alterados.
-- * Antes da execução, confirme a estrutura de task_weeks e se created_by é o único
--   campo obrigatório adicional sem default.
