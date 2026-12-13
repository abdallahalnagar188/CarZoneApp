-- A customer who signs up with Google or Apple may skip the phone number.
--
-- WhatsApp codes are not connected yet, so the app cannot verify a number for a
-- Google/Apple account. The number becomes an optional extra in profile setup:
-- left empty, the customer is created without one; given, it is stored as typed
-- (unverified), exactly as step 3 of sync_customer_profile already allowed.
--
-- customers.phone keeps its format check and its unique key; both accept NULL.
-- Only the empty-input branch of step 3 changes: it no longer raises
-- phone_required. Everything else is the function from the production baseline.

alter table public.customers alter column phone drop not null;

CREATE OR REPLACE FUNCTION public.sync_customer_profile(p_phone text, p_name text DEFAULT NULL::text, p_locale text DEFAULT 'ar'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid uuid := (select auth.uid());
  v_cust public.customers%rowtype;
  v_verified text;
  v_owner_verified text;
  v_input text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  v_phone text;
  v_name text := nullif(trim(coalesce(p_name, '')), '');
begin
  if v_uid is null then
    raise exception 'not_authenticated';
  end if;
  if v_name is not null and length(v_name) < 2 then
    v_name := null;
  end if;

  -- 1. Already linked: refresh profile fields only (never phone or owner).
  select * into v_cust from public.customers where user_id = v_uid limit 1;
  if found then
    update public.customers
    set name = coalesce(v_name, name),
        locale = coalesce(p_locale, locale),
        last_active_at = now(),
        updated_at = now()
    where id = v_cust.id
    returning * into v_cust;
    return to_jsonb(v_cust);
  end if;

  -- The only phone we trust is the one Supabase Auth verified by SMS code.
  select nullif(regexp_replace(coalesce(u.phone, ''), '\D', '', 'g'), '')
    into v_verified
  from auth.users u
  where u.id = v_uid and u.phone_confirmed_at is not null;

  if v_verified is not null then
    -- 2. Verified phone: claim the customer with this number, unless another
    --    account has verified the same number too.
    select * into v_cust
    from public.customers
    where regexp_replace(phone, '\D', '', 'g') = v_verified
    order by (user_id is null) desc, created_at
    limit 1
    for update;

    if found then
      if v_cust.user_id is not null then
        select nullif(regexp_replace(coalesce(u.phone, ''), '\D', '', 'g'), '')
          into v_owner_verified
        from auth.users u
        where u.id = v_cust.user_id and u.phone_confirmed_at is not null;
        if v_owner_verified = v_verified then
          raise exception 'phone_in_use';
        end if;
      end if;
      update public.customers
      set user_id = v_uid,
          name = coalesce(v_name, name),
          locale = coalesce(p_locale, locale),
          last_active_at = now(),
          updated_at = now()
      where id = v_cust.id
      returning * into v_cust;
      return to_jsonb(v_cust);
    end if;
    v_phone := '+' || v_verified;
  else
    -- 3. No verified phone (Google/Apple sign-in): never link by phone, and do
    --    not let an unverified number shadow an existing customer. No number
    --    at all is allowed: the customer is created without one.
    if v_input = '' then
      v_phone := null;
    else
      if exists (select 1 from public.customers where regexp_replace(phone, '\D', '', 'g') = v_input) then
        raise exception 'phone_in_use';
      end if;
      v_phone := '+' || v_input;
    end if;
  end if;

  -- 4. Create a new customer once we have a name.
  if v_name is null then
    return null;
  end if;

  insert into public.customers (id, user_id, name, phone, locale, status, last_active_at)
  values (public.gen_id('cu'), v_uid, v_name, v_phone, coalesce(p_locale, 'ar'), 'active', now())
  returning * into v_cust;

  return to_jsonb(v_cust);
end;
$function$
;
