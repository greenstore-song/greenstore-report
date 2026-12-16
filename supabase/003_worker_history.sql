-- 003: 근무자 본인 기록 조회 (일별·월별·약국별 품목 통계용)
create or replace function w_history(p_token uuid, p_months int default 12) returns json
language plpgsql stable security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); m0 date := (date_trunc('month', kst_today()) - make_interval(months => greatest(0, least(coalesce(p_months,12),24)-1)))::date;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  return coalesce((select json_agg(x order by x->>'date') from (
    select json_build_object('date', r.date, 'pharmacy_id', r.pharmacy_id, 'pharmacy', p.name,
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

revoke all on function w_history(uuid,int) from public, anon, authenticated;
grant execute on function w_history(uuid,int) to anon;
