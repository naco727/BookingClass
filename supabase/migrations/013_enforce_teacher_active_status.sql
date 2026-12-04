-- Check the current teacher record for every protected operation, including with an older JWT.
create or replace function public.is_teacher()
returns boolean
language sql stable security definer
set search_path = ''
as $function$
  select coalesce((select auth.jwt()) -> 'app_metadata' ->> 'role' = 'teacher', false)
    and exists (
      select 1
      from public.teachers t
      where t.id = (select auth.uid()) and t.active
    );
$function$;

revoke all on function public.is_teacher() from public, anon;
grant execute on function public.is_teacher() to authenticated;

-- Teachers update their own display name through the existing RLS policy.
revoke update on table public.teachers from public, anon, authenticated;
revoke update (id, slug, active, created_at) on table public.teachers from public, anon, authenticated;
grant update (display_name) on table public.teachers to authenticated;
