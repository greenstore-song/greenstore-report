-- 008: 하루에 약국 여러 곳 근무 (오전·오후 등)
-- 근무자 한 명이 같은 날 약국마다 따로 출근·퇴근하고 보고할 수 있게 합니다.
-- 기존 앱과도 호환됩니다(보고 저장 시 근무 건을 안 주면 그날 마지막 건에 저장).

alter table reports add column if not exists seq int not null default 1;
alter table reports drop constraint if exists reports_worker_id_date_key;
create unique index if not exists reports_worker_date_seq on reports(worker_id, date, seq);

-- 오늘·어제 보고를 근무 건별로 모두 내려줌 (report/prev는 마지막 건: 예전 앱 호환)
create or replace function w_today(p_token uuid) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; y reports;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  select * into r from reports where worker_id=wid and date=d order by seq desc limit 1;
  select * into y from reports where worker_id=wid and date=d-1 order by seq desc limit 1;
  return json_build_object(
    'worker', (select json_build_object('id',id,'name',name) from workers where id=wid),
    'date', d, 'server_now', now(),
    'schedule', coalesce((select json_agg(json_build_object('id',s.id,'pharmacy_id',s.pharmacy_id,'start',s.start_hm,'end',s.end_hm) order by s.start_hm)
                 from schedule s where s.worker_id=wid and s.date=d and not s.cancelled),'[]'::json),
    -- 보안: 전체 거래처 목록은 주지 않음. 오늘 내 일정의 약국과 오늘·어제 내 보고에 있는 약국만
    'pharmacies', coalesce((select json_agg(json_build_object('id',p.id,'name',p.name,'store',st.name,'lat',st.lat,'lng',st.lng) order by p.name)
                 from pharmacies p left join stores st on st.id=p.store_id
                 where p.id in (select s.pharmacy_id from schedule s where s.worker_id=wid and s.date=d and not s.cancelled)
                    or p.id in (select x.pharmacy_id from reports x where x.worker_id=wid and x.date between d-1 and d)),'[]'::json),
    'my_places', coalesce((select json_agg(json_build_object('name',x.custom_place,'addr',x.custom_addr) order by x.last desc) from (
                 select distinct on (custom_place) custom_place, custom_addr, date as last from reports
                 where worker_id=wid and pharmacy_id is null and custom_place is not null and date >= d - 365
                 order by custom_place, date desc) x),'[]'::json),
    'products', coalesce((select json_agg(json_build_object('id',id,'code',code,'name',name,'short',coalesce(nullif(short_name,''),name),'price',price,'cost',cost) order by coalesce(sort,999999), coalesce(nullif(short_name,''),name))
                 from products where active),'[]'::json),
    'report', case when r.id is null then null else r_json(r) end,
    'prev', case when y.id is null then null else r_json(y) end,
    'reports', coalesce((select json_agg(r_json(x) order by x.seq) from reports x where x.worker_id=wid and x.date=d),'[]'::json),
    'prevs', coalesce((select json_agg(r_json(x) order by x.seq) from reports x where x.worker_id=wid and x.date=d-1),'[]'::json));
end $$;

-- 출근: 앞 근무를 퇴근했으면 새 근무 건으로 출근. 퇴근: 아직 퇴근 안 한 근무 건에 기록
create or replace function w_punch(p_token uuid, p_kind text, p_pharmacy text, p_photo text, p_thumb text, p_lat double precision, p_lng double precision, p_acc double precision, p_place text default null, p_addr text default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; sid text; n int;
  v_place text := nullif(trim(coalesce(p_place,'')),''); v_addr text := nullif(trim(coalesce(p_addr,'')),'');
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  if p_photo is null or p_thumb is null then raise exception '사진이 없습니다'; end if;
  perform pg_advisory_xact_lock(hashtext('w_punch:'||wid));
  select * into r from reports where worker_id=wid and date=d order by seq desc limit 1 for update;
  if p_kind='in' then
    if r.id is not null and r.clock_out is null then raise exception '지금 근무를 먼저 퇴근해 주세요'; end if;
    if nullif(p_pharmacy,'') is not null then
      select id into sid from schedule where worker_id=wid and date=d and pharmacy_id=p_pharmacy and not cancelled
        and id not in (select shift_id from reports where worker_id=wid and date=d and shift_id is not null)
        order by start_hm limit 1;
      if sid is null then
        select id into sid from schedule where worker_id=wid and date=d and pharmacy_id=p_pharmacy and not cancelled limit 1;
      end if;
      if sid is null then raise exception '오늘 내 일정에 있는 근무지만 고를 수 있어요. 아니면 근무지를 직접 입력해 주세요'; end if;
      v_place := null; v_addr := null;
    else
      if v_place is null or length(v_place) < 2 then raise exception '근무지(약국 이름)를 입력해 주세요'; end if;
      v_place := left(v_place, 60); v_addr := left(v_addr, 120);
    end if;
    select coalesce(max(seq),0)+1 into n from reports where worker_id=wid and date=d;
    insert into reports(worker_id,date,seq,pharmacy_id,custom_place,custom_addr,shift_id,off_schedule,clock_in,clock_in_photo,clock_in_thumb,clock_in_lat,clock_in_lng,clock_in_acc)
      values (wid,d,n,nullif(p_pharmacy,''),v_place,v_addr,sid,sid is null,now(),p_photo,p_thumb,p_lat,p_lng,p_acc)
      returning * into r;
  elsif p_kind='out' then
    if r.id is null or r.clock_in is null then raise exception '출근 먼저 기록해 주세요'; end if;
    if r.clock_out is not null then raise exception '이미 퇴근이 기록되었습니다'; end if;
    update reports set clock_out=now(), clock_out_photo=p_photo, clock_out_thumb=p_thumb,
      clock_out_lat=p_lat, clock_out_lng=p_lng, clock_out_acc=p_acc, updated_at=now() where id=r.id returning * into r;
  else raise exception 'bad kind'; end if;
  return r_json(r);
end $$;

-- 보고 저장: p_id로 근무 건을 고름(없으면 그날 마지막 건)
drop function if exists w_save(uuid,jsonb,jsonb,boolean,text,date);
create or replace function w_save(p_token uuid, p_sales jsonb, p_items jsonb, p_none boolean, p_memo text, p_date date default null, p_id uuid default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare wid text := w_auth(p_token); d date := coalesce(p_date, kst_today()); r reports; it jsonb; sale jsonb; lines jsonb;
  clean jsonb := '[]'::jsonb; v_sales jsonb := '[]'::jsonb; tot numeric := 0; was_done boolean; v_memo text := nullif(trim(p_memo),''); v_edits jsonb;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  if p_id is not null then
    select * into r from reports where id=p_id and worker_id=wid for update;
    if r.id is not null then d := r.date; end if;
  else
    select * into r from reports where worker_id=wid and date=d order by seq desc limit 1 for update;
  end if;
  if d > kst_today() or d < kst_today() - 1 then raise exception '보고는 근무한 다음 날 밤 12시 전까지만 고칠 수 있어요'; end if;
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
revoke all on function w_save(uuid,jsonb,jsonb,boolean,text,date,uuid) from public, anon, authenticated;
grant execute on function w_save(uuid,jsonb,jsonb,boolean,text,date,uuid) to anon;

-- 내 실적: 근무일은 날짜 기준으로 셈 (하루 두 곳이어도 1일)
create or replace function w_stats(p_token uuid) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); m0 date := date_trunc('month', kst_today())::date;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  return json_build_object(
    'month', (select json_build_object('days',count(distinct date),'sales',coalesce(sum(sales),0),'cnt',coalesce(sum(cnt),0),
        'order',coalesce(sum((select sum((x->>'amt')::numeric) from jsonb_array_elements(order_items) x)),0),
        'done',count(*) filter (where clock_in is not null and clock_out is not null and memo is not null and (order_none or jsonb_array_length(order_items)>0)))
      from reports where worker_id=wid and date>=m0),
    'prev', (select json_build_object('days',count(distinct date),'sales',coalesce(sum(sales),0),'cnt',coalesce(sum(cnt),0))
      from reports where worker_id=wid and date>=(m0 - interval '1 month')::date and date<m0),
    'top', coalesce((select json_agg(t) from (
        select coalesce(p.short_name, l->>'name') as name, sum((l->>'qty')::numeric) as qty, sum((l->>'amt')::numeric) as amt
        from reports r cross join jsonb_array_elements(r.sales_items) s cross join jsonb_array_elements(s->'lines') l left join products p on p.id=l->>'product_id'
        where r.worker_id=wid and r.date>=m0 group by 1 order by 3 desc limit 5) t),'[]'::json),
    'recent', coalesce((select json_agg(x order by x->>'date' desc) from (
        select json_build_object('date',r.date,'pharmacy',coalesce(p.name,r.custom_place),'clock_in',r.clock_in,'clock_out',r.clock_out,'sales',r.sales,'cnt',r.cnt,
          'order',(select coalesce(sum((x->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) x),'order_none',r.order_none,
          'memo',r.memo is not null,'off',r.off_schedule) x
        from reports r left join pharmacies p on p.id=r.pharmacy_id where r.worker_id=wid and r.date<d order by r.date desc, r.seq desc limit 10) t),'[]'::json));
end $$;
