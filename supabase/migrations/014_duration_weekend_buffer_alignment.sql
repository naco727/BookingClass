-- Add student lesson duration, weekend minimum duration filter,
-- 15-minute commute buffer, and edge-aligned parent booking rules.

alter table public.students
  add column if not exists lesson_duration_minutes integer not null default 60
  constraint students_lesson_duration_check
    check (lesson_duration_minutes between 30 and 480 and lesson_duration_minutes % 15 = 0);

alter table public.availability_slots
  add column if not exists min_duration_minutes integer
  constraint availability_slots_min_duration_check
    check (min_duration_minutes is null or (min_duration_minutes between 30 and 480 and min_duration_minutes % 15 = 0));

-- Include lesson_duration_minutes in teacher_add_student while keeping legacy signature available.
create or replace function public.teacher_add_student(
  p_teacher_id uuid, p_name text, p_grade text, p_school text, p_focus text,
  p_location text, p_phone text, p_material public.material_plan, p_region text,
  p_contact_method public.contact_method, p_contact_name text,
  p_lesson_duration_minutes integer default 60
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  new_student_id uuid;
  v_duration integer := coalesce(p_lesson_duration_minutes, 60);
begin
  if auth.uid() is null or p_teacher_id is distinct from auth.uid()
      or not public.is_teacher()
      or not exists (select 1 from public.teachers t where t.id = p_teacher_id and t.active) then
    raise exception 'teacher_only' using errcode = '42501';
  end if;

  if v_duration < 30 or v_duration > 480 or v_duration % 15 <> 0 then
    raise exception 'invalid_lesson_duration';
  end if;

  if p_region is not null and not exists (
    select 1 from public.booking_settings s
    where s.teacher_id = p_teacher_id and p_region = any(s.tag_options)
  ) then
    raise exception 'invalid_student_region';
  end if;

  insert into public.students (
    teacher_id, name, grade, school, focus, location, phone, material, region, contact_method, contact_name, lesson_duration_minutes
  )
  values (p_teacher_id, btrim(p_name), btrim(p_grade), btrim(p_school), btrim(p_focus), btrim(p_location),
    btrim(p_phone), p_material, p_region, p_contact_method, btrim(p_contact_name), v_duration)
  returning id into new_student_id;
  return new_student_id;
end;
$function$;

revoke all on function public.teacher_add_student(uuid, text, text, text, text, text, text, public.material_plan, text, public.contact_method, text, integer)
  from public, anon, authenticated;
grant execute on function public.teacher_add_student(uuid, text, text, text, text, text, text, public.material_plan, text, public.contact_method, text, integer)
  to authenticated;

-- Include lesson_duration_minutes in public_lookup_students so parent booking UI knows the student's fixed duration.
drop function if exists public.public_lookup_students(text, uuid);
drop function if exists public.public_lookup_students(text, uuid, text);

create function public.public_lookup_students(p_name text, p_teacher_id uuid, p_contact_confirmation text)
returns table(id uuid, name text, region text, lesson_duration_minutes integer, needs_contact boolean)
language sql
stable
security definer
set search_path = ''
as $function$
  with candidates as (
    select s.id, s.name, s.region, s.lesson_duration_minutes, s.contact_method, s.contact_name, s.phone
    from public.students s
    join public.teachers t on t.id = s.teacher_id and t.active
    where s.active and s.teacher_id = p_teacher_id and s.region is not null and btrim(s.name) = btrim(p_name)
  ),
  confirmed as (
    select c.id, c.name, c.region, c.lesson_duration_minutes
    from candidates c
    where case when nullif(btrim(p_contact_confirmation), '') is null then
      (select count(*) from candidates) = 1
    when c.contact_method = 'phone' then
      btrim(p_contact_confirmation) ~ '^[0-9]{3}$'
      and right(regexp_replace(c.phone, '[^0-9]', '', 'g'), 3) = btrim(p_contact_confirmation)
    else lower(btrim(c.contact_name)) = lower(btrim(p_contact_confirmation)) end
  )
  select c.id, c.name, c.region, c.lesson_duration_minutes, false from confirmed c where (select count(*) from confirmed) = 1
  union all
  select null::uuid, null::text, null::text, null::integer, true
  where (select count(*) from candidates) > 1 and (select count(*) from confirmed) <> 1;
$function$;

revoke all on function public.public_lookup_students(text, uuid, text) from public, anon, authenticated;
grant execute on function public.public_lookup_students(text, uuid, text) to anon, authenticated;

create or replace function public.public_lookup_students(p_name text, p_teacher_id uuid)
returns table(id uuid, name text, phone_suffix text, region text)
language sql
stable
security definer
set search_path = ''
as $function$
  select matched.id, matched.name, null::text, matched.region
  from public.public_lookup_students(p_name, p_teacher_id, null::text) matched
  where not matched.needs_contact;
$function$;

revoke all on function public.public_lookup_students(text, uuid) from public, anon, authenticated;
grant execute on function public.public_lookup_students(text, uuid) to anon, authenticated;

-- Parent availability: enforces slot min_duration_minutes, 15-minute commute buffer around existing bookings,
-- and filters out segments shorter than the student's lesson_duration_minutes.
create or replace function public.public_student_availability(p_student_id uuid, p_teacher_id uuid)
returns setof jsonb
language plpgsql stable security definer set search_path = public
as $function$
declare
  target_region text;
  target_teacher uuid;
  target_duration integer;
  booking_open timestamptz;
  booking_close timestamptz;
  slot_row record;
  effective_region text;
  cursor_time time;
  buffered_start time;
  buffered_end time;
  booking_row record;
  segments jsonb := '[]'::jsonb;
begin
  select s.region, s.teacher_id, s.lesson_duration_minutes
    into target_region, target_teacher, target_duration
    from public.students s
   where s.id = p_student_id and s.teacher_id = p_teacher_id and s.active;
  if target_region is null or target_duration is null then return; end if;

  select bs.booking_open, bs.booking_close
    into booking_open, booking_close
    from public.booking_settings bs
   where bs.teacher_id = p_teacher_id;
  if now() < booking_open or now() > booking_close then return; end if;

  for slot_row in
    select * from public.availability_slots
     where teacher_id = p_teacher_id and open
     order by weekday, start_time
  loop
    if slot_row.min_duration_minutes is not null and target_duration < slot_row.min_duration_minutes then
      continue;
    end if;

    select coalesce(slot_row.preset_region, min(b.region) filter (where b.locks_region))
      into effective_region
      from public.bookings b
     where b.teacher_id = p_teacher_id and b.slot_id = slot_row.id and b.status = 'confirmed';
    if effective_region is not null and effective_region <> target_region then continue; end if;

    cursor_time := slot_row.start_time;
    segments := '[]'::jsonb;
    for booking_row in
      select start_time, end_time
        from public.bookings
       where teacher_id = p_teacher_id and slot_id = slot_row.id and status = 'confirmed'
       order by start_time
    loop
      buffered_start := case
        when booking_row.start_time <= slot_row.start_time or (booking_row.start_time - slot_row.start_time) <= interval '15 minutes'
          then slot_row.start_time
        else booking_row.start_time - interval '15 minutes'
      end;
      buffered_end := case
        when booking_row.end_time >= slot_row.end_time or (slot_row.end_time - booking_row.end_time) <= interval '15 minutes'
          then slot_row.end_time
        else booking_row.end_time + interval '15 minutes'
      end;

      if buffered_start > cursor_time and extract(epoch from (buffered_start - cursor_time)) / 60 >= target_duration then
        segments := segments || jsonb_build_array(jsonb_build_object(
          'start', to_char(cursor_time, 'HH24:MI'),
          'end', to_char(buffered_start, 'HH24:MI')
        ));
      end if;
      if buffered_end > cursor_time then cursor_time := buffered_end; end if;
    end loop;

    if cursor_time < slot_row.end_time and extract(epoch from (slot_row.end_time - cursor_time)) / 60 >= target_duration then
      segments := segments || jsonb_build_array(jsonb_build_object(
        'start', to_char(cursor_time, 'HH24:MI'),
        'end', to_char(slot_row.end_time, 'HH24:MI')
      ));
    end if;

    if jsonb_array_length(segments) > 0 then
      return next jsonb_build_object(
        'id', slot_row.id,
        'weekday', slot_row.weekday,
        'start', to_char(slot_row.start_time, 'HH24:MI'),
        'end', to_char(slot_row.end_time, 'HH24:MI'),
        'presetRegion', slot_row.preset_region,
        'dynamicRegion', case when slot_row.preset_region is null then effective_region else null end,
        'effectiveRegion', effective_region,
        'minDurationMinutes', slot_row.min_duration_minutes,
        'open', slot_row.open,
        'note', slot_row.note,
        'segments', segments
      );
    end if;
  end loop;
end;
$function$;

-- Public teacher availability: includes 15-minute commute buffer around existing bookings.
create or replace function public.public_teacher_availability(p_teacher_id uuid)
returns setof jsonb
language plpgsql stable security definer set search_path = public
as $function$
declare
  slot_row record;
  effective_region text;
  cursor_time time;
  buffered_start time;
  buffered_end time;
  booking_row record;
  segments jsonb := '[]'::jsonb;
begin
  for slot_row in
    select * from public.availability_slots
     where teacher_id = p_teacher_id and open
     order by weekday, start_time
  loop
    select coalesce(slot_row.preset_region, min(b.region) filter (where b.locks_region))
      into effective_region
      from public.bookings b
     where b.teacher_id = p_teacher_id and b.slot_id = slot_row.id and b.status = 'confirmed';

    cursor_time := slot_row.start_time;
    segments := '[]'::jsonb;
    for booking_row in
      select start_time, end_time
        from public.bookings
       where teacher_id = p_teacher_id and slot_id = slot_row.id and status = 'confirmed'
       order by start_time
    loop
      buffered_start := case
        when booking_row.start_time <= slot_row.start_time or (booking_row.start_time - slot_row.start_time) <= interval '15 minutes'
          then slot_row.start_time
        else booking_row.start_time - interval '15 minutes'
      end;
      buffered_end := case
        when booking_row.end_time >= slot_row.end_time or (slot_row.end_time - booking_row.end_time) <= interval '15 minutes'
          then slot_row.end_time
        else booking_row.end_time + interval '15 minutes'
      end;

      if buffered_start > cursor_time and buffered_start - cursor_time > interval '30 minutes' then
        segments := segments || jsonb_build_array(jsonb_build_object(
          'start', to_char(cursor_time, 'HH24:MI'),
          'end', to_char(buffered_start, 'HH24:MI')
        ));
      end if;
      if buffered_end > cursor_time then cursor_time := buffered_end; end if;
    end loop;

    if cursor_time < slot_row.end_time and slot_row.end_time - cursor_time > interval '30 minutes' then
      segments := segments || jsonb_build_array(jsonb_build_object(
        'start', to_char(cursor_time, 'HH24:MI'),
        'end', to_char(slot_row.end_time, 'HH24:MI')
      ));
    end if;

    if jsonb_array_length(segments) > 0 then
      return next jsonb_build_object(
        'id', slot_row.id,
        'weekday', slot_row.weekday,
        'start', to_char(slot_row.start_time, 'HH24:MI'),
        'end', to_char(slot_row.end_time, 'HH24:MI'),
        'presetRegion', slot_row.preset_region,
        'dynamicRegion', case when slot_row.preset_region is null then effective_region else null end,
        'effectiveRegion', effective_region,
        'minDurationMinutes', slot_row.min_duration_minutes,
        'open', slot_row.open,
        'note', slot_row.note,
        'segments', segments
      );
    end if;
  end loop;
end;
$function$;

-- Parent atomic booking: enforces student duration, weekend/slot min_duration_minutes,
-- 15-minute commute buffer, and edge alignment (start of gap or end of gap).
create or replace function public.book_slots_atomic(p_student_id uuid, p_teacher_id uuid, p_selections jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $function$
declare
  target_region text;
  target_duration integer;
  v_booking_open timestamptz;
  v_booking_close timestamptz;
  selection jsonb;
  slot_row public.availability_slots%rowtype;
  effective_region text;
  requested_start time;
  requested_end time;
  gap_valid boolean;
  cursor_time time;
  buffered_start time;
  buffered_end time;
  booking_row record;
  created jsonb := '[]'::jsonb;
  rejected jsonb := '[]'::jsonb;
  booking_id uuid;
begin
  select s.region, s.lesson_duration_minutes
    into target_region, target_duration
    from public.students s
   where s.id = p_student_id and s.teacher_id = p_teacher_id and s.active;
  if target_region is null or target_duration is null then raise exception 'student_not_ready'; end if;

  select bs.booking_open, bs.booking_close
    into v_booking_open, v_booking_close
    from public.booking_settings bs
   where bs.teacher_id = p_teacher_id;
  if now() < v_booking_open or now() > v_booking_close then raise exception 'booking_closed'; end if;

  for selection in select value from jsonb_array_elements(p_selections) loop
    select *
      into slot_row
      from public.availability_slots s
     where s.id = (selection->>'slotId')::uuid
       and s.teacher_id = p_teacher_id
     for update;
    if not found or not slot_row.open then
      rejected := rejected || jsonb_build_array(selection);
      continue;
    end if;

    if slot_row.min_duration_minutes is not null and target_duration < slot_row.min_duration_minutes then
      rejected := rejected || jsonb_build_array(selection);
      continue;
    end if;

    requested_start := (selection->>'start')::time;
    requested_end := (selection->>'end')::time;
    if requested_start >= requested_end
       or requested_start < slot_row.start_time
       or requested_end > slot_row.end_time
       or extract(epoch from (requested_end - requested_start)) / 60 <> target_duration then
      rejected := rejected || jsonb_build_array(selection);
      continue;
    end if;

    select coalesce(slot_row.preset_region, min(b.region) filter (where b.locks_region))
      into effective_region
      from public.bookings b
     where b.teacher_id = p_teacher_id
       and b.slot_id = slot_row.id
       and b.status = 'confirmed';
    if effective_region is not null and effective_region <> target_region then
      rejected := rejected || jsonb_build_array(selection);
      continue;
    end if;

    gap_valid := false;
    cursor_time := slot_row.start_time;
    for booking_row in
      select b.start_time, b.end_time
        from public.bookings b
       where b.teacher_id = p_teacher_id
         and b.slot_id = slot_row.id
         and b.status = 'confirmed'
       order by b.start_time
    loop
      buffered_start := case
        when booking_row.start_time <= slot_row.start_time or (booking_row.start_time - slot_row.start_time) <= interval '15 minutes'
          then slot_row.start_time
        else booking_row.start_time - interval '15 minutes'
      end;
      buffered_end := case
        when booking_row.end_time >= slot_row.end_time or (slot_row.end_time - booking_row.end_time) <= interval '15 minutes'
          then slot_row.end_time
        else booking_row.end_time + interval '15 minutes'
      end;

      if requested_start >= cursor_time
         and requested_end <= buffered_start
         and extract(epoch from (buffered_start - cursor_time)) / 60 >= target_duration
         and (requested_start = cursor_time or requested_end = buffered_start) then
        gap_valid := true;
      end if;
      if buffered_end > cursor_time then cursor_time := buffered_end; end if;
    end loop;

    if requested_start >= cursor_time
       and requested_end <= slot_row.end_time
       and extract(epoch from (slot_row.end_time - cursor_time)) / 60 >= target_duration
       and (requested_start = cursor_time or requested_end = slot_row.end_time) then
      gap_valid := true;
    end if;

    if not gap_valid then
      rejected := rejected || jsonb_build_array(selection);
      continue;
    end if;

    insert into public.bookings (teacher_id, slot_id, student_id, start_time, end_time, region)
    values (p_teacher_id, slot_row.id, p_student_id, requested_start, requested_end, target_region)
    returning id into booking_id;
    created := created || jsonb_build_array(jsonb_build_object(
      'id', booking_id,
      'slotId', slot_row.id,
      'studentId', p_student_id,
      'region', target_region,
      'start', to_char(requested_start, 'HH24:MI'),
      'end', to_char(requested_end, 'HH24:MI'),
      'status', 'confirmed'
    ));
  end loop;
  return jsonb_build_object('bookings', created, 'rejected', rejected);
end;
$function$;
