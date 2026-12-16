-- 보고 수정 기한: 근무 당일 → 근무한 다음 날 23:59(한국 시각, 서버 기준)까지
-- 출퇴근 시각·사진은 여전히 고칠 수 없음 (w_punch는 그대로 오늘만)
create or replace function w_today(p_token uuid) returns json language plpgsql stable security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; y reports;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  select * into r from reports where worker_id=wid and date=d;
  select * into y from reports where worker_id=wid and date=d-1;
  return json_build_object(
    'worker', (select json_build_object('id',id,'name',name) from workers where id=wid),
    'date', d, 'server_now', now(),
    'schedule', coalesce((select json_agg(json_build_object('id',s.id,'pharmacy_id',s.pharmacy_id,'start',s.start_hm,'end',s.end_hm) order by s.start_hm)
                 from schedule s where s.worker_id=wid and s.date=d and not s.cancelled),'[]'::json),
    'pharmacies', coalesce((select json_agg(json_build_object('id',p.id,'name',p.name,'store',st.name,'lat',st.lat,'lng',st.lng) order by p.name)
                 from pharmacies p left join stores st on st.id=p.store_id where p.active),'[]'::json),
    'products', coalesce((select json_agg(json_build_object('id',id,'code',code,'name',name,'short',coalesce(nullif(short_name,''),name),'price',price,'cost',cost) order by coalesce(sort,999999), coalesce(nullif(short_name,''),name))
                 from products where active),'[]'::json),
    'report', case when r.id is null then null else r_json(r) end,
    'prev', case when y.id is null then null else r_json(y) end);
end $$;

drop function if exists w_save(uuid,jsonb,jsonb,boolean,text);
create or replace function w_save(p_token uuid, p_sales jsonb, p_items jsonb, p_none boolean, p_memo text, p_date date default null) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := coalesce(p_date, kst_today()); r reports; it jsonb; sale jsonb; lines jsonb;
  clean jsonb := '[]'::jsonb; v_sales jsonb := '[]'::jsonb; tot numeric := 0;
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
  update reports set sales_items=v_sales, sales=tot, cnt=jsonb_array_length(v_sales), order_items=clean, order_none=coalesce(p_none,false),
    memo=nullif(trim(p_memo),''), updated_at=now() where id=r.id returning * into r;
  return r_json(r);
end $$;

revoke all on function w_save(uuid,jsonb,jsonb,boolean,text,date) from public, anon, authenticated;
grant execute on function w_save(uuid,jsonb,jsonb,boolean,text,date) to anon;
