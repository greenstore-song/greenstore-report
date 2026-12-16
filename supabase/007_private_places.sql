-- 근무지 보안: 근무자에게 전체 거래처 목록을 보여주지 않음
-- 오늘 내 일정에 있는 약국만 고르고, 일정이 없으면 근무지를 직접 입력(관리자 앱에서 점검)
alter table reports alter column pharmacy_id drop not null;
alter table reports add column if not exists custom_place text;
alter table reports add column if not exists custom_addr text;
create or replace function r_json(r reports) returns json language sql stable as $$
  select json_build_object('id',r.id,'date',r.date,'pharmacy_id',r.pharmacy_id,'off_schedule',r.off_schedule,
   'clock_in',r.clock_in,'clock_in_thumb',r.clock_in_thumb,'clock_in_lat',r.clock_in_lat,'clock_in_lng',r.clock_in_lng,
   'clock_out',r.clock_out,'clock_out_thumb',r.clock_out_thumb,'clock_out_lat',r.clock_out_lat,'clock_out_lng',r.clock_out_lng,
   'sales',r.sales,'cnt',r.cnt,'sales_items',r.sales_items,'order_items',r.order_items,'order_none',r.order_none,'memo',r.memo,'custom_place',r.custom_place,'custom_addr',r.custom_addr,
   'server_now', now()) $$;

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
    -- 보안: 전체 거래처 목록은 주지 않음. 오늘 내 일정의 약국과 내 보고에 있는 약국만
    'pharmacies', coalesce((select json_agg(json_build_object('id',p.id,'name',p.name,'store',st.name,'lat',st.lat,'lng',st.lng) order by p.name)
                 from pharmacies p left join stores st on st.id=p.store_id
                 where p.id in (select s.pharmacy_id from schedule s where s.worker_id=wid and s.date=d and not s.cancelled)
                    or p.id = r.pharmacy_id or p.id = y.pharmacy_id),'[]'::json),
    -- 내가 전에 직접 입력한 근무지(본인 것만): 같은 약국을 다른 이름으로 적지 않게 추천
    'my_places', coalesce((select json_agg(json_build_object('name',x.custom_place,'addr',x.custom_addr) order by x.last desc) from (
                 select distinct on (custom_place) custom_place, custom_addr, date as last from reports
                 where worker_id=wid and pharmacy_id is null and custom_place is not null and date >= d - 365
                 order by custom_place, date desc) x),'[]'::json),
    'products', coalesce((select json_agg(json_build_object('id',id,'code',code,'name',name,'short',coalesce(nullif(short_name,''),name),'price',price,'cost',cost) order by coalesce(sort,999999), coalesce(nullif(short_name,''),name))
                 from products where active),'[]'::json),
    'report', case when r.id is null then null else r_json(r) end,
    'prev', case when y.id is null then null else r_json(y) end);
end $$;

create or replace function w_stats(p_token uuid) returns json language plpgsql stable security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); m0 date := date_trunc('month', kst_today())::date;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  return json_build_object(
    'month', (select json_build_object('days',count(*),'sales',coalesce(sum(sales),0),'cnt',coalesce(sum(cnt),0),
        'order',coalesce(sum((select sum((x->>'amt')::numeric) from jsonb_array_elements(order_items) x)),0),
        'done',count(*) filter (where clock_in is not null and clock_out is not null and memo is not null and (order_none or jsonb_array_length(order_items)>0)))
      from reports where worker_id=wid and date>=m0),
    'prev', (select json_build_object('days',count(*),'sales',coalesce(sum(sales),0),'cnt',coalesce(sum(cnt),0))
      from reports where worker_id=wid and date>=(m0 - interval '1 month')::date and date<m0),
    'top', coalesce((select json_agg(t) from (
        select coalesce(p.short_name, l->>'name') as name, sum((l->>'qty')::numeric) as qty, sum((l->>'amt')::numeric) as amt
        from reports r cross join jsonb_array_elements(r.sales_items) s cross join jsonb_array_elements(s->'lines') l left join products p on p.id=l->>'product_id'
        where r.worker_id=wid and r.date>=m0 group by 1 order by 3 desc limit 5) t),'[]'::json),
    'recent', coalesce((select json_agg(x order by x->>'date' desc) from (
        select json_build_object('date',r.date,'pharmacy',coalesce(p.name,r.custom_place),'clock_in',r.clock_in,'clock_out',r.clock_out,'sales',r.sales,'cnt',r.cnt,
          'order',(select coalesce(sum((x->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) x),'order_none',r.order_none,
          'memo',r.memo is not null,'off',r.off_schedule) x
        from reports r left join pharmacies p on p.id=r.pharmacy_id where r.worker_id=wid and r.date<d order by r.date desc limit 10) t),'[]'::json));
end $$;

create or replace function w_history(p_token uuid, p_months int default 12) returns json
language plpgsql stable security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); m0 date := (date_trunc('month', kst_today()) - make_interval(months => greatest(0, least(coalesce(p_months,12),24)-1)))::date;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  return coalesce((select json_agg(x order by x->>'date') from (
    select json_build_object('date', r.date, 'pharmacy_id', coalesce(r.pharmacy_id, 'c:'||r.custom_place), 'pharmacy', coalesce(p.name, r.custom_place),
      'sales', coalesce(r.sales,0), 'cnt', coalesce(r.cnt,0),
      'order', (select coalesce(sum((o->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) o),
      'clock_in', r.clock_in, 'clock_out', r.clock_out, 'off', r.off_schedule,
      'lines', coalesce((select json_agg(json_build_object('pid', l->>'product_id', 'name', coalesce(nullif(pr.short_name,''), l->>'name'),
                  'qty', (l->>'qty')::numeric, 'amt', (l->>'amt')::numeric))
                from jsonb_array_elements(r.sales_items) s cross join jsonb_array_elements(s->'lines') l
                left join products pr on pr.id = l->>'product_id'), '[]'::json)) x
    from reports r left join pharmacies p on p.id = r.pharmacy_id
    where r.worker_id = wid and r.date >= m0) t), '[]'::json);
end $$;


drop function if exists w_punch(uuid,text,text,text,text,double precision,double precision,double precision);
create or replace function w_punch(p_token uuid, p_kind text, p_pharmacy text, p_photo text, p_thumb text,
  p_lat double precision, p_lng double precision, p_acc double precision, p_place text default null, p_addr text default null) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; sid text; v_place text := nullif(trim(coalesce(p_place,'')),''); v_addr text := nullif(trim(coalesce(p_addr,'')),'');
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  if p_photo is null or p_thumb is null then raise exception '사진이 없습니다'; end if;
  select * into r from reports where worker_id=wid and date=d for update;
  if p_kind='in' then
    if r.clock_in is not null then raise exception '이미 출근이 기록되었습니다'; end if;
    if nullif(p_pharmacy,'') is not null then
      -- 일정에 있는 약국만 고를 수 있음
      select id into sid from schedule where worker_id=wid and date=d and pharmacy_id=p_pharmacy and not cancelled limit 1;
      if sid is null then raise exception '오늘 내 일정에 있는 근무지만 고를 수 있어요. 아니면 근무지를 직접 입력해 주세요'; end if;
      v_place := null; v_addr := null;
    else
      if v_place is null or length(v_place) < 2 then raise exception '근무지(약국 이름)를 입력해 주세요'; end if;
      v_place := left(v_place, 60); v_addr := left(v_addr, 120);
    end if;
    insert into reports(worker_id,date,pharmacy_id,custom_place,custom_addr,shift_id,off_schedule,clock_in,clock_in_photo,clock_in_thumb,clock_in_lat,clock_in_lng,clock_in_acc)
      values (wid,d,nullif(p_pharmacy,''),v_place,v_addr,sid,sid is null,now(),p_photo,p_thumb,p_lat,p_lng,p_acc)
      on conflict (worker_id,date) do update set pharmacy_id=excluded.pharmacy_id, custom_place=excluded.custom_place, custom_addr=excluded.custom_addr,
        shift_id=excluded.shift_id, off_schedule=excluded.off_schedule,
        clock_in=excluded.clock_in, clock_in_photo=excluded.clock_in_photo, clock_in_thumb=excluded.clock_in_thumb,
        clock_in_lat=excluded.clock_in_lat, clock_in_lng=excluded.clock_in_lng, clock_in_acc=excluded.clock_in_acc, updated_at=now()
      returning * into r;
  elsif p_kind='out' then
    if r.clock_in is null then raise exception '출근 먼저 기록해 주세요'; end if;
    if r.clock_out is not null then raise exception '이미 퇴근이 기록되었습니다'; end if;
    update reports set clock_out=now(), clock_out_photo=p_photo, clock_out_thumb=p_thumb,
      clock_out_lat=p_lat, clock_out_lng=p_lng, clock_out_acc=p_acc, updated_at=now() where id=r.id returning * into r;
  else raise exception 'bad kind'; end if;
  return r_json(r);
end $$;
revoke all on function w_punch(uuid,text,text,text,text,double precision,double precision,double precision,text,text) from public, anon, authenticated;
grant execute on function w_punch(uuid,text,text,text,text,double precision,double precision,double precision,text,text) to anon;
