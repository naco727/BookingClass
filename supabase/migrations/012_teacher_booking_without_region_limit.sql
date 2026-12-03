-- Manual bookings occupy time without setting a region restriction for parent selection.
-- Existing bookings retain their current effect on region restrictions.
alter table public.bookings
  add column locks_region boolean not null default true,
  alter column region drop not null,
  add constraint booking_region_required_for_lock check (not locks_region or region is not null);

create or replace function public.public_student_availability(p_student_id uuid, p_teacher_id uuid)
returns setof jsonb
language plpgsql stable security definer set search_path = public
as $function$
declare
  target_region text;
  target_teacher uuid;
  booking_open timestamptz;
  booking_close timestamptz;
  slot_row record;
  effective_region text;
  cursor_time time;
  booking_row record;
  segments jsonb := '[]'::jsonb;
begin
  select s.region, s.teacher_id into target_region, target_teacher from public.students s where s.id = p_student_id and s.teacher_id = p_teacher_id and s.active;
  if target_region is null then return; end if;
  select bs.booking_open, bs.booking_close into booking_open, booking_close from public.booking_settings bs where bs.teacher_id = p_teacher_id;
  if now() < booking_open or now() > booking_close then return; end if;
  for slot_row in select * from public.availability_slots where teacher_id = p_teacher_id and open order by weekday, start_time loop
    select coalesce(slot_row.preset_region, min(b.region) filter (where b.locks_region)) into effective_region
    from public.bookings b where b.teacher_id = p_teacher_id and b.slot_id = slot_row.id and b.status = 'confirmed';
    if effective_region is not null and effective_region <> target_region then continue; end if;
    cursor_time := slot_row.start_time;
    segments := '[]'::jsonb;
    for booking_row in select start_time, end_time from public.bookings where teacher_id = p_teacher_id and slot_id = slot_row.id and status = 'confirmed' order by start_time loop
      if booking_row.start_time > cursor_time and booking_row.start_time - cursor_time > interval '30 minutes' then
        segments := segments || jsonb_build_array(jsonb_build_object('start', to_char(cursor_time, 'HH24:MI'), 'end', to_char(booking_row.start_time, 'HH24:MI')));
      end if;
      if booking_row.end_time > cursor_time then cursor_time := booking_row.end_time; end if;
    end loop;
    if cursor_time < slot_row.end_time and slot_row.end_time - cursor_time > interval '30 minutes' then
      segments := segments || jsonb_build_array(jsonb_build_object('start', to_char(cursor_time, 'HH24:MI'), 'end', to_char(slot_row.end_time, 'HH24:MI')));
    end if;
    if jsonb_array_length(segments) > 0 then
      return next jsonb_build_object('id', slot_row.id, 'weekday', slot_row.weekday, 'start', to_char(slot_row.start_time, 'HH24:MI'), 'end', to_char(slot_row.end_time, 'HH24:MI'), 'presetRegion', slot_row.preset_region, 'dynamicRegion', case when slot_row.preset_region is null then effective_region else null end, 'effectiveRegion', effective_region, 'open', slot_row.open, 'note', slot_row.note, 'segments', segments);
    end if;
  end loop;
end;
$function$;

create or replace function public.public_teacher_availability(p_teacher_id uuid)
returns setof jsonb
language plpgsql stable security definer set search_path = public
as $function$
declare
  slot_row record;
  effective_region text;
  cursor_time time;
  booking_row record;
  segments jsonb := '[]'::jsonb;
begin
  for slot_row in select * from public.availability_slots where teacher_id = p_teacher_id and open order by weekday, start_time loop
    select coalesce(slot_row.preset_region, min(b.region) filter (where b.locks_region)) into effective_region
    from public.bookings b where b.teacher_id = p_teacher_id and b.slot_id = slot_row.id and b.status = 'confirmed';
    cursor_time := slot_row.start_time;
    segments := '[]'::jsonb;
    for booking_row in select start_time, end_time from public.bookings where teacher_id = p_teacher_id and slot_id = slot_row.id and status = 'confirmed' order by start_time loop
      if booking_row.start_time > cursor_time and booking_row.start_time - cursor_time > interval '30 minutes' then
        segments := segments || jsonb_build_array(jsonb_build_object('start', to_char(cursor_time, 'HH24:MI'), 'end', to_char(booking_row.start_time, 'HH24:MI')));
      end if;
      if booking_row.end_time > cursor_time then cursor_time := booking_row.end_time; end if;
    end loop;
    if cursor_time < slot_row.end_time and slot_row.end_time - cursor_time > interval '30 minutes' then
      segments := segments || jsonb_build_array(jsonb_build_object('start', to_char(cursor_time, 'HH24:MI'), 'end', to_char(slot_row.end_time, 'HH24:MI')));
    end if;
    if jsonb_array_length(segments) > 0 then
      return next jsonb_build_object('id', slot_row.id, 'weekday', slot_row.weekday, 'start', to_char(slot_row.start_time, 'HH24:MI'), 'end', to_char(slot_row.end_time, 'HH24:MI'), 'presetRegion', slot_row.preset_region, 'dynamicRegion', case when slot_row.preset_region is null then effective_region else null end, 'effectiveRegion', effective_region, 'open', slot_row.open, 'note', slot_row.note, 'segments', segments);
    end if;
  end loop;
end;
$function$;

create or replace function public.book_slots_atomic(p_student_id uuid, p_teacher_id uuid, p_selections jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $function$
declare
  target_region text;
  v_booking_open timestamptz;
  v_booking_close timestamptz;
  selection jsonb;
  slot_row public.availability_slots%rowtype;
  effective_region text;
  requested_start time;
  requested_end time;
  conflict_found boolean;
  gap_valid boolean;
  cursor_time time;
  booking_row record;
  created jsonb := '[]'::jsonb;
  rejected jsonb := '[]'::jsonb;
  booking_id uuid;
begin
  select s.region
    into target_region
    from public.students s
   where s.id = p_student_id and s.teacher_id = p_teacher_id and s.active;
  if target_region is null then raise exception 'student_not_ready'; end if;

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

    requested_start := (selection->>'start')::time;
    requested_end := (selection->>'end')::time;
    if requested_start >= requested_end
       or requested_start < slot_row.start_time
       or requested_end > slot_row.end_time then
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
      if requested_start >= cursor_time
         and requested_end <= booking_row.start_time
         and booking_row.start_time - cursor_time > interval '30 minutes' then
        gap_valid := true;
      end if;
      if booking_row.end_time > cursor_time then cursor_time := booking_row.end_time; end if;
    end loop;
    if requested_start >= cursor_time
       and requested_end <= slot_row.end_time
       and slot_row.end_time - cursor_time > interval '30 minutes' then
      gap_valid := true;
    end if;
    if not gap_valid then
      rejected := rejected || jsonb_build_array(selection);
      continue;
    end if;

    select exists (
      select 1
        from public.bookings b
       where b.teacher_id = p_teacher_id
         and b.slot_id = slot_row.id
         and b.status = 'confirmed'
         and requested_start < b.end_time
         and requested_end > b.start_time
    ) into conflict_found;
    if conflict_found then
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

create or replace function public.teacher_book_existing_student(
  p_teacher_id uuid,
  p_student_id uuid,
  p_slot_id uuid,
  p_start time,
  p_end time
)
returns public.bookings
language plpgsql security definer set search_path = public
as $function$
declare
  student_row public.students;
  slot_row public.availability_slots;
  booking_row public.bookings;
  scan_row record;
  cursor_time time;
  gap_valid boolean := false;
begin
  if not public.is_teacher() or auth.uid() is distinct from p_teacher_id then raise exception 'teacher_only'; end if;
  if exists (
    select 1
      from public.booking_settings bs
     where bs.teacher_id = p_teacher_id
       and now() <= bs.booking_close
  ) then
    raise exception 'booking_still_open';
  end if;

  select * into student_row
    from public.students s
   where s.id = p_student_id and s.teacher_id = p_teacher_id and s.active
   for update;
  if student_row.id is null then raise exception 'student_not_ready'; end if;

  select * into slot_row
    from public.availability_slots s
   where s.id = p_slot_id and s.teacher_id = p_teacher_id and s.open
   for update;
  if slot_row.id is null or p_start >= p_end or p_start < slot_row.start_time or p_end > slot_row.end_time then
    raise exception 'invalid_booking_time';
  end if;

  cursor_time := slot_row.start_time;
  for scan_row in
    select b.start_time, b.end_time
      from public.bookings b
     where b.teacher_id = p_teacher_id and b.slot_id = p_slot_id and b.status = 'confirmed'
     order by b.start_time
  loop
    if p_start >= cursor_time and p_end <= scan_row.start_time and scan_row.start_time - cursor_time > interval '30 minutes' then gap_valid := true; end if;
    if scan_row.end_time > cursor_time then cursor_time := scan_row.end_time; end if;
  end loop;
  if p_start >= cursor_time and p_end <= slot_row.end_time and slot_row.end_time - cursor_time > interval '30 minutes' then gap_valid := true; end if;
  if not gap_valid then raise exception 'booking_not_available'; end if;

  insert into public.bookings (teacher_id, slot_id, student_id, start_time, end_time, region, locks_region)
  values (p_teacher_id, p_slot_id, p_student_id, p_start, p_end, student_row.region, false)
  returning * into booking_row;
  return booking_row;
end;
$function$;
revoke all on function public.teacher_book_existing_student(uuid, uuid, uuid, time, time) from public, anon;
grant execute on function public.teacher_book_existing_student(uuid, uuid, uuid, time, time) to authenticated;

create or replace function public.teacher_create_booking(
  p_teacher_id uuid,
  p_slot_id uuid,
  p_start time,
  p_end time,
  p_name text,
  p_grade text,
  p_school text,
  p_focus text,
  p_location text,
  p_phone text,
  p_material public.material_plan,
  p_region text
)
returns public.bookings
language plpgsql security definer set search_path = public
as $function$
declare
  slot_row public.availability_slots;
  student_row public.students;
  booking_row public.bookings;
begin
  if not public.is_teacher() or auth.uid() is distinct from p_teacher_id then raise exception 'teacher_only'; end if;
  if char_length(trim(p_name)) not between 1 and 80 or char_length(trim(p_grade)) not between 1 and 40 or char_length(trim(p_school)) not between 1 and 120 or char_length(trim(p_focus)) not between 1 and 240 or char_length(trim(p_location)) not between 1 and 240 or char_length(trim(p_phone)) not between 1 and 40 or char_length(trim(p_region)) not between 1 and 80 then
    raise exception 'invalid_student_input';
  end if;
  select * into slot_row from public.availability_slots where id = p_slot_id and teacher_id = p_teacher_id and open for update;
  if slot_row.id is null or p_start >= p_end or p_start < slot_row.start_time or p_end > slot_row.end_time then raise exception 'invalid_booking_time'; end if;
  if exists (select 1 from public.bookings where slot_id = p_slot_id and teacher_id = p_teacher_id and status = 'confirmed' and p_start < end_time and p_end > start_time) then raise exception 'booking_conflict'; end if;
  insert into public.students (teacher_id, name, grade, school, focus, location, phone, material, region)
    values (p_teacher_id, trim(p_name), trim(p_grade), trim(p_school), trim(p_focus), trim(p_location), trim(p_phone), p_material, trim(p_region))
    returning * into student_row;
  insert into public.bookings (teacher_id, slot_id, student_id, start_time, end_time, region, locks_region)
    values (p_teacher_id, p_slot_id, student_row.id, p_start, p_end, trim(p_region), false)
    returning * into booking_row;
  return booking_row;
end;
$function$;
revoke all on function public.teacher_create_booking(uuid, uuid, time, time, text, text, text, text, text, text, public.material_plan, text) from public, anon;
grant execute on function public.teacher_create_booking(uuid, uuid, time, time, text, text, text, text, text, text, public.material_plan, text) to authenticated;
