-- ---------------------------------------------------------------------------
-- A half-finished signup must not burn the code.
--
-- WHAT HAPPENED. Somebody started signing up, did not finish, and came back to
-- "That invite has already been used." They are signed in, they have no
-- profile, and the only thing that could have given them one is spent. The
-- sign-up screen's own advice -- ask the office for a code -- is the only way
-- out, and nothing on the screen says so.
--
-- There are three ways to reach that state and they are not the same problem:
--
--   1. The invite was applied to THIS account and the profile is gone.
--      Deleting a profile row directly leaves the auth user behind, and
--      apply_invite() has already stamped used_at.
--
--   2. The holder's account was deleted outright. `used_by` is
--      `references profiles on delete set null`, so it becomes NULL while
--      used_at stays set: the code is burnt pointing at nobody. This is the
--      one admin-delete-user causes, and its own message says "Please sign up
--      again" -- which that deletion has just made impossible.
--
--   3. They genuinely signed up twice and a real, live account holds the code.
--      Nothing should be re-applied here. A new invite is the right answer.
--
-- The fix is two halves. claim_invite() heals 1 and 2 where it can prove the
-- code was this person's. release_invite() lets the office unburn one
-- deliberately for everything else, instead of the current silent dead end.
--
-- Safe to re-run.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- The office can put a spent invite back into circulation.
--
-- Deliberately NOT a general "edit an invite": it clears exactly the two
-- columns that make a code unusable, leaves the role and the addressee alone,
-- and refuses a code that a live account is still holding -- releasing that one
-- would hand a second person the same role the first already has.
-- ---------------------------------------------------------------------------
create or replace function release_invite(supplied text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  inv invites%rowtype;
begin
  if not is_staff() then
    raise exception 'Only the transport office can release an invite.';
  end if;

  select * into inv from invites where upper(code) = upper(trim(supplied)) for update;
  if not found then
    return jsonb_build_object('ok', false, 'message', 'That invite code is not recognised.');
  end if;

  if inv.used_at is null then
    return jsonb_build_object('ok', false, 'message', 'That invite has not been used.');
  end if;

  -- Case 3. Somebody is using the account this code paid for.
  if inv.used_by is not null and exists (select 1 from profiles where id = inv.used_by) then
    return jsonb_build_object('ok', false, 'message',
      'A live account still holds that invite. Issue a new code instead, or remove '
      || 'that account first.');
  end if;

  update invites
  set used_at = null,
      used_by = null,
      -- An invite released weeks later would otherwise come back already
      -- expired, which reads to the person as the same dead end again.
      expires_at = greatest(expires_at, now() + interval '14 days')
  where id = inv.id;

  insert into audit_logs (entity_type, entity_id, action, new_value, reason, changed_by)
  values ('invites', inv.id, 'released',
          jsonb_build_object('code', inv.code, 'role', inv.role),
          'Invite put back into circulation after an unfinished signup.',
          auth.uid());

  return jsonb_build_object('ok', true, 'code', inv.code, 'role', inv.role);
end;
$$;

revoke execute on function release_invite(text) from public, anon;
grant execute on function release_invite(text) to authenticated;


-- ---------------------------------------------------------------------------
-- claim_invite(), now able to finish a signup it already started.
--
-- The added branch runs ONLY when the code can be shown to have been this
-- person's: either it was spent on this very account, or it was addressed to
-- this person's email and the account that spent it no longer exists. In both
-- cases re-applying gives them the role they were always meant to have, and
-- gives nobody anything new. Every other spent code is still refused.
-- ---------------------------------------------------------------------------
create or replace function claim_invite(
  code       text,
  given_name text default null,
  given_phone text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  me    uuid := auth.uid();
  u     record;
  inv   invites%rowtype;
  mine  boolean := false;
begin
  if me is null then
    return jsonb_build_object('ok', false, 'message', 'Sign in first.');
  end if;

  if exists (select 1 from profiles where id = me) then
    return jsonb_build_object('ok', false, 'message', 'This account is already set up.');
  end if;

  select email, phone into u from auth.users where id = me;

  -- Look the code up before validating, so a spent one can be examined rather
  -- than only refused.
  select * into inv from invites where upper(invites.code) = upper(trim(claim_invite.code)) for update;

  if found and inv.used_at is not null and inv.revoked_at is null then
    mine :=
      -- Case 1: spent on this very account. Nothing to prove.
      inv.used_by = me
      -- Case 2: addressed to this person, and whoever spent it is gone.
      or (inv.used_by is null
          and inv.email is not null
          and lower(inv.email) = lower(coalesce(u.email, '')));

    if mine then
      -- Clear the stamp so validate_invite() below sees a usable code. Same
      -- transaction, so a failure anywhere after this rolls the release back
      -- with it and the invite is never left half-freed.
      update invites set used_at = null, used_by = null where id = inv.id;

      insert into audit_logs (entity_type, entity_id, action, new_value, reason, changed_by)
      values ('invites', inv.id, 'reclaimed',
              jsonb_build_object('code', inv.code, 'role', inv.role),
              'Signup resumed on an account that never received a profile.', me);
    end if;
  end if;

  begin
    inv := validate_invite(claim_invite.code, u.email);
  exception when others then
    return jsonb_build_object('ok', false, 'message', sqlerrm);
  end;

  if given_name is not null and btrim(given_name) <> '' then
    inv.full_name := btrim(given_name);
  end if;

  perform apply_invite(inv, me, u.email, coalesce(nullif(btrim(given_phone), ''), u.phone));

  return jsonb_build_object('ok', true, 'role', inv.role, 'resumed', mine);
end;
$$;

revoke execute on function claim_invite(text, text, text) from public, anon;
grant execute on function claim_invite(text, text, text) to authenticated;


-- ---------------------------------------------------------------------------
-- Releasing the code when an account is deleted.
--
-- admin-delete-user tells the person "Please sign up again", and until now the
-- deletion itself made that impossible: the cascade nulls used_by and leaves
-- used_at set, so their code is spent and untraceable. A trigger is the right
-- place because the cascade is what does the damage, so anything that deletes a
-- profile -- the edge function, a SQL delete, a future screen -- is covered.
-- ---------------------------------------------------------------------------
create or replace function release_invites_of_deleted_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update invites
  set used_at = null,
      used_by = null,
      expires_at = greatest(expires_at, now() + interval '14 days')
  where used_by = old.id;
  return old;
end;
$$;

-- BEFORE delete, because the foreign key's ON DELETE SET NULL fires during the
-- delete and would otherwise have already erased the only link back to them.
drop trigger if exists on_profile_deleted_release_invites on profiles;
create trigger on_profile_deleted_release_invites
  before delete on profiles
  for each row execute function release_invites_of_deleted_profile();


-- ---------------------------------------------------------------------------
-- Spent codes whose holder no longer exists. These are the people who were
-- told to sign up again and could not.
-- ---------------------------------------------------------------------------
select code, role, email as issued_to, used_at, expires_at
from invites
where used_at is not null
  and revoked_at is null
  and (used_by is null or not exists (select 1 from profiles p where p.id = invites.used_by))
order by used_at desc;
