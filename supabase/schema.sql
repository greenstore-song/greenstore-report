-- 홍보근무 근무자 보고 앱 스키마 (Supabase / Postgres)
create extension if not exists pgcrypto;

-- 관리자 앱에서 동기화되는 기준 정보
create table if not exists workers (
  id text primary key,
  name text not null,
  pin_hash text,
  active boolean not null default true,
  fails int not null default 0,
  locked_until timestamptz
);
create table if not exists stores (
  id text primary key, name text not null, lat double precision, lng double precision
);
create table if not exists pharmacies (
  id text primary key, name text not null, store_id text, active boolean not null default true
);
create table if not exists schedule (
  id text primary key, date date not null, pharmacy_id text not null, worker_id text,
  start_hm text, end_hm text, cancelled boolean not null default false
);
create index if not exists schedule_wd on schedule(worker_id, date);

create table if not exists sessions (
  token uuid primary key default gen_random_uuid(),
  worker_id text not null references workers(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '60 days'
);

-- 근무자 보고 (1인 1일 1건)
create table if not exists reports (
  id uuid primary key default gen_random_uuid(),
  worker_id text not null references workers(id),
  date date not null,
  pharmacy_id text not null,
  shift_id text,                 -- 일정과 맞으면 그 일정 id
  off_schedule boolean not null default false,
  clock_in timestamptz, clock_in_photo text, clock_in_thumb text,
  clock_in_lat double precision, clock_in_lng double precision, clock_in_acc double precision,
  clock_out timestamptz, clock_out_photo text, clock_out_thumb text,
  clock_out_lat double precision, clock_out_lng double precision, clock_out_acc double precision,
  sales bigint, cnt int,
  order_items jsonb not null default '[]'::jsonb,
  order_none boolean not null default false,
  memo text,
  updated_at timestamptz not null default now(),
  unique(worker_id, date)
);

alter table workers enable row level security;
alter table stores enable row level security;
alter table pharmacies enable row level security;
alter table schedule enable row level security;
alter table sessions enable row level security;
alter table reports enable row level security;
-- 정책 없음: 근무자 앱(anon)은 아래 w_ 함수로만 접근

create or replace function kst_today() returns date language sql stable as
$$ select (now() at time zone 'Asia/Seoul')::date $$;

create or replace function w_auth(p_token uuid) returns text language sql stable security definer set search_path=public, extensions as
$$ select s.worker_id from sessions s join workers w on w.id=s.worker_id
   where s.token=p_token and s.expires_at>now() and w.active $$;

create or replace function w_workers() returns table(id text, name text) language sql stable security definer set search_path=public, extensions as
$$ select id, name from workers where active and pin_hash is not null order by name $$;

create or replace function w_login(p_worker text, p_pin text) returns json language plpgsql security definer set search_path=public, extensions as $$
declare w workers; t uuid;
begin
  select * into w from workers where id=p_worker and active;
  if not found or w.pin_hash is null then raise exception '등록되지 않은 근무자입니다'; end if;
  if w.locked_until is not null and w.locked_until>now() then return json_build_object('error','PIN을 여러 번 틀려 10분간 잠겼습니다'); end if;
  if crypt(p_pin, w.pin_hash) <> w.pin_hash then
    -- 예외로 끝내면 실패 횟수 기록이 되돌려지므로 error 값으로 돌려줌
    update workers set fails=fails+1, locked_until=case when fails+1>=5 then now()+interval '10 minutes' end where id=w.id;
    return json_build_object('error','PIN이 맞지 않습니다');
  end if;
  update workers set fails=0, locked_until=null where id=w.id;
  insert into sessions(worker_id) values (w.id) returning token into t;
  return json_build_object('token', t, 'name', w.name);
end $$;

create or replace function w_logout(p_token uuid) returns void language sql security definer set search_path=public, extensions as
$$ delete from sessions where token=p_token $$;

create or replace function r_json(r reports) returns json language sql stable as $$
  select json_build_object('id',r.id,'date',r.date,'pharmacy_id',r.pharmacy_id,'off_schedule',r.off_schedule,
   'clock_in',r.clock_in,'clock_in_thumb',r.clock_in_thumb,'clock_in_lat',r.clock_in_lat,'clock_in_lng',r.clock_in_lng,
   'clock_out',r.clock_out,'clock_out_thumb',r.clock_out_thumb,'clock_out_lat',r.clock_out_lat,'clock_out_lng',r.clock_out_lng,
   'sales',r.sales,'cnt',r.cnt,'order_items',r.order_items,'order_none',r.order_none,'memo',r.memo,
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
    'report', case when r.id is null then null else r_json(r) end);
end $$;

-- 출퇴근: 시각은 무조건 서버 시각(now()), 한 번 기록되면 근무자는 바꿀 수 없음
create or replace function w_punch(p_token uuid, p_kind text, p_pharmacy text, p_photo text, p_thumb text,
  p_lat double precision, p_lng double precision, p_acc double precision) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; sid text;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  if p_photo is null or p_thumb is null then raise exception '사진이 없습니다'; end if;
  select * into r from reports where worker_id=wid and date=d for update;
  if p_kind='in' then
    if r.clock_in is not null then raise exception '이미 출근이 기록되었습니다'; end if;
    if not exists(select 1 from pharmacies where id=p_pharmacy and active) then raise exception '근무지를 선택해 주세요'; end if;
    select id into sid from schedule where worker_id=wid and date=d and pharmacy_id=p_pharmacy and not cancelled limit 1;
    insert into reports(worker_id,date,pharmacy_id,shift_id,off_schedule,clock_in,clock_in_photo,clock_in_thumb,clock_in_lat,clock_in_lng,clock_in_acc)
      values (wid,d,p_pharmacy,sid,sid is null,now(),p_photo,p_thumb,p_lat,p_lng,p_acc)
      on conflict (worker_id,date) do update set pharmacy_id=excluded.pharmacy_id, shift_id=excluded.shift_id, off_schedule=excluded.off_schedule,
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

-- 보고 저장: 오늘 것만, 발주는 품목 행으로만
create or replace function w_save(p_token uuid, p_sales bigint, p_cnt int, p_items jsonb, p_none boolean, p_memo text) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare wid text := w_auth(p_token); d date := kst_today(); r reports; it jsonb; clean jsonb := '[]'::jsonb;
begin
  if wid is null then raise exception '다시 로그인해 주세요'; end if;
  select * into r from reports where worker_id=wid and date=d for update;
  if r.id is null then raise exception '출근을 먼저 기록해 주세요'; end if;
  if p_sales is not null and p_sales<0 or p_cnt is not null and p_cnt<0 then raise exception '음수는 입력할 수 없습니다'; end if;
  for it in select * from jsonb_array_elements(coalesce(p_items,'[]'::jsonb)) loop
    if coalesce(trim(it->>'name'),'')='' or (it->>'qty')::numeric<=0 or (it->>'price')::numeric<0 then
      raise exception '발주 품목은 품목명·수량·단가를 모두 입력해 주세요'; end if;
    clean := clean || jsonb_build_object('name',trim(it->>'name'),'qty',(it->>'qty')::numeric,'price',(it->>'price')::numeric,
              'amt',(it->>'qty')::numeric*(it->>'price')::numeric);
  end loop;
  if p_none and jsonb_array_length(clean)>0 then raise exception '발주 없음과 품목을 함께 넣을 수 없습니다'; end if;
  update reports set sales=p_sales, cnt=p_cnt, order_items=clean, order_none=coalesce(p_none,false),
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
    'recent', coalesce((select json_agg(x order by x->>'date' desc) from (
        select json_build_object('date',r.date,'pharmacy',p.name,'clock_in',r.clock_in,'clock_out',r.clock_out,'sales',r.sales,'cnt',r.cnt,
          'order',(select coalesce(sum((x->>'amt')::numeric),0) from jsonb_array_elements(r.order_items) x),'order_none',r.order_none,
          'memo',r.memo is not null,'off',r.off_schedule) x
        from reports r left join pharmacies p on p.id=r.pharmacy_id where r.worker_id=wid and r.date<d order by r.date desc limit 10) t),'[]'::json));
end $$;

-- 관리자용: PIN 설정 (관리자 앱에서 커넥터로 호출)
create or replace function a_set_pin(p_worker text, p_pin text) returns void language sql security definer set search_path=public, extensions as
$$ update workers set pin_hash=crypt(p_pin, gen_salt('bf')), fails=0, locked_until=null where id=p_worker;
   delete from sessions where worker_id=p_worker $$;

revoke all on all functions in schema public from public, anon, authenticated;
grant execute on function w_workers(), w_login(text,text), w_logout(uuid), w_today(uuid),
  w_punch(uuid,text,text,text,text,double precision,double precision,double precision),
  w_save(uuid,bigint,int,jsonb,boolean,text), w_stats(uuid) to anon;
-- 내부 함수(w_auth, r_json, kst_today)는 security definer 함수 안에서만 쓰임

-- 사진 저장소: 근무자는 올리기만 가능(목록·열람·덮어쓰기 불가)
insert into storage.buckets(id,name,public) values ('punch','punch',false) on conflict do nothing;
drop policy if exists punch_insert on storage.objects;
create policy punch_insert on storage.objects for insert to anon with check (bucket_id='punch');
