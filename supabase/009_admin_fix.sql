-- 009: 관리자가 고친 출퇴근 시각을 근무자 앱에도 보여 주기
-- 관리앱에서 출퇴근 시각을 고치면 clock_in_fix / clock_out_fix 에 저장됩니다.
-- 근무자 앱은 고친 시각을 보여 주고 옆에 '관리자 수정'을 표시합니다. 수정 사유는 내려주지 않습니다(관리자용 메모).
-- 원래 사진 찍은 시각(clock_in, clock_out)은 그대로 남습니다.

alter table reports add column if not exists clock_in_fix timestamptz;
alter table reports add column if not exists clock_out_fix timestamptz;

create or replace function r_json(r reports) returns json language sql stable as $$
  select json_build_object('id',r.id,'date',r.date,'pharmacy_id',r.pharmacy_id,'off_schedule',r.off_schedule,
   'clock_in',coalesce(r.clock_in_fix,r.clock_in),'clock_in_fixed',r.clock_in_fix is not null,'clock_in_orig',r.clock_in,'clock_in_thumb',r.clock_in_thumb,'clock_in_lat',r.clock_in_lat,'clock_in_lng',r.clock_in_lng,
   'clock_out',coalesce(r.clock_out_fix,r.clock_out),'clock_out_fixed',r.clock_out_fix is not null,'clock_out_orig',r.clock_out,'clock_out_thumb',r.clock_out_thumb,'clock_out_lat',r.clock_out_lat,'clock_out_lng',r.clock_out_lng,
   'sales',r.sales,'cnt',r.cnt,'sales_items',r.sales_items,'order_items',r.order_items,'order_none',r.order_none,'memo',r.memo,'custom_place',r.custom_place,'custom_addr',r.custom_addr,
   'server_now', now()) $$;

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
        select json_build_object('date',r.date,'pharmacy',coalesce(p.name,r.custom_place),'clock_in',coalesce(r.clock_in_fix,r.clock_in),'clock_out',coalesce(r.clock_out_fix,r.clock_out),'clock_in_fixed',r.clock_in_fix is not null,'clock_out_fixed',r.clock_out_fix is not null,'sales',r.sales,'cnt',r.cnt,
          'order',(select coalesce(sum((x->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) x),'order_none',r.order_none,
          'memo',r.memo is not null,'off',r.off_schedule) x
        from reports r left join pharmacies p on p.id=r.pharmacy_id where r.worker_id=wid and r.date<d order by r.date desc, r.seq desc limit 10) t),'[]'::json));
end $$;

create or replace function w_history(p_token uuid, p_months int default 12) returns json
language plpgsql stable security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); m0 date := (date_trunc('month', kst_today()) - make_interval(months => greatest(0, least(coalesce(p_months,12),24)-1)))::date;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  return coalesce((select json_agg(x order by x->>'date') from (
    select json_build_object('date', r.date, 'pharmacy_id', r.pharmacy_id, 'pharmacy', p.name,
      'sales', coalesce(r.sales,0), 'cnt', coalesce(r.cnt,0),
      'order', (select coalesce(sum((o->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) o),
      'clock_in', coalesce(r.clock_in_fix, r.clock_in), 'clock_out', coalesce(r.clock_out_fix, r.clock_out), 'clock_in_fixed', r.clock_in_fix is not null, 'clock_out_fixed', r.clock_out_fix is not null, 'off', r.off_schedule,
      'lines', coalesce((select json_agg(json_build_object('pid', l->>'product_id', 'name', coalesce(nullif(pr.short_name,''), l->>'name'),
                  'qty', (l->>'qty')::numeric, 'amt', (l->>'amt')::numeric))
                from jsonb_array_elements(r.sales_items) s cross join jsonb_array_elements(s->'lines') l
                left join products pr on pr.id = l->>'product_id'), '[]'::json)) x
    from reports r left join pharmacies p on p.id = r.pharmacy_id
    where r.worker_id = wid and r.date >= m0) t), '[]'::json);
end $$;

notify pgrst, 'reload schema';
