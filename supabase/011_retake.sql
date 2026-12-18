-- 011: 출근·퇴근 사진 다시 찍기 (처음 찍은 뒤 5분 안)
-- 사진이 까맣게 나오는 등 잘못 찍혔을 때, 처음 찍은 시각부터 5분 안에는 다시 찍을 수 있어요.
-- 다시 찍으면 그 사진의 서버 시각·위치로 기록이 바뀝니다. 처음 기록은 retakes에 남깁니다.
-- (지우는 것 없음. 컬럼 추가 + 함수 추가/교체)

alter table reports add column if not exists clock_in_first timestamptz;
alter table reports add column if not exists clock_out_first timestamptz;
alter table reports add column if not exists retakes jsonb not null default '[]'::jsonb;

-- 010의 r_json에 처음 찍은 시각(재촬영 가능 시간 계산용)만 더함
create or replace function r_json(r reports) returns json language sql stable as $$
  select json_build_object('id',r.id,'date',r.date,'pharmacy_id',r.pharmacy_id,'off_schedule',r.off_schedule,
   'clock_in',r.clock_in,'clock_in_fix',r.clock_in_fix,'clock_in_thumb',r.clock_in_thumb,'clock_in_lat',r.clock_in_lat,'clock_in_lng',r.clock_in_lng,
   'clock_out',r.clock_out,'clock_out_fix',r.clock_out_fix,'clock_out_thumb',r.clock_out_thumb,'clock_out_lat',r.clock_out_lat,'clock_out_lng',r.clock_out_lng,
   'clock_in_first',coalesce(r.clock_in_first,r.clock_in),'clock_out_first',coalesce(r.clock_out_first,r.clock_out),
   'sales',r.sales,'cnt',r.cnt,'sales_items',r.sales_items,'order_items',r.order_items,'order_none',r.order_none,'memo',r.memo,'custom_place',r.custom_place,'custom_addr',r.custom_addr,
   'server_now', now()) $$;

create or replace function w_retake(p_token uuid, p_id uuid, p_kind text, p_photo text, p_thumb text, p_lat double precision, p_lng double precision, p_acc double precision)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare wid text := w_auth(p_token); r reports; t0 timestamptz;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  if p_photo is null or p_thumb is null then raise exception '사진이 없습니다'; end if;
  if p_kind not in ('in','out') then raise exception 'bad kind'; end if;
  perform pg_advisory_xact_lock(hashtext('w_punch:'||wid));
  select * into r from reports where id=p_id and worker_id=wid for update;
  if r.id is null or r.date <> kst_today() then raise exception '다시 찍을 기록을 찾지 못했어요'; end if;
  if p_kind='in' then
    if r.clock_in is null then raise exception '출근 기록이 없어요'; end if;
    if r.clock_out is not null then raise exception '퇴근을 찍은 뒤에는 출근 사진을 다시 찍을 수 없어요'; end if;
    if r.clock_in_fix is not null then raise exception '관리자가 고친 기록이라 다시 찍을 수 없어요'; end if;
    t0 := coalesce(r.clock_in_first, r.clock_in);
  else
    if r.clock_out is null then raise exception '퇴근 기록이 없어요'; end if;
    if r.clock_out_fix is not null then raise exception '관리자가 고친 기록이라 다시 찍을 수 없어요'; end if;
    if exists (select 1 from reports x where x.worker_id=wid and x.date=r.date and x.seq>r.seq) then
      raise exception '다음 근무를 시작해서 이 퇴근 사진은 다시 찍을 수 없어요'; end if;
    t0 := coalesce(r.clock_out_first, r.clock_out);
  end if;
  if now() > t0 + interval '5 minutes' then raise exception '처음 찍은 뒤 5분이 지나 다시 찍을 수 없어요. 관리자에게 알려 주세요'; end if;
  if p_kind='in' then
    update reports set
      retakes = retakes || jsonb_build_object('kind','in','at',clock_in,'photo',clock_in_photo,'lat',clock_in_lat,'lng',clock_in_lng,'acc',clock_in_acc,'retaken_at',now()),
      clock_in_first=t0, clock_in=now(), clock_in_photo=p_photo, clock_in_thumb=p_thumb,
      clock_in_lat=p_lat, clock_in_lng=p_lng, clock_in_acc=p_acc, updated_at=now()
    where id=r.id returning * into r;
  else
    update reports set
      retakes = retakes || jsonb_build_object('kind','out','at',clock_out,'photo',clock_out_photo,'lat',clock_out_lat,'lng',clock_out_lng,'acc',clock_out_acc,'retaken_at',now()),
      clock_out_first=t0, clock_out=now(), clock_out_photo=p_photo, clock_out_thumb=p_thumb,
      clock_out_lat=p_lat, clock_out_lng=p_lng, clock_out_acc=p_acc, updated_at=now()
    where id=r.id returning * into r;
  end if;
  return r_json(r);
end $$;

revoke all on function w_retake(uuid,uuid,text,text,text,double precision,double precision,double precision) from public, anon, authenticated;
grant execute on function w_retake(uuid,uuid,text,text,text,double precision,double precision,double precision) to anon;
