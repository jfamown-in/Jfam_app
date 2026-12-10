-- Sync production Supabase schema fixes for JFAM app:
-- 1. Add nullable latitude/longitude + range checks to public.saved_addresses
-- 2. Rename public.cart_items columns ("price per unit" -> price, created_time -> created_at, updated_time -> updated_at)
-- 3. Harden public.handle_new_user_profile() so duplicate mobile never aborts auth.users signup with HTTP 500
-- 4. Add public.check_signup_availability(p_mobile, p_email) boolean RPC for frontend pre-signup checks
-- 5. Backfill missing public.profiles rows for existing auth.users
-- 6. Drop redundant duplicate RLS policies on public.profiles and public.saved_addresses
-- 7. Snapshot delivery_latitude/delivery_longitude onto public.orders inside public.create_checkout()

BEGIN;

-- 1. saved_addresses coordinates + range constraints
ALTER TABLE public.saved_addresses
  ADD COLUMN IF NOT EXISTS latitude double precision,
  ADD COLUMN IF NOT EXISTS longitude double precision;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'saved_addresses_lat_range'
  ) THEN
    ALTER TABLE public.saved_addresses
      ADD CONSTRAINT saved_addresses_lat_range
      CHECK (latitude IS NULL OR latitude BETWEEN -90 AND 90);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'saved_addresses_lng_range'
  ) THEN
    ALTER TABLE public.saved_addresses
      ADD CONSTRAINT saved_addresses_lng_range
      CHECK (longitude IS NULL OR longitude BETWEEN -180 AND 180);
  END IF;
END $$;

-- 2. cart_items column alignment with frontend PostgREST queries
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'cart_items' AND column_name = 'price per unit'
  ) THEN
    ALTER TABLE public.cart_items RENAME COLUMN "price per unit" TO price;
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'cart_items' AND column_name = 'created_time'
  ) THEN
    ALTER TABLE public.cart_items RENAME COLUMN created_time TO created_at;
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'cart_items' AND column_name = 'updated_time'
  ) THEN
    ALTER TABLE public.cart_items RENAME COLUMN updated_time TO updated_at;
  END IF;
END $$;

-- 3. Harden handle_new_user_profile() trigger function
CREATE OR REPLACE FUNCTION public.handle_new_user_profile()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  clean_mobile text;
  clean_email text;
  mobile_taken boolean := false;
begin
  clean_mobile := nullif(
    regexp_replace(coalesce(new.raw_user_meta_data->>'mobile', ''), '\D', '', 'g'),
    ''
  );
  clean_email := coalesce(
    nullif(lower(trim(coalesce(new.email, ''))), ''),
    new.id::text || '@noemail.local'
  );

  if clean_mobile is not null then
    select exists (
      select 1
      from public.profiles p
      where p.id <> new.id
        and regexp_replace(coalesce(p.mobile, ''), '\D', '', 'g') = clean_mobile
    ) into mobile_taken;

    if mobile_taken then
      clean_mobile := null;
    end if;
  end if;

  insert into public.profiles (
    id,
    name,
    mobile,
    email
  )
  values (
    new.id,
    coalesce(
      nullif(trim(new.raw_user_meta_data->>'name'), ''),
      nullif(split_part(clean_email, '@', 1), ''),
      'User'
    ),
    clean_mobile,
    clean_email
  )
  on conflict (id) do update
  set
    email = excluded.email,
    name = coalesce(nullif(public.profiles.name, ''), excluded.name),
    mobile = coalesce(nullif(public.profiles.mobile, ''), excluded.mobile);

  return new;
end;
$function$;

-- 4. Safe pre-signup availability RPC (booleans only, no PII)
CREATE OR REPLACE FUNCTION public.check_signup_availability(
  p_mobile text DEFAULT NULL,
  p_email text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT jsonb_build_object(
    'mobile_taken',
    CASE
      WHEN nullif(regexp_replace(coalesce(p_mobile, ''), '\D', '', 'g'), '') IS NULL THEN false
      ELSE EXISTS (
        SELECT 1 FROM public.profiles
        WHERE regexp_replace(coalesce(mobile, ''), '\D', '', 'g') =
              regexp_replace(coalesce(p_mobile, ''), '\D', '', 'g')
      )
    END,
    'email_taken',
    CASE
      WHEN nullif(lower(trim(coalesce(p_email, ''))), '') IS NULL THEN false
      ELSE EXISTS (
        SELECT 1 FROM public.profiles
        WHERE lower(email) = lower(trim(p_email))
      )
    END
  );
$$;

GRANT EXECUTE ON FUNCTION public.check_signup_availability(text, text) TO anon, authenticated;

-- 5. Backfill any missing public.profiles rows for existing auth.users
INSERT INTO public.profiles (id, name, mobile, email)
SELECT
  u.id,
  coalesce(
    nullif(trim(u.raw_user_meta_data->>'name'), ''),
    nullif(split_part(lower(trim(u.email)), '@', 1), ''),
    'User'
  ),
  CASE
    WHEN nullif(regexp_replace(coalesce(u.raw_user_meta_data->>'mobile', ''), '\D', '', 'g'), '') IS NULL THEN NULL
    WHEN EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE regexp_replace(coalesce(p.mobile, ''), '\D', '', 'g') =
            regexp_replace(coalesce(u.raw_user_meta_data->>'mobile', ''), '\D', '', 'g')
    ) THEN NULL
    ELSE regexp_replace(coalesce(u.raw_user_meta_data->>'mobile', ''), '\D', '', 'g')
  END,
  lower(trim(u.email))
FROM auth.users u
LEFT JOIN public.profiles p ON p.id = u.id
WHERE p.id IS NULL
  AND u.email IS NOT NULL
ON CONFLICT DO NOTHING;

-- 6. Drop redundant duplicate RLS policies
DROP POLICY IF EXISTS "profiles: insert own" ON public.profiles;
DROP POLICY IF EXISTS "profiles: read own" ON public.profiles;
DROP POLICY IF EXISTS "profiles: update own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_insert_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_update_own" ON public.profiles;

DROP POLICY IF EXISTS "saved_addresses_delete_own" ON public.saved_addresses;
DROP POLICY IF EXISTS "saved_addresses_insert_own" ON public.saved_addresses;
DROP POLICY IF EXISTS "saved_addresses_select_own" ON public.saved_addresses;
DROP POLICY IF EXISTS "saved_addresses_update_own" ON public.saved_addresses;

-- 7. Snapshot delivery coordinates onto orders inside create_checkout()
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_latitude double precision,
  ADD COLUMN IF NOT EXISTS delivery_longitude double precision;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'orders_delivery_lat_range'
  ) THEN
    ALTER TABLE public.orders
      ADD CONSTRAINT orders_delivery_lat_range
      CHECK (delivery_latitude IS NULL OR delivery_latitude BETWEEN -90 AND 90);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'orders_delivery_lng_range'
  ) THEN
    ALTER TABLE public.orders
      ADD CONSTRAINT orders_delivery_lng_range
      CHECK (delivery_longitude IS NULL OR delivery_longitude BETWEEN -180 AND 180);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.create_checkout(p_items jsonb, p_delivery_address_id text, p_payment_method text, p_milkcash_requested numeric, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_method text := lower(trim(coalesce(p_payment_method, '')));
  v_items jsonb := coalesce(p_items, '[]'::jsonb);
  v_checkout public.checkout_attempts%rowtype;
  v_existing_order public.orders%rowtype;
  v_payment public.payment_attempts%rowtype;
  v_address public.saved_addresses%rowtype;
  v_order_id text;
  v_item jsonb;
  v_product public.product_catalog%rowtype;
  v_index integer := 0;
  v_unit_price numeric(12,2);
  v_packets integer;
  v_line_total numeric(12,2);
  v_quantity_multiplier numeric(12,4);
  v_order_total numeric(12,2) := 0;
  v_cod_fee numeric(12,2) := 0;
  v_wallet_requested numeric(12,2) := greatest(0, coalesce(p_milkcash_requested, 0));
  v_wallet_balance numeric(12,2) := 0;
  v_wallet_used numeric(12,2) := 0;
  v_payable numeric(12,2) := 0;
  v_order_category text := 'Delivery';
  v_response jsonb;
begin
  if v_user_id is null then
    raise exception 'authentication required';
  end if;

  if v_method not in ('cod', 'upi') then
    raise exception 'unsupported payment method';
  end if;

  if p_idempotency_key is null or length(trim(p_idempotency_key)) < 8 then
    raise exception 'valid idempotency key required';
  end if;

  if jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) = 0 then
    raise exception 'checkout requires at least one item';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));

  insert into public.checkout_attempts (user_id, idempotency_key, request_payload)
  values (
    v_user_id,
    trim(p_idempotency_key),
    jsonb_build_object(
      'items', v_items,
      'delivery_address_id', p_delivery_address_id,
      'payment_method', v_method,
      'milkcash_requested', v_wallet_requested
    )
  )
  on conflict (user_id, idempotency_key) do nothing;

  select * into v_checkout
  from public.checkout_attempts
  where user_id = v_user_id and idempotency_key = trim(p_idempotency_key)
  for update;

  if v_checkout.order_id is not null then
    select * into v_existing_order from public.orders where id = v_checkout.order_id;
    select * into v_payment from public.payment_attempts where checkout_attempt_id = v_checkout.id order by created_at desc limit 1;
    return jsonb_build_object(
      'idempotent', true,
      'orderId', v_existing_order.id,
      'status', v_existing_order.status,
      'paymentAttemptId', v_payment.id,
      'paymentState', v_payment.status,
      'paymentMethod', v_payment.payment_method,
      'totalAmount', v_existing_order.total_amount,
      'walletUsed', v_existing_order.wallet_amount,
      'payableAmount', v_existing_order.payable_amount,
      'walletBalance', public.get_wallet_balance()
    );
  end if;

  select * into v_address
  from public.saved_addresses
  where user_id = v_user_id and local_id::text = coalesce(p_delivery_address_id, '')
  order by updated_at desc
  limit 1;

  if not found then
    select * into v_address
    from public.saved_addresses
    where user_id = v_user_id
    order by created_at asc
    limit 1;
  end if;

  if v_address.id is null then
    raise exception 'delivery address required';
  end if;

  v_order_id := 'JFAM-' || to_char(now(), 'YYYYMMDDHH24MISS') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));

  for v_item in select * from jsonb_array_elements(v_items) loop
    v_index := v_index + 1;

    select * into v_product
    from public.product_catalog
    where lower(product_name) = lower(trim(coalesce(v_item->>'productName', v_item->>'name')))
    limit 1;

    if v_product.product_name is null then
      raise exception 'product not found: %', coalesce(v_item->>'productName', v_item->>'name');
    end if;

    if coalesce(v_product.is_available, true) is not true then
      raise exception 'product unavailable: %', v_product.product_name;
    end if;

    v_packets := greatest(1, coalesce(nullif(v_item->>'packets', '')::integer, 1));
    v_quantity_multiplier := case
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('0.1', '.1', '100g', '100 g') then 0.1
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('0.25', '.25', '250ml', '250 ml', '250g', '250 g') then 0.25
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('0.5', '.5', '500ml', '500 ml', '500g', '500 g') then 0.5
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('1', '1l', '1 l', '1 litre', '1kg', '1 kg') then 1
      else 1
    end;
    v_unit_price := round(public.jfam_plan_price(
      v_product.monthly_price,
      v_product.fifteen_day_price,
      v_product.weekly_price,
      v_product.one_time_price,
      v_product.custom_price,
      v_product.default_price,
      v_item->>'plan'
    ) * v_quantity_multiplier, 2);
    v_line_total := round(v_unit_price * v_packets, 2);
    v_order_total := v_order_total + v_line_total;

    if lower(coalesce(v_item->>'plan', '')) not like '%one time%' then
      v_order_category := 'Subscription';
    end if;
  end loop;

  if v_order_total <= 0 then
    raise exception 'checkout total must be greater than zero';
  end if;

  if v_method = 'cod' then
    v_cod_fee := 10;
  end if;

  select coalesce(sum(amount), 0) into v_wallet_balance
  from public.wallet_transactions
  where user_id = v_user_id;

  v_wallet_used := least(v_wallet_requested, v_wallet_balance, v_order_total + v_cod_fee);
  v_payable := round(v_order_total + v_cod_fee - v_wallet_used, 2);

  insert into public.orders (
    id, user_id, ordered_at, payment_mode, status, delivery_status,
    customer_name, customer_phone, customer_email, address, delivery_address,
    delivery_address_id, delivery_latitude, delivery_longitude, customer_type, order_category, cod_fee, total_amount,
    wallet_amount, payable_amount, checkout_attempt_id, created_by_rpc
  ) values (
    v_order_id, v_user_id, now(),
    case when v_method = 'cod' then 'Cash On Delivery' else 'UPI' end,
    case when v_method = 'cod' and v_payable > 0 then 'COD Pending' when v_payable = 0 then 'Confirmed' else 'PENDING_PAYMENT_VERIFICATION' end,
    case when v_method = 'cod' and v_payable > 0 then 'Confirmed' when v_payable = 0 then 'Confirmed' else 'PENDING_PAYMENT_VERIFICATION' end,
    coalesce(v_address.name, 'Customer'),
    v_address.mobile,
    (select email from auth.users where id = v_user_id),
    concat_ws(', ', nullif(v_address.house, ''), nullif(v_address.street, ''), nullif(v_address.town, ''), nullif(v_address.city, ''), nullif(v_address.state, ''), nullif(v_address.pin, '')),
    concat_ws(', ', nullif(v_address.house, ''), nullif(v_address.street, ''), nullif(v_address.town, ''), nullif(v_address.city, ''), nullif(v_address.state, ''), nullif(v_address.pin, '')),
    v_address.local_id::text,
    v_address.latitude,
    v_address.longitude,
    'Customer', v_order_category, v_cod_fee, round(v_order_total + v_cod_fee, 2),
    v_wallet_used, v_payable, v_checkout.id, true
  );

  v_index := 0;
  for v_item in select * from jsonb_array_elements(v_items) loop
    v_index := v_index + 1;

    select * into v_product
    from public.product_catalog
    where lower(product_name) = lower(trim(coalesce(v_item->>'productName', v_item->>'name')))
    limit 1;

    v_packets := greatest(1, coalesce(nullif(v_item->>'packets', '')::integer, 1));
    v_quantity_multiplier := case
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('0.1', '.1', '100g', '100 g') then 0.1
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('0.25', '.25', '250ml', '250 ml', '250g', '250 g') then 0.25
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('0.5', '.5', '500ml', '500 ml', '500g', '500 g') then 0.5
      when lower(trim(coalesce(v_item->>'quantity', ''))) in ('1', '1l', '1 l', '1 litre', '1kg', '1 kg') then 1
      else 1
    end;
    v_unit_price := round(public.jfam_plan_price(
      v_product.monthly_price,
      v_product.fifteen_day_price,
      v_product.weekly_price,
      v_product.one_time_price,
      v_product.custom_price,
      v_product.default_price,
      v_item->>'plan'
    ) * v_quantity_multiplier, 2);
    v_line_total := round(v_unit_price * v_packets, 2);

    insert into public.order_items (
      order_id, user_id, item_index, product_name, price, image_url, quantity,
      packets, start_date, end_date, slot, plan, unit_price_snapshot,
      line_total_snapshot, product_snapshot
    ) values (
      v_order_id, v_user_id, v_index, v_product.product_name, v_line_total,
      v_product.image_url, coalesce(v_item->>'quantity', v_product.unit_label),
      v_packets, nullif(v_item->>'startDate', '')::date, nullif(v_item->>'endDate', '')::date, v_item->>'slot', v_item->>'plan',
      v_unit_price, v_line_total,
      jsonb_build_object(
        'product_name', v_product.product_name,
        'category', v_product.category,
        'image_url', v_product.image_url,
        'unit_label', v_product.unit_label,
        'default_price', v_product.default_price,
        'selected_plan', v_item->>'plan'
      )
    );
  end loop;

  if v_wallet_used > 0 then
    insert into public.wallet_transactions (
      user_id, operation, amount, reference, related_order_id, metadata
    ) values (
      v_user_id, 'debit', -v_wallet_used, 'checkout:' || v_checkout.id::text, v_order_id,
      jsonb_build_object('checkout_attempt_id', v_checkout.id, 'order_id', v_order_id)
    );
  end if;

  insert into public.payment_attempts (
    user_id, checkout_attempt_id, order_id, provider, payment_method, status,
    amount, amount_paise, currency
  ) values (
    v_user_id, v_checkout.id, v_order_id, 'razorpay', v_method,
    case when v_payable = 0 then 'paid' when v_method = 'cod' then 'pending' else 'requires_action' end,
    v_payable, greatest(0, round(v_payable * 100)::integer), 'INR'
  ) returning * into v_payment;

  v_response := jsonb_build_object(
    'idempotent', false,
    'orderId', v_order_id,
    'status', (select status from public.orders where id = v_order_id),
    'paymentAttemptId', v_payment.id,
    'paymentState', v_payment.status,
    'paymentMethod', v_payment.payment_method,
    'totalAmount', round(v_order_total + v_cod_fee, 2),
    'walletUsed', v_wallet_used,
    'payableAmount', v_payable,
    'walletBalance', v_wallet_balance - v_wallet_used
  );

  update public.checkout_attempts
  set status = 'order_created', order_id = v_order_id, response_payload = v_response, updated_at = now()
  where id = v_checkout.id;

  return v_response;
exception
  when others then
    update public.checkout_attempts
    set status = 'failed', error_message = sqlerrm, updated_at = now()
    where user_id = v_user_id and idempotency_key = trim(coalesce(p_idempotency_key, ''));
    raise;
end;
$function$;

COMMIT;

NOTIFY pgrst, 'reload schema';
