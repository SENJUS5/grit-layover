-- =============================================================================
-- GRIT Layover - demo/refresh_demo.sql
--
-- Keeps the DEMO working as the calendar moves on. Two things:
--   1. Moves program_settings.badge_deadline to 31 Dec 2027. GRIT's real
--      deadline is 31 Dec 2026; once it passes, every student without a badge
--      becomes "Not eligible" and book_slot refuses them, which would leave
--      the demo with nothing to show. See the README.
--   2. Publishes 30-minute interview slots, 10:00-13:00 IST, for the next
--      30 days, for every active interviewer, so booking works again.
--      (seed.sql only creates 5 days of slots, relative to the day you seeded.)
--
-- Safe to run again: the deadline update is idempotent, and a slot is only
-- created where that interviewer has no open slot overlapping it. Nothing is
-- ever deleted or withdrawn; this file only updates one settings row and
-- inserts slots.
--
-- Run it AFTER 001-005 and seed.sql. It does not replace the seed.
--
-- The whole file is one transaction: if any part fails, nothing is applied.
-- The last statement is a report, so the Supabase SQL Editor shows it in the
-- result grid (the editor only displays the final statement's result).
-- =============================================================================

begin;

-- Attribute the settings change to "system" in the audit log. Slots are
-- created as the interviewer who owns them (create_slot requires that).
select _set_actor('system', null);

-- -------------------------------------------------------------- 1. deadline --
update program_settings
   set badge_deadline = date '2027-12-31'
 where id = 1
   and badge_deadline is distinct from date '2027-12-31';

-- ----------------------------------------------------------------- 2. slots --
drop table if exists demo_refresh_log;
create temp table demo_refresh_log (item text, detail text) on commit preserve rows;

do $$
declare
  v_minutes int := (select slot_minutes from program_settings where id = 1);
  v_created int := 0;
  v_skipped int := 0;
  v_failed  int := 0;
  r         record;
begin
  for r in
    select i.id   as interviewer_id,
           i.name as interviewer_name,
           ((ist_today() + d) + (time '10:00' + n * interval '30 minutes'))
             at time zone 'Asia/Kolkata' as starts_at
    from interviewers i
    cross join generate_series(1, 30) as d   -- the next 30 days
    cross join generate_series(0, 5)  as n   -- 10:00, 10:30, ... 12:30
    where i.is_active
    order by i.name, 3
  loop
    -- create_slot refuses a slot that does not start in the future.
    if r.starts_at <= now() then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    -- Already published (by the seed, by an interviewer, or by an earlier run
    -- of this file)? Leave it alone. slots_no_overlap would reject it anyway.
    if exists (
      select 1 from slots s
      where s.interviewer_id = r.interviewer_id
        and s.status = 'open'
        and tstzrange(s.starts_at, s.ends_at)
            && tstzrange(r.starts_at, r.starts_at + make_interval(mins => v_minutes))
    ) then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    begin
      perform create_slot(r.interviewer_id, r.starts_at, 'interviewer', r.interviewer_id::text);
      v_created := v_created + 1;
    exception when others then
      -- Belt and braces: never let one odd slot abort the whole refresh.
      v_failed := v_failed + 1;
      raise notice 'Skipped % for %: %', r.starts_at, r.interviewer_name, sqlerrm;
    end;
  end loop;

  insert into demo_refresh_log values
    ('Slots created this run', v_created::text),
    ('Slots already there (left alone)', v_skipped::text);
  if v_failed > 0 then
    insert into demo_refresh_log values ('Slots refused by the database', v_failed::text);
  end if;
end;
$$;

-- ---------------------------------------------------------------- 3. report --
-- One grid, because the SQL Editor shows only the last statement's result.
select ord, section, item, detail
from (
  -- The deadline students see.
  select 1 as ord, 'Deadline' as section,
         'badge_deadline' as item,
         to_char(badge_deadline, 'FMDD Mon YYYY')
           || ' (' || (badge_deadline - ist_today()) || ' days from today)' as detail
  from program_settings where id = 1

  union all
  -- Slots.
  select 2, 'Slots', 'Open future slots (all interviewers)', count(*)::text
  from slots where status = 'open' and starts_at > now()

  union all
  select 2, 'Slots', 'Bookable right now (available_slots)', count(*)::text
  from available_slots

  union all
  select 2, 'Slots', 'Last open slot starts',
         coalesce(format_ist(max(starts_at)), 'none')
  from slots where status = 'open' and starts_at > now()

  union all
  select 2, 'Slots', item, detail from demo_refresh_log

  union all
  -- Every student, on their own track. Novice always; a higher badge only
  -- when it says something ("Not ready" on Specialist is just noise).
  select 3, 'Students', j.student_name,
         concat_ws(' · ',
           j.level || ': ' || j.state,
           j.not_eligible_reason,
           case when j.slot_starts_at is not null
                then 'slot ' || format_ist(j.slot_starts_at) || ' with ' || j.interviewer_name end,
           case when j.retake_after is not null
                then 'can retake from ' || to_char(j.retake_after, 'FMDD Mon YYYY') end,
           case when j.final_steps_on_hold then 'final steps on hold (open case)' end,
           case when j.state = 'Not ready'
                then j.skills_cleared || ' of ' || j.skills_total || ' skills cleared' end)
  from student_journey j
  join students s on s.id = j.student_id
  where j.track = s.primary_track
    and (j.sequence = 1 or j.state <> 'Not ready')
) report
order by ord, item, detail;

commit;
