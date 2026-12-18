BEGIN;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS archived_at timestamptz, ADD COLUMN IF NOT EXISTS archived_by uuid, ADD COLUMN IF NOT EXISTS archive_kind text;
CREATE OR REPLACE FUNCTION public.guard_task_deadline_8119() RETURNS trigger LANGUAGE plpgsql SET search_path=public AS $$
BEGIN
 IF (NEW.status::text IN ('pending','submitted') AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.assigned_to IS DISTINCT FROM OLD.assigned_to)) THEN
 IF OLD.archived_at IS NOT NULL OR coalesce(OLD.scheduled_for,(OLD.created_at AT TIME ZONE 'America/Sao_Paulo')::date) <> (now() AT TIME ZONE 'America/Sao_Paulo')::date THEN RAISE EXCEPTION 'Tarefa fora do prazo ou arquivada'; END IF;
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS guard_task_deadline_8119 ON public.tasks;
CREATE TRIGGER guard_task_deadline_8119 BEFORE UPDATE ON public.tasks FOR EACH ROW EXECUTE FUNCTION public.guard_task_deadline_8119();
CREATE OR REPLACE FUNCTION public.archive_task_8119(p_task_id uuid,p_kind text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF auth.uid() IS NULL OR NOT coalesce(public.is_parent(),false) THEN RAISE EXCEPTION 'Acesso restrito'; END IF;
 IF p_kind NOT IN ('archive','exclude') OR p_kind IS NULL THEN RAISE EXCEPTION 'Ação inválida'; END IF;
 UPDATE public.tasks SET archived_at=now(),archived_by=auth.uid(),archive_kind=p_kind WHERE id=p_task_id AND archived_at IS NULL AND status::text IN ('available','pending','rejected') AND coalesce(scheduled_for,(created_at AT TIME ZONE 'America/Sao_Paulo')::date)<(now() AT TIME ZONE 'America/Sao_Paulo')::date;
 IF NOT FOUND THEN RAISE EXCEPTION 'Somente tarefas vencidas não aprovadas podem ser arquivadas'; END IF;
END $$;
REVOKE ALL ON FUNCTION public.archive_task_8119(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.archive_task_8119(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.set_avatar_8119(p_path text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Entre na conta'; END IF;
 IF p_path IS NOT NULL AND p_path !~ '^preset:8119-[0-9]{2}$' AND p_path NOT LIKE 'avatars/'||auth.uid()::text||'/%' THEN RAISE EXCEPTION 'Imagem inválida'; END IF;
 UPDATE public.profiles SET avatar_path=p_path WHERE id=auth.uid();
END $$;
REVOKE ALL ON FUNCTION public.set_avatar_8119(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_avatar_8119(text) TO authenticated;
COMMIT;
