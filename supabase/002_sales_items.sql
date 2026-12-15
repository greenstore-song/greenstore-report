-- 002: 판매 품목별 입력 (건별로 품목·수량·단가·금액)
create table if not exists products (
  id text primary key, code text, name text not null, short_name text, price numeric, active boolean not null default true, sort int
);
alter table products add column if not exists code text;
alter table products add column if not exists short_name text;
alter table products add column if not exists cost numeric;  -- 사입가 (발주 기본 단가)
alter table products enable row level security;
alter table reports add column if not exists sales_items jsonb not null default '[]'::jsonb;

create or replace function r_json(r reports) returns json language sql stable as $$
  select json_build_object('id',r.id,'date',r.date,'pharmacy_id',r.pharmacy_id,'off_schedule',r.off_schedule,
   'clock_in',r.clock_in,'clock_in_thumb',r.clock_in_thumb,'clock_in_lat',r.clock_in_lat,'clock_in_lng',r.clock_in_lng,
   'clock_out',r.clock_out,'clock_out_thumb',r.clock_out_thumb,'clock_out_lat',r.clock_out_lat,'clock_out_lng',r.clock_out_lng,
   'sales',r.sales,'cnt',r.cnt,'sales_items',r.sales_items,'order_items',r.order_items,'order_none',r.order_none,'memo',r.memo,
   'server_now', now()) $$;

create or replace function w_today(p_token uuid) returns json language plpgsql stable security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  select * into r from reports where worker_id=wid and date=d;
  return json_build_object(
    'worker', (select json_build_object('id',id,'name',name) from workers where id=wid),
    'date', d, 'server_now', now(),
    'schedule', coalesce((select json_agg(json_build_object('id',s.id,'pharmacy_id',s.pharmacy_id,'start',s.start_hm,'end',s.end_hm) order by s.start_hm)
                 from schedule s where s.worker_id=wid and s.date=d and not s.cancelled),'[]'::json),
    'pharmacies', coalesce((select json_agg(json_build_object('id',p.id,'name',p.name,'store',st.name,'lat',st.lat,'lng',st.lng) order by p.name)
                 from pharmacies p left join stores st on st.id=p.store_id where p.active),'[]'::json),
    'products', coalesce((select json_agg(json_build_object('id',id,'code',code,'name',name,'short',coalesce(nullif(short_name,''),name),'price',price,'cost',cost) order by coalesce(sort,999999), coalesce(nullif(short_name,''),name))
                 from products where active),'[]'::json),
    'report', case when r.id is null then null else r_json(r) end);
end $$;

-- 판매 줄 하나 검사·정리
create or replace function clean_line(it jsonb) returns jsonb language plpgsql stable set search_path=public, extensions as $$
declare pid text := nullif(it->>'product_id',''); nm text := trim(coalesce(it->>'name','')); cd text; q numeric; pr numeric;
begin
  begin q := (it->>'qty')::numeric; pr := (it->>'price')::numeric; exception when others then raise exception '수량과 단가는 숫자로 입력해 주세요'; end;
  if pid is not null and not exists(select 1 from products where id=pid) then pid := null; end if;
  if pid is not null then select name, code into nm, cd from products where id=pid; end if;
  if nm='' or q is null or q<=0 or pr is null or pr<0 then raise exception '품목명·수량·단가를 모두 입력해 주세요'; end if;
  return jsonb_build_object('product_id',pid,'code',cd,'name',nm,'qty',q,'price',pr,'amt',q*pr,'custom',pid is null);
end $$;

drop function if exists w_save(uuid,bigint,int,jsonb,boolean,text);
create or replace function w_save(p_token uuid, p_sales jsonb, p_items jsonb, p_none boolean, p_memo text) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; it jsonb; sale jsonb; lines jsonb;
  clean jsonb := '[]'::jsonb; v_sales jsonb := '[]'::jsonb; tot numeric := 0;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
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
        select json_build_object('date',r.date,'pharmacy',p.name,'clock_in',r.clock_in,'clock_out',r.clock_out,'sales',r.sales,'cnt',r.cnt,
          'order',(select coalesce(sum((x->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) x),'order_none',r.order_none,
          'memo',r.memo is not null,'off',r.off_schedule) x
        from reports r left join pharmacies p on p.id=r.pharmacy_id where r.worker_id=wid and r.date<d order by r.date desc limit 10) t),'[]'::json));
end $$;

revoke all on function clean_line(jsonb) from public, anon, authenticated;
revoke all on function w_save(uuid,jsonb,jsonb,boolean,text) from public, anon, authenticated;
grant execute on function w_save(uuid,jsonb,jsonb,boolean,text) to anon;
