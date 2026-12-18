-- 10초 맞추기 부스 앱 (booth_ 접두사 표만 사용)
create table if not exists public.booth_config (
  id int primary key default 1 check (id = 1),
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
create table if not exists public.booth_records (
  id text primary key,
  no int not null,
  target numeric not null,
  tolerance numeric not null,
  decimals int not null default 2,
  elapsed_ms int not null,
  raw_ms int,
  error_ms int not null,
  success boolean not null,
  at bigint not null,
  created_at timestamptz not null default now()
);
create index if not exists booth_records_at_idx on public.booth_records (at desc);
create table if not exists public.booth_status (
  id int primary key default 1 check (id = 1),
  data jsonb,
  updated_at timestamptz not null default now()
);
create table if not exists public.booth_cmd (
  id int primary key default 1 check (id = 1),
  data jsonb,
  updated_at timestamptz not null default now()
);
create table if not exists public.booth_secret (
  id int primary key default 1 check (id = 1),
  pin text not null
);
insert into public.booth_secret (id, pin) values (1, '0000') on conflict (id) do nothing;

alter table public.booth_config  enable row level security;
alter table public.booth_records enable row level security;
alter table public.booth_status  enable row level security;
alter table public.booth_cmd     enable row level security;
alter table public.booth_secret  enable row level security;

-- 읽기만 공개. 쓰기는 모두 아래 함수로만.
drop policy if exists booth_config_read on public.booth_config;
create policy booth_config_read on public.booth_config for select to anon, authenticated using (true);
drop policy if exists booth_records_read on public.booth_records;
create policy booth_records_read on public.booth_records for select to anon, authenticated using (true);
drop policy if exists booth_status_read on public.booth_status;
create policy booth_status_read on public.booth_status for select to anon, authenticated using (true);
drop policy if exists booth_cmd_read on public.booth_cmd;
create policy booth_cmd_read on public.booth_cmd for select to anon, authenticated using (true);
-- booth_secret: 정책 없음 = 아무도 직접 읽지 못함

create or replace function public.booth_pin_ok(p_pin text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.booth_secret where id = 1 and pin = coalesce(p_pin, ''));
$$;
revoke all on function public.booth_pin_ok(text) from public, anon, authenticated;

create or replace function public.booth_check_pin(p_pin text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.booth_pin_ok(p_pin);
$$;

create or replace function public.booth_add_record(p_id text, p_rec jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare v_no int; v_exist int;
begin
  if p_id !~ '^[a-z0-9]{4,40}$' then raise exception 'bad id'; end if;
  select no into v_exist from public.booth_records where id = p_id;
  if v_exist is not null then return v_exist; end if;
  perform pg_advisory_xact_lock(424242);
  select coalesce(max(no), 0) + 1 into v_no from public.booth_records;
  insert into public.booth_records (id, no, target, tolerance, decimals, elapsed_ms, raw_ms, error_ms, success, at)
  values (
    p_id, v_no,
    least(greatest((p_rec->>'target')::numeric, 0.1), 600),
    least(greatest((p_rec->>'tolerance')::numeric, 0), 5),
    case when (p_rec->>'decimals')::int = 3 then 3 else 2 end,
    least(greatest((p_rec->>'elapsedMs')::int, 0), 36000000),
    least(greatest(coalesce((p_rec->>'rawMs')::int, 0), 0), 36000000),
    least(greatest((p_rec->>'errorMs')::int, -36000000), 36000000),
    coalesce((p_rec->>'success')::boolean, false),
    coalesce((p_rec->>'at')::bigint, (extract(epoch from now()) * 1000)::bigint)
  );
  return v_no;
end $$;

create or replace function public.booth_set_status(p_data jsonb) returns void
language sql security definer set search_path = public as $$
  insert into public.booth_status (id, data, updated_at) values (1, p_data, now())
  on conflict (id) do update set data = excluded.data, updated_at = now();
$$;

create or replace function public.booth_save_config(p_pin text, p_cfg jsonb, p_new_pin text default null) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then return false; end if;
  insert into public.booth_config (id, data, updated_at) values (1, p_cfg, now())
  on conflict (id) do update set data = excluded.data, updated_at = now();
  if p_new_pin is not null and p_new_pin ~ '^[0-9]{4,8}$' then
    update public.booth_secret set pin = p_new_pin where id = 1;
  end if;
  return true;
end $$;

create or replace function public.booth_send_cmd(p_pin text, p_cmd jsonb) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then return false; end if;
  insert into public.booth_cmd (id, data, updated_at) values (1, p_cmd, now())
  on conflict (id) do update set data = excluded.data, updated_at = now();
  return true;
end $$;

create or replace function public.booth_delete_record(p_pin text, p_id text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then return false; end if;
  delete from public.booth_records where id = p_id;
  return true;
end $$;

create or replace function public.booth_clear_records(p_pin text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then raise exception 'bad pin'; end if;
  delete from public.booth_records where true;
  return true;
end $$;

grant execute on function public.booth_check_pin(text), public.booth_add_record(text, jsonb), public.booth_set_status(jsonb),
  public.booth_save_config(text, jsonb, text), public.booth_send_cmd(text, jsonb), public.booth_delete_record(text, text),
  public.booth_clear_records(text) to anon, authenticated;

-- 데이터 전체 초기화: 기록 삭제, 설정 처음 값, 체험 탭 초기화 신호, (선택) 비밀번호 0000
create or replace function public.booth_reset_all(p_pin text, p_reset_pin boolean default false) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then return false; end if;
  delete from public.booth_records where true;
  insert into public.booth_config (id, data, updated_at) values (1, '{}'::jsonb, now())
  on conflict (id) do update set data = '{}'::jsonb, updated_at = now();
  insert into public.booth_status (id, data, updated_at) values (1, null, now())
  on conflict (id) do update set data = null, updated_at = now();
  insert into public.booth_cmd (id, data, updated_at)
  values (1, jsonb_build_object('type','wipe','id',md5(random()::text || clock_timestamp()::text),'at',(extract(epoch from now())*1000)::bigint), now())
  on conflict (id) do update set data = excluded.data, updated_at = now();
  if p_reset_pin then update public.booth_secret set pin = '0000' where id = 1; end if;
  return true;
end $$;

grant execute on function public.booth_reset_all(text, boolean) to anon, authenticated;

-- 이름 남기기 (선택)
alter table public.booth_records add column if not exists name text;
-- 난이도 보정으로 패드 화면에 보여준 시간
alter table public.booth_records add column if not exists display_ms int;

create or replace function public.booth_clean_name(p text) returns text
language sql immutable set search_path = public as $$
  select nullif(left(btrim(regexp_replace(coalesce(p,''), '[[:cntrl:]]', '', 'g')), 12), '');
$$;

-- 기록한 패드 번호
alter table public.booth_records add column if not exists pad int;

create or replace function public.booth_add_record(p_id text, p_rec jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare v_no int; v_exist int;
begin
  if p_id !~ '^[a-z0-9]{4,40}$' then raise exception 'bad id'; end if;
  select no into v_exist from public.booth_records where id = p_id;
  if v_exist is not null then return v_exist; end if;
  perform pg_advisory_xact_lock(424242);
  select coalesce(max(no), 0) + 1 into v_no from public.booth_records;
  insert into public.booth_records (id, no, target, tolerance, decimals, elapsed_ms, raw_ms, error_ms, success, at, name, display_ms, pad)
  values (
    p_id, v_no,
    least(greatest((p_rec->>'target')::numeric, 0.1), 600),
    least(greatest((p_rec->>'tolerance')::numeric, 0), 5),
    case when (p_rec->>'decimals')::int = 3 then 3 else 2 end,
    least(greatest((p_rec->>'elapsedMs')::int, 0), 36000000),
    least(greatest(coalesce((p_rec->>'rawMs')::int, 0), 0), 36000000),
    least(greatest((p_rec->>'errorMs')::int, -36000000), 36000000),
    coalesce((p_rec->>'success')::boolean, false),
    coalesce((p_rec->>'at')::bigint, (extract(epoch from now()) * 1000)::bigint),
    public.booth_clean_name(p_rec->>'name'),
    least(greatest((p_rec->>'displayMs')::int, 0), 36000000),
    case when (p_rec->>'pad') ~ '^[0-9]{1,4}$' then (p_rec->>'pad')::int else null end
  );
  return v_no;
end $$;

-- 기록을 만든 뒤 10분 안에만 이름을 남기거나 고칠 수 있어요
create or replace function public.booth_set_name(p_id text, p_name text) returns boolean
language plpgsql security definer set search_path = public as $$
declare v text := public.booth_clean_name(p_name);
begin
  if v is null then return false; end if;
  update public.booth_records set name = v
   where id = p_id and created_at > now() - interval '10 minutes';
  return found;
end $$;

revoke execute on function public.booth_clean_name(text) from public, anon, authenticated;
grant execute on function public.booth_set_name(text, text) to anon, authenticated;

-- 여러 체험 기기 상태 (기기 목록 비우기는 숨김 처리, 다시 접속하면 새 번호)
create table if not exists public.booth_devices (
  id text primary key check (id ~ '^[a-z0-9]{4,40}$'),
  seq int not null,
  hidden boolean not null default false,
  data jsonb,
  updated_at timestamptz not null default now()
);
alter table public.booth_devices enable row level security;
create policy booth_devices_read on public.booth_devices for select to anon, authenticated using (true);

create or replace function public.booth_set_device_status(p_dev text, p_data jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare v_seq int; v_next int;
begin
  if p_dev !~ '^[a-z0-9]{4,40}$' then raise exception 'bad device'; end if;
  if pg_column_size(p_data) > 4000 then raise exception 'too big'; end if;
  perform pg_advisory_xact_lock(424243);
  select coalesce(max(seq), 0) + 1 into v_next from public.booth_devices where not hidden;
  update public.booth_devices
     set data = p_data, updated_at = now(),
         seq = case when hidden then v_next else seq end, hidden = false
   where id = p_dev returning seq into v_seq;
  if v_seq is not null then return v_seq; end if;
  if (select count(*) from public.booth_devices) >= 200 then raise exception 'too many devices'; end if;
  insert into public.booth_devices (id, seq, data) values (p_dev, v_next, p_data);
  return v_next;
end $$;

create or replace function public.booth_clear_devices(p_pin text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then return false; end if;
  update public.booth_devices set hidden = true, data = null, updated_at = now() where not hidden;
  return true;
end $$;

grant execute on function public.booth_set_device_status(text, jsonb), public.booth_clear_devices(text) to anon, authenticated;

-- 같은 이름의 예전 기록을 지우고 이 기록에 이름을 남겨요 (기록 후 10분 안에만)
create or replace function public.booth_replace_name(p_id text, p_name text) returns boolean
language plpgsql security definer set search_path = public as $$
declare v text := public.booth_clean_name(p_name);
begin
  if v is null then return false; end if;
  if not exists (select 1 from public.booth_records where id = p_id and created_at > now() - interval '10 minutes') then return false; end if;
  delete from public.booth_records where id <> p_id and lower(replace(name, ' ', '')) = lower(replace(v, ' ', ''));
  update public.booth_records set name = v where id = p_id;
  return true;
end $$;
grant execute on function public.booth_replace_name(text, text) to anon, authenticated;

-- 프로필 사진 (부스가 끝나면 관리자가 모두 지워요, 12시간 지난 사진은 자동 삭제)
create table if not exists public.booth_photos (
  record_id text primary key references public.booth_records(id) on delete cascade,
  photo text not null check (length(photo) < 80000 and photo like 'data:image/jpeg;base64,%'),
  created_at timestamptz not null default now()
);
alter table public.booth_photos enable row level security;
create policy booth_photos_read on public.booth_photos for select to anon, authenticated using (true);

create or replace function public.booth_set_photo(p_id text, p_photo text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if p_photo is null or length(p_photo) >= 80000 or p_photo !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$' then return false; end if;
  if not exists (select 1 from public.booth_records where id = p_id and created_at > now() - interval '10 minutes') then return false; end if;
  delete from public.booth_photos where created_at < now() - interval '12 hours';
  insert into public.booth_photos (record_id, photo) values (p_id, p_photo)
  on conflict (record_id) do update set photo = excluded.photo, created_at = now();
  return true;
end $$;

create or replace function public.booth_clear_photos(p_pin text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.booth_pin_ok(p_pin) then return false; end if;
  delete from public.booth_photos where true;
  return true;
end $$;

grant execute on function public.booth_set_photo(text, text), public.booth_clear_photos(text) to anon, authenticated;

-- 실시간 알림
do $$ begin
  begin alter publication supabase_realtime add table public.booth_config;  exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.booth_records; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.booth_status;  exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.booth_cmd;     exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.booth_devices; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.booth_photos;  exception when duplicate_object then null; end;
end $$;

-- ===== 학번 인증 (12-17) =====
-- 명단(booth_students)은 개인정보라 이 파일에 넣지 않고 서버에만 넣었어요.
create table if not exists public.booth_students (no text primary key, name text not null);
alter table public.booth_students enable row level security;
create table if not exists public.booth_admin_sessions (
  token text primary key, no text not null,
  created_at timestamptz not null default now(), expires_at timestamptz not null);
alter table public.booth_admin_sessions enable row level security;
-- booth_secret_ok: 진짜 비밀번호만 / booth_pin_ok: 비밀번호 또는 12시간짜리 학번 인증 토큰
-- booth_student_login(p_no, p_name) -> {token,no,name} 또는 null
-- booth_save_config: 비밀번호 바꾸기는 진짜 비밀번호로 들어온 경우만
-- (정의는 마이그레이션 booth_student_auth_funcs 참고)

-- ===== 관리자 기록 수정 (12-18) =====
-- booth_admin_edit_record(p_pin, p_id, p_name, p_elapsed_ms, p_target, p_tolerance): 이름·시간·목표·오차 고치고 오차/성공 다시 계산
-- booth_admin_set_photo(p_pin, p_id, p_photo): 사진 바꾸기, null/''이면 지우기
-- (정의는 마이그레이션 booth_admin_edit_funcs 참고)
