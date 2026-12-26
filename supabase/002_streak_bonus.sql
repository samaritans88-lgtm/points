-- 연속 달성 보너스. 설정은 kp_config.streak_bonus =
--   {on, tiers:[{days,points}], repeat, skip_weekend, since:'YYYY-MM-DD'}  (없거나 on=false 면 아무것도 안 준다)
-- 달성한 날 = 그날 할 일이 있고 전부 승인됨. skip_weekend 면 토 · 일은 세지도 끊지도 않는다.
-- repeat 면 가장 긴 단계를 채운 다음 날부터 1일로 다시 센다. since 전 날짜에는 보너스를 주지 않는다.

-- 이미 준 보너스 기록(부모가 내역에서 지워도 다시 주지 않게, 두 번 지급 방지)
create table if not exists public.kp_streak_award(
  child_id int not null references public.kp_child(id) on delete cascade,
  day date not null,
  days int not null,
  points int not null,
  created_at timestamptz not null default now(),
  primary key (child_id, day, days)
);
alter table public.kp_streak_award enable row level security;
revoke all on public.kp_streak_award from public, anon, authenticated;

create or replace function public.kp_award_streak(p_child int)
 returns bigint[]
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  c jsonb; v_today date; v_since date; v_skip boolean; v_repeat boolean; v_len int;
  v_run date[] := '{}'; v_pos int; v_near date[]; v_ids bigint[] := '{}'; v_id bigint; d record; t record;
begin
  select v into c from public.kp_config where k = 'streak_bonus';
  if c is null or coalesce((c->>'on')::boolean, false) is not true then return v_ids; end if;
  v_skip := coalesce((c->>'skip_weekend')::boolean, true);
  v_repeat := coalesce((c->>'repeat')::boolean, true);
  v_today := (now() at time zone 'Asia/Seoul')::date;
  v_since := coalesce((c->>'since')::date, v_today);
  select max((x->>'days')::int) into v_len from jsonb_array_elements(c->'tiers') x;
  if v_len is null or v_len < 1 then return v_ids; end if;
  perform pg_advisory_xact_lock(20261226, p_child);

  for d in
    select g::date as day,
           (count(k.id) > 0 and count(k.id) = count(k.id) filter (where k.status = 'approved')) as ok
      from generate_series(v_today - 400, v_today, interval '1 day') g
      left join public.kp_todo k on k.child_id = p_child and k.todo_date = g::date
     where not (v_skip and extract(isodow from g) >= 6)
     group by g order by g
  loop
    if not d.ok then v_run := '{}'; continue; end if;
    v_run := v_run || d.day;
    if d.day < v_since then continue; end if;
    v_pos := cardinality(v_run);
    if v_repeat then v_pos := (v_pos - 1) % v_len + 1; end if;
    for t in select (x->>'days')::int as days, max((x->>'points')::int) as points
               from jsonb_array_elements(c->'tiers') x
              where (x->>'days')::int = v_pos and (x->>'points')::int > 0 group by 1
    loop
      -- 늦은 승인으로 날짜가 밀려도 같은 단계를 두 번 주지 않는다: 같은 연속 안(반복이면 최근 한 바퀴 안)에 준 적이 있으면 건너뜀
      v_near := case when v_repeat then v_run[greatest(1, cardinality(v_run) - v_len + 1):] else v_run end;
      if exists (select 1 from public.kp_streak_award a
                  where a.child_id = p_child and a.days = t.days
                    and a.day >= v_near[1]
                    and (not v_repeat or a.day <= d.day + v_len)) then continue; end if;
      insert into public.kp_streak_award(child_id, day, days, points) values (p_child, d.day, t.days, t.points);
      insert into public.kp_entry(child_id, occurred_on, kind, label, raw_points, weight, points, category, source)
      values (p_child, d.day, 'earn', '🔥 '||t.days||'일 연속 달성 보너스', t.points, 1.0, t.points, '연속 달성', 'streak')
      returning id into v_id;
      v_ids := v_ids || v_id;
    end loop;
  end loop;
  return v_ids;
end $function$;
revoke all on function public.kp_award_streak(int) from public, anon, authenticated;

-- 묶음 승인 뒤에 연속 달성 보너스를 확인하고, 같은 알림 하나에 같이 알려 준다.
create or replace function public.kp_approve_batch(p_pin text, p_todo_ids bigint[] default '{}', p_req_ids bigint[] default '{}')
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r record; v_entry bigint; v_entries bigint[] := '{}'; v_bal int; v_sum int; v_n int; v_bonus int; v_kids int[] := '{}'; v_kid int;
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
    if not (r.child_id = any(v_kids)) then v_kids := v_kids || r.child_id; end if;
  end loop;

  foreach v_kid in array v_kids loop
    v_entries := v_entries || public.kp_award_streak(v_kid);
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
  for r in select child_id, count(*) filter (where source is distinct from 'streak') n, sum(points) p, max(id) last_id,
                  string_agg(label||' +'||points, ', ' order by (source is not distinct from 'streak') desc, id) items
             from public.kp_entry where id = any(v_entries) group by child_id loop
    select balance into v_bal from public.kp_balance where child_id = r.child_id;
    perform public.kp_notify(jsonb_build_object('target','child','child_id',r.child_id,
      'title', '🎉 +'||r.p||'점 받았어요'||case when r.n > 1 then ' ('||r.n||'개)' else '' end,
      'body', case when length(r.items) > 120 then left(r.items,120)||'…' else r.items end||' · 잔액 '||v_bal||'점',
      'tag','batch-'||r.last_id));
  end loop;

  select count(*) filter (where source is distinct from 'streak'),
         coalesce(sum(points) filter (where source is distinct from 'streak'),0),
         coalesce(sum(points) filter (where source = 'streak'),0)
    into v_n, v_sum, v_bonus from public.kp_entry where id = any(v_entries);
  return jsonb_build_object('ok', true, 'count', v_n, 'points', v_sum, 'bonus', v_bonus);
end $function$;

revoke all on function public.kp_approve_batch(text, bigint[], bigint[]) from public;
grant execute on function public.kp_approve_batch(text, bigint[], bigint[]) to anon, authenticated;
