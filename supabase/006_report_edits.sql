-- 보고 수정 이력: 보고를 마친 뒤 또는 다음 날 내용을 바꾸면 수정 전 내용과 시각(서버)을 남김
alter table reports add column if not exists done_at timestamptz;
alter table reports add column if not exists edits jsonb not null default '[]'::jsonb;
create or replace function w_save(p_token uuid, p_sales jsonb, p_items jsonb, p_none boolean, p_memo text, p_date date default null) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := coalesce(p_date, kst_today()); r reports; it jsonb; sale jsonb; lines jsonb;
  clean jsonb := '[]'::jsonb; v_sales jsonb := '[]'::jsonb; tot numeric := 0; was_done boolean; v_memo text := nullif(trim(p_memo),''); v_edits jsonb;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  if d > kst_today() or d < kst_today() - 1 then raise exception '보고는 근무한 다음 날 밤 12시 전까지만 고칠 수 있어요'; end if;
  select * into r from reports where worker_id=wid and date=d for update;
  if r.id is null then raise exception '출근을 먼저 기록해 주세요'; end if;
  for sale in select * from jsonb_array_elements(coalesce(p_sales,'[]'::jsonb)) loop
    lines := '[]'::jsonb;
    for it in select * from jsonb_array_elements(coalesce(sale->'lines','[]'::jsonb)) loop
      lines := lines || clean_line(it);
    end loop;
    if jsonb_array_length(lines)=0 then raise exception '빈 판매 건이 있습니다. 품목을 넣거나 그 건을 지워 주세요'; end if;
    v_sales := v_sales || jsonb_build_object('lines',lines,'amt',(select sum((x->>'amt')::numeric) from jsonb_array_elements(lines) x));
    tot := tot + (select sum((x->>'amt')::numeric) from jsonb_array_elements(lines) x);
  end loop;
  for it in select * from jsonb_array_elements(coalesce(p_items,'[]'::jsonb)) loop
    clean := clean || clean_line(it);
  end loop;
  if p_none and jsonb_array_length(clean)>0 then raise exception '발주 없음과 품목을 함께 넣을 수 없습니다'; end if;
  -- 보고를 마친 뒤(또는 다음 날) 내용이 바뀌면 수정 이력으로 남김. 보고를 마치기 전 중간 저장은 이력에 안 남김
  was_done := r.done_at is not null or (r.clock_in is not null and r.clock_out is not null and r.memo is not null
              and (r.order_none or jsonb_array_length(coalesce(r.order_items,'[]'::jsonb))>0));
  v_edits := coalesce(r.edits,'[]'::jsonb);
  if (was_done or d < kst_today()) and (
       coalesce(r.sales_items,'[]'::jsonb) is distinct from v_sales or coalesce(r.order_items,'[]'::jsonb) is distinct from clean
       or coalesce(r.order_none,false) is distinct from coalesce(p_none,false) or r.memo is distinct from v_memo) then
    v_edits := v_edits || jsonb_build_object('at', now(), 'next_day', d < kst_today(),
      'before', jsonb_build_object('sales', r.sales, 'cnt', r.cnt, 'sales_items', coalesce(r.sales_items,'[]'::jsonb),
        'order_items', coalesce(r.order_items,'[]'::jsonb), 'order_none', coalesce(r.order_none,false), 'memo', r.memo));
    if jsonb_array_length(v_edits) > 20 then v_edits := v_edits - 0; end if;
  end if;
  update reports set sales_items=v_sales, sales=tot, cnt=jsonb_array_length(v_sales), order_items=clean, order_none=coalesce(p_none,false),
    memo=v_memo, edits=v_edits, updated_at=now(),
    done_at=coalesce(done_at, case when clock_in is not null and clock_out is not null and v_memo is not null
                                    and (coalesce(p_none,false) or jsonb_array_length(clean)>0) then now() end)
    where id=r.id returning * into r;
  return r_json(r);
end $$;

