-- 근무자별 개인 링크: 링크를 연 사람 한 명만 보이고 PIN으로 로그인
-- 공통 주소에서는 근무자 이름 목록을 더 이상 볼 수 없음
alter table workers add column if not exists link_key text unique;

-- 링크 키로 이름 한 명만 확인
create or replace function w_who(p_key text) returns json
language sql stable security definer set search_path=public, extensions as $$
  select json_build_object('name', name) from workers
  where link_key = p_key and p_key is not null and length(p_key) >= 16 and active and pin_hash is not null
$$;

-- 링크 키 + PIN 로그인 (5번 틀리면 10분 잠금은 그대로)
create or replace function w_login_key(p_key text, p_pin text) returns json
language plpgsql security definer set search_path=public, extensions as $$
declare w workers; t uuid;
begin
  if p_key is null or length(p_key) < 16 then return json_build_object('error','링크가 올바르지 않습니다. 관리자에게 새 링크를 받아 주세요'); end if;
  select * into w from workers where link_key = p_key and active;
  if not found or w.pin_hash is null then return json_build_object('error','링크가 만료되었습니다. 관리자에게 새 링크를 받아 주세요'); end if;
  if w.locked_until is not null and w.locked_until > now() then return json_build_object('error','PIN을 여러 번 틀려 10분간 잠겼습니다'); end if;
  if crypt(p_pin, w.pin_hash) <> w.pin_hash then
    update workers set fails = fails + 1, locked_until = case when fails + 1 >= 5 then now() + interval '10 minutes' end where id = w.id;
    return json_build_object('error','PIN이 맞지 않습니다');
  end if;
  update workers set fails = 0, locked_until = null where id = w.id;
  insert into sessions(worker_id) values (w.id) returning token into t;
  return json_build_object('token', t, 'name', w.name);
end $$;

-- 관리자용: 링크 키 만들기/재발급 (재발급하면 예전 링크와 기존 로그인이 모두 끊김)
create or replace function a_link_key(p_worker text, p_reset boolean default false) returns text
language plpgsql security definer set search_path=public, extensions as $$
declare k text;
begin
  select link_key into k from workers where id = p_worker;
  if not found then raise exception '근무자가 없습니다'; end if;
  if k is null or p_reset then
    k := translate(encode(gen_random_bytes(18), 'base64'), '+/=', '-_');
    update workers set link_key = k where id = p_worker;
    if p_reset then delete from sessions where worker_id = p_worker; end if;
  end if;
  return k;
end $$;

revoke all on function w_who(text), w_login_key(text,text), a_link_key(text,boolean) from public, anon, authenticated;
grant execute on function w_who(text), w_login_key(text,text) to anon;
-- 이름 목록과 이름 선택 로그인은 더 이상 공개하지 않음
revoke execute on function w_workers() from public, anon, authenticated;
revoke execute on function w_login(text,text) from public, anon, authenticated;
