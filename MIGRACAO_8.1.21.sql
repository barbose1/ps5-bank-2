BEGIN;
CREATE OR REPLACE FUNCTION public.set_limits_8121(p_budget integer,p_weekday integer,p_weekend integer) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF auth.uid() IS NULL OR NOT coalesce(public.is_parent(),false) THEN RAISE EXCEPTION 'Acesso restrito'; END IF;
 IF p_budget IS NULL OR p_budget<0 OR p_weekday IS NULL OR p_weekday NOT BETWEEN 0 AND 1440 OR p_weekend IS NULL OR p_weekend NOT BETWEEN 0 AND 1440 THEN RAISE EXCEPTION 'Limites inválidos'; END IF;
 UPDATE public.family_settings SET daily_budget_cents=p_budget,weekday_ps5_minutes=p_weekday,weekend_ps5_minutes=p_weekend WHERE id=true;
 IF NOT FOUND THEN RAISE EXCEPTION 'Configuração não encontrada'; END IF;
END $$;
CREATE OR REPLACE FUNCTION public.claim_rejected_8121(p_task_id uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=auth.uid()) THEN RAISE EXCEPTION 'Acesso restrito'; END IF;
 UPDATE public.tasks SET assigned_to=auth.uid(),status='pending',submitted_at=NULL WHERE id=p_task_id AND status::text='rejected' AND archived_at IS NULL AND coalesce(scheduled_for,(created_at AT TIME ZONE 'America/Sao_Paulo')::date)=(now() AT TIME ZONE 'America/Sao_Paulo')::date AND NOT EXISTS(SELECT 1 FROM public.transactions WHERE task_id=p_task_id);
 IF NOT FOUND THEN RAISE EXCEPTION 'Tarefa indisponível'; END IF;
END $$;
REVOKE ALL ON FUNCTION public.set_limits_8121(integer,integer,integer),public.claim_rejected_8121(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_limits_8121(integer,integer,integer),public.claim_rejected_8121(uuid) TO authenticated;
COMMIT;
