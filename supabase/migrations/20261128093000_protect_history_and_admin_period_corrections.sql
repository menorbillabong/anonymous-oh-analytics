-- Keep closed-period history until its automatic expiry and give administrators
-- a carefully validated way to repair dates for any account.
set lock_timeout = '5s';
set statement_timeout = '60s';

-- A signed-in account must never be able to remove its history card manually.
-- Scheduled clean-up and server-side recovery routines run without auth.uid().
create or replace function private.prevent_manual_archived_period_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is not null then
    raise exception 'ARCHIVED_PERIOD_MANUAL_DELETE_DISABLED' using errcode = '42501';
  end if;
  return old;
end;
$$;

drop trigger if exists prevent_manual_archived_period_delete on public.archived_periods;
create trigger prevent_manual_archived_period_delete
before delete on public.archived_periods
for each row execute function private.prevent_manual_archived_period_delete();

drop policy if exists "archives own active delete" on public.archived_periods;
revoke delete on table public.archived_periods from authenticated;

-- Capture normally creates a clean-up row. Recovery creates the archive for an
-- existing clean-up row, so it sets this local flag to avoid a duplicate row.
create or replace function private.capture_closed_period_post_cleanup()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
  v_today date := (now() at time zone 'America/Sao_Paulo')::date;
  v_enabled boolean := false;
  v_days integer := 40;
  v_cleanup_id bigint;
  v_expected integer;
  v_marked integer;
begin
  if coalesce(current_setting('app.skip_closed_period_capture', true), '') = 'true' then
    return new;
  end if;

  if v_actor is null or new.user_id is distinct from v_actor then
    raise exception 'ARCHIVED_PERIOD_AUTH_REQUIRED' using errcode = '42501';
  end if;
  if new.period_start is null
     or new.period_end is null
     or new.period_end < new.period_start
     or new.period_end > v_today then
    raise exception 'ARCHIVED_PERIOD_INVALID_DATES' using errcode = '22007';
  end if;
  if jsonb_typeof(new.posts_snapshot) is distinct from 'array'
     or coalesce(new.summary->>'posts', '') !~ '^[0-9]+$' then
    raise exception 'ARCHIVED_PERIOD_COUNTING_STATE_MISMATCH' using errcode = '40001';
  end if;
  v_expected := (new.summary->>'posts')::integer;
  if v_expected <= 0 or jsonb_array_length(new.posts_snapshot) <> v_expected then
    raise exception 'ARCHIVED_PERIOD_COUNTING_STATE_MISMATCH' using errcode = '40001';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(82431, pg_catalog.hashtext(new.user_id::text));
  if exists (
    select 1 from private.closed_period_post_cleanups cleanup
    where cleanup.user_id = new.user_id
      and cleanup.counting_reopened_at is null
      and daterange(cleanup.period_start, cleanup.period_end, '[]')
        && daterange(new.period_start, new.period_end, '[]')
  ) then
    raise exception 'ARCHIVED_PERIOD_ALREADY_CLOSED' using errcode = 'P0001';
  end if;

  select settings.auto_delete_enabled, settings.retention_days
  into v_enabled, v_days
  from private.closed_period_post_cleanup_settings settings
  where settings.id = 1;

  insert into private.closed_period_post_cleanups (
    archive_id, user_id, period_start, period_end, closed_at, retention_days, delete_after
  ) values (
    new.id, new.user_id, new.period_start, new.period_end, new.archived_at,
    case when coalesce(v_enabled, false) then coalesce(v_days, 40) else null end,
    case when coalesce(v_enabled, false)
      then new.archived_at + make_interval(days => coalesce(v_days, 40))
      else null
    end
  ) returning id into v_cleanup_id;

  perform set_config('app.closed_period_internal', 'true', true);
  update public.posts post
  set counting_excluded = true,
      counting_cleanup_id = v_cleanup_id
  where post.user_id = new.user_id
    and not post.counting_excluded
    and coalesce(
      (post.x_published_at at time zone 'America/Sao_Paulo')::date,
      post.published_at,
      (post.created_at at time zone 'America/Sao_Paulo')::date
    ) between new.period_start and new.period_end;
  get diagnostics v_marked = row_count;
  if v_marked <> v_expected then
    raise exception 'ARCHIVED_PERIOD_COUNTING_STATE_MISMATCH' using errcode = '40001';
  end if;
  perform private.recalculate_monthly_ranking(new.user_id, now());
  return new;
end;
$$;

-- Administrators can list a user's open and closed periods. The function uses
-- a private query so period dates are never exposed to ordinary accounts.
create or replace function public.admin_user_tracking_periods(p_target_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare actor uuid := auth.uid();
begin
  if actor is null or not private.is_admin(actor) then
    raise exception 'Administrative access required' using errcode = '42501';
  end if;
  if p_target_user is null or not exists (select 1 from auth.users where id = p_target_user) then
    raise exception 'Conta não encontrada.' using errcode = '22023';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'tracking_period_id', period.id,
      'start_date', period.start_date,
      'end_date', period.end_date,
      'opened_at', period.opened_at,
      'closed_at', period.closed_at,
      'archive_id', period.archive_id,
      'cleanup_id', cleanup.id,
      'history_available', archive.id is not null and archive.expires_at > now(),
      'posts_deleted_at', cleanup.posts_deleted_at,
      'counting_reopened_at', cleanup.counting_reopened_at,
      'restore_available', period.end_date is not null and archive.id is null
        and cleanup.id is not null and cleanup.posts_deleted_at is null
        and cleanup.counting_reopened_at is null
    ) order by period.opened_at desc, period.id desc)
    from public.tracking_periods period
    left join private.closed_period_post_cleanups cleanup
      on cleanup.user_id = period.user_id
      and cleanup.period_start = period.start_date
      and cleanup.period_end = period.end_date
    left join public.archived_periods archive on archive.id = period.archive_id
    where period.user_id = p_target_user
  ), '[]'::jsonb);
end;
$$;

create or replace function private.admin_write_period_audit(
  p_actor uuid, p_target uuid, p_action text, p_reason text, p_metadata jsonb
)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.admin_audit_logs(admin_user_id, target_user_id, action, reason, metadata)
  values (p_actor, p_target, p_action, p_reason, coalesce(p_metadata, '{}'::jsonb));
$$;

create or replace function public.admin_restore_missing_period_history(
  p_cleanup_id bigint,
  p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  cleanup private.closed_period_post_cleanups%rowtype;
  tracked public.tracking_periods%rowtype;
  restored_archive_id bigint;
  restored_posts jsonb;
  restored_posts_count integer;
  restored_views bigint;
  restored_likes bigint;
  restored_reposts bigint;
  restored_comments bigint;
  restored_special bigint;
  restored_base bigint;
  restored_views_reward bigint;
  restored_engagement_reward bigint;
  restored_raw bigint;
  restored_limit integer := 30000;
  restored_total bigint;
begin
  if actor is null or not private.is_admin(actor) then
    raise exception 'Administrative access required' using errcode = '42501';
  end if;
  if p_reason is null or char_length(trim(p_reason)) not between 3 and 500 then
    raise exception 'Informe um motivo entre 3 e 500 caracteres.' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(82432, hashtext(p_cleanup_id::text));
  select * into cleanup from private.closed_period_post_cleanups where id = p_cleanup_id for update;
  if cleanup.id is null then
    raise exception 'Período fechado não encontrado.' using errcode = 'P0002';
  end if;
  if cleanup.posts_deleted_at is not null or cleanup.counting_reopened_at is not null then
    raise exception 'Este período não pode ser restaurado porque suas publicações não estão mais fechadas.' using errcode = '22023';
  end if;
  if exists (select 1 from public.archived_periods where id = cleanup.archive_id) then
    raise exception 'O Histórico deste período já existe.' using errcode = '22023';
  end if;
  select * into tracked from public.tracking_periods
    where user_id = cleanup.user_id and start_date = cleanup.period_start and end_date = cleanup.period_end
    order by id desc limit 1 for update;
  if tracked.id is null then
    raise exception 'O vínculo do período não está disponível para restauração.' using errcode = '22023';
  end if;

  select
    coalesce(jsonb_agg(to_jsonb(post) order by coalesce(
      (post.x_published_at at time zone 'America/Sao_Paulo')::date,
      post.published_at,
      (post.created_at at time zone 'America/Sao_Paulo')::date
    ), post.id), '[]'::jsonb),
    count(*)::integer,
    coalesce(sum(post.views), 0)::bigint,
    coalesce(sum(post.likes), 0)::bigint,
    coalesce(sum(post.reposts), 0)::bigint,
    coalesce(sum(post.comments), 0)::bigint,
    coalesce(sum(post.special_reward), 0)::bigint
  into restored_posts, restored_posts_count, restored_views, restored_likes,
    restored_reposts, restored_comments, restored_special
  from public.posts post
  where post.user_id = cleanup.user_id
    and post.counting_cleanup_id = cleanup.id;

  restored_base := case when restored_posts_count >= 10 then 800 else 0 end;
  restored_views_reward := case
    when restored_views <= 1000 then 250 when restored_views <= 3000 then 750
    when restored_views <= 5000 then 1250 when restored_views <= 8000 then 2000
    when restored_views <= 10000 then 2500 when restored_views <= 15000 then 3750
    when restored_views <= 20000 then 5000 when restored_views <= 25000 then 6250
    when restored_views <= 30000 then 7500 else 12500
  end;
  restored_engagement_reward := restored_likes * 2;
  restored_raw := restored_base + restored_views_reward + restored_engagement_reward + restored_special;
  select case when cap_unlocked then crystalgin_limit else 30000 end
    into restored_limit from public.user_settings where user_id = cleanup.user_id;
  restored_limit := coalesce(restored_limit, 30000);
  restored_total := least(restored_raw, restored_limit);

  perform set_config('app.skip_closed_period_capture', 'true', true);
  insert into public.archived_periods(user_id, month, period_start, period_end, archived_at, expires_at, summary, posts_snapshot)
  values (
    cleanup.user_id, date_trunc('month', cleanup.period_start)::date,
    cleanup.period_start, cleanup.period_end, cleanup.closed_at,
    coalesce(cleanup.delete_after, cleanup.closed_at + interval '40 days'),
    jsonb_build_object('total',restored_total,'total_raw',restored_raw,'crystalgin_limit',restored_limit,'posts',restored_posts_count,'views',restored_views,'likes',restored_likes,'reposts',restored_reposts,'comments',restored_comments,'base',restored_base,'viewsReward',restored_views_reward,'engagementReward',restored_engagement_reward,'special',restored_special,'restored_from_closed_data',true),
    restored_posts
  ) returning id into restored_archive_id;

  update private.closed_period_post_cleanups set archive_id = restored_archive_id, updated_at = clock_timestamp()
    where id = cleanup.id;
  update public.tracking_periods set archive_id = restored_archive_id, corrected_at = clock_timestamp()
    where id = tracked.id;
  perform private.admin_write_period_audit(actor, cleanup.user_id, 'restore_period_history', trim(p_reason),
    jsonb_build_object('cleanup_id',cleanup.id,'archive_id',restored_archive_id,'period_start',cleanup.period_start,'period_end',cleanup.period_end));
  return jsonb_build_object('archive_id',restored_archive_id,'period_start',cleanup.period_start,'period_end',cleanup.period_end);
end;
$$;

create or replace function public.admin_correct_tracking_period(
  p_tracking_period_id bigint,
  p_start_date date,
  p_end_date date default null,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  today date := (now() at time zone 'America/Sao_Paulo')::date;
  tracked public.tracking_periods%rowtype;
  cleanup private.closed_period_post_cleanups%rowtype;
  archive public.archived_periods%rowtype;
  oldest_active date;
  post_count integer;
  total_views bigint;
  total_likes bigint;
  total_reposts bigint;
  total_comments bigint;
  total_special bigint;
  base_reward bigint;
  views_reward bigint;
  engagement_reward bigint;
  total_raw bigint;
  limit_value integer := 30000;
  total_value bigint;
  snapshot jsonb;
begin
  if actor is null or not private.is_admin(actor) then
    raise exception 'Administrative access required' using errcode = '42501';
  end if;
  if p_reason is null or char_length(trim(p_reason)) not between 3 and 500 then
    raise exception 'Informe um motivo entre 3 e 500 caracteres.' using errcode = '22023';
  end if;
  if p_start_date is null or p_start_date > today or (p_end_date is not null and (p_end_date < p_start_date or p_end_date > today)) then
    raise exception 'Datas inválidas.' using errcode = '22007';
  end if;

  select * into tracked from public.tracking_periods where id = p_tracking_period_id for update;
  if tracked.id is null then raise exception 'Período não encontrado.' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(82432, hashtext(tracked.user_id::text));

  if tracked.end_date is null then
    if p_end_date is not null then raise exception 'Um período aberto só permite corrigir a data de início.' using errcode = '22023'; end if;
    select min(coalesce((post.x_published_at at time zone 'America/Sao_Paulo')::date, post.published_at, (post.created_at at time zone 'America/Sao_Paulo')::date))
      into oldest_active from public.posts post where post.user_id=tracked.user_id and not post.counting_excluded;
    if oldest_active is not null and p_start_date > oldest_active then
      raise exception 'A data inicial deixaria publicações atuais fora do período (%).', oldest_active using errcode = '22023';
    end if;
    if exists (select 1 from private.closed_period_post_cleanups c where c.user_id=tracked.user_id and c.counting_reopened_at is null and p_start_date <= c.period_end) then
      raise exception 'A nova data cruza um período fechado.' using errcode = '22023';
    end if;
    update public.tracking_periods set start_date=p_start_date, corrected_at=clock_timestamp(), correction_count=correction_count+1 where id=tracked.id;
    perform private.admin_write_period_audit(actor,tracked.user_id,'correct_tracking_period',trim(p_reason),jsonb_build_object('tracking_period_id',tracked.id,'kind','open','start_date',p_start_date));
    return jsonb_build_object('tracking_period_id',tracked.id,'start_date',p_start_date,'end_date',null);
  end if;

  if p_end_date is null then raise exception 'Informe a data final do período fechado.' using errcode = '22007'; end if;
  select * into cleanup from private.closed_period_post_cleanups where user_id=tracked.user_id and period_start=tracked.start_date and period_end=tracked.end_date for update;
  if cleanup.id is null or cleanup.posts_deleted_at is not null or cleanup.counting_reopened_at is not null then
    raise exception 'Este período não pode ser corrigido porque seus dados fechados não estão mais disponíveis.' using errcode = '22023';
  end if;
  if exists (select 1 from private.closed_period_post_cleanups c where c.user_id=tracked.user_id and c.id<>cleanup.id and c.counting_reopened_at is null and daterange(c.period_start,c.period_end,'[]') && daterange(p_start_date,p_end_date,'[]'))
     or exists (select 1 from public.tracking_periods p where p.user_id=tracked.user_id and p.id<>tracked.id and p.end_date is null and p.start_date<=p_end_date) then
    raise exception 'As datas escolhidas cruzam outro período.' using errcode = '22023';
  end if;

  perform set_config('app.closed_period_internal','true',true);
  update public.posts set counting_excluded=false,counting_cleanup_id=null where counting_cleanup_id=cleanup.id;
  select coalesce(jsonb_agg(to_jsonb(post) order by coalesce((post.x_published_at at time zone 'America/Sao_Paulo')::date,post.published_at,(post.created_at at time zone 'America/Sao_Paulo')::date),post.id),'[]'::jsonb),count(*)::integer,coalesce(sum(post.views),0)::bigint,coalesce(sum(post.likes),0)::bigint,coalesce(sum(post.reposts),0)::bigint,coalesce(sum(post.comments),0)::bigint,coalesce(sum(post.special_reward),0)::bigint
    into snapshot,post_count,total_views,total_likes,total_reposts,total_comments,total_special
  from public.posts post where post.user_id=tracked.user_id and not post.counting_excluded and coalesce((post.x_published_at at time zone 'America/Sao_Paulo')::date,post.published_at,(post.created_at at time zone 'America/Sao_Paulo')::date) between p_start_date and p_end_date;
  base_reward:=case when post_count>=10 then 800 else 0 end;
  views_reward:=case when total_views<=1000 then 250 when total_views<=3000 then 750 when total_views<=5000 then 1250 when total_views<=8000 then 2000 when total_views<=10000 then 2500 when total_views<=15000 then 3750 when total_views<=20000 then 5000 when total_views<=25000 then 6250 when total_views<=30000 then 7500 else 12500 end;
  engagement_reward:=total_likes*2;
  total_raw:=base_reward+views_reward+engagement_reward+total_special;
  select case when cap_unlocked then crystalgin_limit else 30000 end into limit_value from public.user_settings where user_id=tracked.user_id;
  total_value:=least(total_raw,coalesce(limit_value,30000));
  update public.posts set counting_excluded=true,counting_cleanup_id=cleanup.id where user_id=tracked.user_id and not counting_excluded and coalesce((x_published_at at time zone 'America/Sao_Paulo')::date,published_at,(created_at at time zone 'America/Sao_Paulo')::date) between p_start_date and p_end_date;
  update private.closed_period_post_cleanups set period_start=p_start_date,period_end=p_end_date,updated_at=clock_timestamp() where id=cleanup.id;
  update public.tracking_periods set start_date=p_start_date,end_date=p_end_date,corrected_at=clock_timestamp(),correction_count=correction_count+1 where id=tracked.id;
  select * into archive from public.archived_periods where id=tracked.archive_id for update;
  if archive.id is not null then
    update public.archived_periods set month=date_trunc('month',p_start_date)::date,period_start=p_start_date,period_end=p_end_date,summary=jsonb_build_object('total',total_value,'total_raw',total_raw,'crystalgin_limit',coalesce(limit_value,30000),'posts',post_count,'views',total_views,'likes',total_likes,'reposts',total_reposts,'comments',total_comments,'base',base_reward,'viewsReward',views_reward,'engagementReward',engagement_reward,'special',total_special),posts_snapshot=snapshot where id=archive.id;
  end if;
  update public.google_sheets_user_config set sheet_month=to_char(date_trunc('month',p_end_date)::date+interval '1 month','YYYY-MM'),updated_at=now() where user_id=tracked.user_id and enabled and trim(sheet_tab_name)<>'';
  perform private.recalculate_monthly_ranking(tracked.user_id,now());
  perform private.admin_write_period_audit(actor,tracked.user_id,'correct_tracking_period',trim(p_reason),jsonb_build_object('tracking_period_id',tracked.id,'cleanup_id',cleanup.id,'kind','closed','start_date',p_start_date,'end_date',p_end_date,'posts',post_count));
  return jsonb_build_object('tracking_period_id',tracked.id,'start_date',p_start_date,'end_date',p_end_date,'posts',post_count);
end;
$$;

-- The account removal remains confirmed and backed up, but it is no longer
-- restricted to inactive accounts. Administrative and self-deletion remain blocked.
create or replace function private.admin_preview_account_review(p_target_user uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid; target auth.users; activity timestamptz; days integer;
begin
  actor:=private.require_account_review_admin();
  select * into target from auth.users where id=p_target_user;
  if not found then raise exception using errcode='22023',message='Conta não encontrada.'; end if;
  activity:=private.account_last_activity(p_target_user);
  select inactivity_days into days from public.account_cleanup_settings where id=1;
  return jsonb_build_object('user_id',target.id,'email',target.email,'last_activity_at',activity,'inactivity_days',days,
    'can_delete',target.id<>actor and not private.is_admin(target.id),
    'posts',(select count(*) from public.posts where user_id=target.id),
    'archives',(select count(*) from public.archived_periods where user_id=target.id));
end $$;

create or replace function private.admin_delete_reviewed_account(p_target_user uuid,p_confirmation text,p_reason text,p_expected_activity timestamptz)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='3s' set statement_timeout='30s' as $$
declare actor uuid; target auth.users; activity timestamptz; backup_id uuid; snapshot jsonb; table_rows jsonb; t record;
begin
  actor:=private.require_account_review_admin();
  select * into target from auth.users where id=p_target_user for update;
  if not found then raise exception using errcode='22023',message='Conta não encontrada. Atualize a lista antes de tentar novamente.'; end if;
  if target.id=actor or private.is_admin(target.id) then raise exception using errcode='42501',message='Contas administrativas são protegidas.'; end if;
  if p_confirmation is null or trim(p_confirmation) is distinct from target.email then raise exception using errcode='22023',message='Digite exatamente o e-mail indicado para confirmar.'; end if;
  if p_reason is null or length(trim(p_reason)) not between 3 and 500 then raise exception using errcode='22023',message='Informe um motivo entre 3 e 500 caracteres.'; end if;
  activity:=private.account_last_activity(target.id);
  if p_expected_activity is distinct from activity then raise exception using errcode='22023',message='A atividade da conta mudou. Faça uma nova revisão.'; end if;
  snapshot:=jsonb_build_object('format_version',1,'recovery_note','Restauração administrativa dos dados; login requer recriação segura e nova senha. Tokens e senhas não são incluídos.','auth_user',jsonb_build_object('id',target.id,'email',target.email,'phone',target.phone,'created_at',target.created_at,'last_sign_in_at',target.last_sign_in_at,'email_confirmed_at',target.email_confirmed_at,'raw_user_meta_data',target.raw_user_meta_data),'last_activity_at',activity,'tables','{}'::jsonb);
  for t in select n.nspname,c.relname from pg_class c join pg_namespace n on n.oid=c.relnamespace join pg_attribute a on a.attrelid=c.oid and a.attname='user_id' and not a.attisdropped where n.nspname in ('public','private') and c.relkind='r' and a.atttypid='uuid'::regtype order by n.nspname,c.relname loop
    execute format('select coalesce(jsonb_agg(to_jsonb(r)),''[]''::jsonb) from (select * from %I.%I where user_id=$1 for update) r',t.nspname,t.relname) into table_rows using target.id;
    snapshot:=jsonb_set(snapshot,array['tables',t.nspname||'.'||t.relname],table_rows);
  end loop;
  snapshot:=snapshot||jsonb_build_object('audit_logs',coalesce((select jsonb_agg(to_jsonb(l)) from public.admin_audit_logs l where l.target_user_id=target.id or l.post_id in(select id from public.posts where user_id=target.id)),'[]'::jsonb));
  insert into private.account_deletion_backups(target_user_id,created_by,reason,snapshot,transaction_id) values(target.id,actor,trim(p_reason),snapshot,txid_current()) returning id into backup_id;
  update public.admin_audit_logs set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object('preserved_target_user_id',target.id,'preserved_target_email',target.email),target_user_id=null where target_user_id=target.id;
  update public.admin_audit_logs set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object('preserved_post_id',post_id),post_id=null where post_id in(select id from public.posts where user_id=target.id);
  update public.user_moderation set updated_by=null where updated_by=target.id;
  update public.posts set admin_reviewed_by=null where admin_reviewed_by=target.id;
  update public.app_controls set updated_by=null where updated_by=target.id;
  update public.google_sheets_user_config set updated_by=null where updated_by=target.id;
  insert into public.admin_audit_logs(admin_user_id,action,reason,metadata) values(actor,'delete_inactive_account',trim(p_reason),jsonb_build_object('deleted_user_id',target.id,'email',target.email,'source','admin_confirmed_backup','backup_id',backup_id,'manual_any_account',true));
  delete from auth.sessions where user_id=target.id;
  delete from auth.users where id=target.id;
  update private.account_deletion_backups set deleted_at=clock_timestamp() where id=backup_id;
  return jsonb_build_object('deleted',true,'backup_id',backup_id);
end $$;

do $$ declare expression text; begin
  select pg_get_expr(conbin,conrelid) into expression from pg_constraint where conrelid='public.admin_audit_logs'::regclass and conname='admin_audit_logs_action_check';
  if expression is not null then
    alter table public.admin_audit_logs drop constraint admin_audit_logs_action_check;
    execute format('alter table public.admin_audit_logs add constraint admin_audit_logs_action_check check ((%s) or action in (%L,%L))',expression,'correct_tracking_period','restore_period_history');
  end if;
end $$;

revoke all on function public.admin_user_tracking_periods(uuid),public.admin_restore_missing_period_history(bigint,text),public.admin_correct_tracking_period(bigint,date,date,text) from public,anon;
grant execute on function public.admin_user_tracking_periods(uuid),public.admin_restore_missing_period_history(bigint,text),public.admin_correct_tracking_period(bigint,date,date,text) to authenticated;
notify pgrst,'reload schema';
