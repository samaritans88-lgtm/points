-- 골라서 한번에 승인 + 아이에게 알림 한 번만.
-- 1) kp_push_trg: 묶음 승인 중(kp.quiet=1)에는 건별 알림을 보내지 않는다. 나머지는 기존과 같다.
create or replace function public.kp_push_trg()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_name text; v_bal int;
begin
  if current_setting('kp.quiet', true) = '1' then return new; end if;

  select name into v_name from public.kp_child where id = new.child_id;
  v_name := coalesce(v_name,'아이');

  if tg_table_name='kp_request' then
    if tg_op='INSERT' and new.status='pending' then
      perform public.kp_notify(jsonb_build_object('target','parent',
        'title', '📝 '||v_name||' 신청',
        'body', coalesce(new.label,'')||' · '||case when new.kind='spend' then '사용 ' else '적립 ' end||new.raw_points||'점 — 승인해 주세요',
        'tag','req-'||new.id));
    elsif tg_op='UPDATE' and old.status='pending' and new.status='rejected' then
      perform public.kp_notify(jsonb_build_object('target','child','child_id',new.child_id,
        'title','🙅 신청이 반려됐어요','body',coalesce(new.label,''),'tag','req-'||new.id));
    end if;

  elsif tg_table_name='kp_todo' then
    if old.status='open' and new.status='done' then
      perform public.kp_notify(jsonb_build_object('target','parent',
        'title','✅ '||v_name||' 할 일 완료',
        'body', coalesce(new.label,'')||' (+'||coalesce(new.points,0)||'점) 승인 대기',
        'tag','todo-'||new.id));
    elsif old.status='done' and new.status='rejected' then
      perform public.kp_notify(jsonb_build_object('target','child','child_id',new.child_id,
        'title','🔁 다시 확인해 보자','body',coalesce(new.label,'')||' — 승인되지 않았어요','tag','todo-'||new.id));
    end if;

  elsif tg_table_name='kp_entry' then
    select balance into v_bal from public.kp_balance where child_id = new.child_id;
    perform public.kp_notify(jsonb_build_object('target','child','child_id',new.child_id,
      'title', case when new.points>=0 then '🎉 +'||new.points||'점 받았어요' else '💸 '||new.points||'점 사용' end,
      'body', coalesce(new.label,'')||coalesce(' · 잔액 '||v_bal||'점',''),
      'tag','entry-'||new.id));
  end if;
  return new;
end $function$;

-- 2) 고른 할 일 · 점수 신청을 한번에 승인. 이미 승인된 것은 건너뛴다(두 번 지급 방지).
create or replace function public.kp_approve_batch(p_pin text, p_todo_ids bigint[] default '{}', p_req_ids bigint[] default '{}')
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r record; v_entry bigint; v_entries bigint[] := '{}'; v_bal int; v_sum int; v_n int;
begin
  if not public.kp_check_pin(p_pin) then
    return jsonb_build_object('ok', false, 'error', 'PIN이 맞지 않습니다.');
  end if;
  perform set_config('kp.quiet', '1', true);

  for r in select * from public.kp_todo
            where id = any(p_todo_ids) and status <> 'approved' order by id for update loop
    insert into public.kp_entry(child_id, occurred_on, kind, label, raw_points, weight, points, category, source)
    values (r.child_id, r.todo_date, 'earn', r.label, r.points, 1.0, r.points, '할 일', 'todo')
    returning id into v_entry;
    update public.kp_todo set status='approved', decided_at=now(), entry_id=v_entry where id=r.id;
    v_entries := v_entries || v_entry;
  end loop;

  for r in select * from public.kp_request
            where id = any(p_req_ids) and status = 'pending' and kind = 'earn' order by id for update loop
    insert into public.kp_entry(child_id, kind, label, raw_points, weight, points, category, memo, source)
    values (r.child_id, 'earn', r.label, r.raw_points, 1.0, r.raw_points, r.category, r.memo, 'request')
    returning id into v_entry;
    update public.kp_request set status='approved', decided_at=now(), entry_id=v_entry where id=r.id;
    v_entries := v_entries || v_entry;
  end loop;

  perform set_config('kp.quiet', '', true);

  -- 아이마다 알림 한 번
  for r in select child_id, count(*) n, sum(points) p, max(id) last_id,
                  string_agg(label||' +'||points, ', ' order by id) items
             from public.kp_entry where id = any(v_entries) group by child_id loop
    select balance into v_bal from public.kp_balance where child_id = r.child_id;
    perform public.kp_notify(jsonb_build_object('target','child','child_id',r.child_id,
      'title', '🎉 +'||r.p||'점 받았어요'||case when r.n > 1 then ' ('||r.n||'개)' else '' end,
      'body', case when length(r.items) > 120 then left(r.items,120)||'…' else r.items end||' · 잔액 '||v_bal||'점',
      'tag','batch-'||r.last_id));
  end loop;

  select count(*), coalesce(sum(points),0) into v_n, v_sum from public.kp_entry where id = any(v_entries);
  return jsonb_build_object('ok', true, 'count', v_n, 'points', v_sum);
end $function$;

revoke all on function public.kp_approve_batch(text, bigint[], bigint[]) from public;
grant execute on function public.kp_approve_batch(text, bigint[], bigint[]) to anon, authenticated;
