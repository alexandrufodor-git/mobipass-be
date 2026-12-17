-- Estimated final payment (residual) per company: part of the bike price moves out of the
-- monthly rate into one payment at the end of the contract. NULL residual_pct = old behaviour.

ALTER TABLE public.companies
  ADD COLUMN residual_pct numeric(5,2) CHECK (residual_pct >= 0 AND residual_pct <= 100);
COMMENT ON COLUMN public.companies.residual_pct IS
  'Estimated final payment as % of the bike price (VAT incl.), paid at the end of the contract. NULL = no final payment, the employee share is fully in the monthly rate.';

ALTER TABLE public.bike_benefits
  ADD COLUMN employee_final_price  numeric(10,2),
  ADD COLUMN employee_residual_pct numeric(5,2);
COMMENT ON COLUMN public.bike_benefits.employee_final_price IS
  'Estimated final payment, frozen at commit_to_bike with the monthly price. employee_monthly_price x months + this = employee_full_price. Cleared on choose_bike reset.';
COMMENT ON COLUMN public.bike_benefits.employee_residual_pct IS
  'companies.residual_pct at commit_to_bike.';

ALTER TABLE public.bike_orders
  ADD COLUMN residual_pct_estimated numeric(5,2),
  ADD COLUMN final_price_estimated  numeric(10,2),
  ADD COLUMN residual_pct_actual    numeric(5,2),
  ADD COLUMN final_price_actual     numeric(10,2);
COMMENT ON COLUMN public.bike_orders.final_price_estimated IS
  'Frozen from bike_benefits.employee_final_price at contract creation.';
COMMENT ON COLUMN public.bike_orders.final_price_actual IS
  'Set at the end-of-contract evaluation (how much the bike was used). NULL until then.';

-- employee_price = what the employee pays in total (unchanged). The monthly rate is floored to
-- the cent and the final payment takes the rounding remainder, so rate x months + final = total.
CREATE FUNCTION public.calc_employee_prices(
  p_full_price numeric, p_monthly_subsidy numeric, p_contract_months integer, p_residual_pct numeric
) RETURNS TABLE(employee_price numeric, monthly_employee_price numeric, final_price numeric)
  LANGUAGE sql IMMUTABLE
  AS $$
  WITH t AS (
    SELECT GREATEST(0::numeric, p_full_price - p_monthly_subsidy * p_contract_months::numeric) AS total
    WHERE p_full_price IS NOT NULL AND p_monthly_subsidy IS NOT NULL
      AND p_contract_months IS NOT NULL AND p_contract_months > 0
  ), r AS (
    SELECT total,
           CASE WHEN p_residual_pct IS NULL THEN NULL
                ELSE LEAST(total, round(p_full_price * p_residual_pct / 100, 2)) END AS residual
    FROM t
  ), m AS (
    SELECT total, residual,
           CASE WHEN residual IS NULL THEN total / p_contract_months::numeric
                ELSE floor((total - residual) / p_contract_months::numeric * 100) / 100 END AS monthly
    FROM r
  )
  SELECT m.total,
         CASE WHEN m.residual IS NULL THEN m.monthly ELSE round(m.monthly, 2) END,
         CASE WHEN m.residual IS NULL THEN NULL ELSE round(m.total - m.monthly * p_contract_months::numeric, 2) END
  FROM (SELECT 1) one LEFT JOIN m ON true;
$$;
GRANT ALL ON FUNCTION public.calc_employee_prices(numeric, numeric, integer, numeric) TO anon, authenticated, service_role;

CREATE OR REPLACE VIEW "public"."bikes_with_my_pricing" WITH ("security_invoker"='on') AS
 SELECT "b"."id",
    "b"."name",
    "b"."created_at",
    "b"."updated_at",
    "b"."brand",
    "b"."description",
    "b"."image_url",
    "b"."full_price",
    "b"."employee_price",
    "b"."weight_kg",
    "b"."charge_time_hours",
    "b"."range_max_km",
    "b"."power_wh",
    "b"."engine",
    "b"."supported_features",
    "b"."frame_material",
    "b"."frame_size",
    "b"."wheel_size",
    "b"."wheel_bandwidth",
    "b"."lock_type",
    "b"."sku",
    "d"."name" AS "dealer_name",
    "d"."address" AS "dealer_address",
    "d"."lat" AS "dealer_lat",
    "d"."lon" AS "dealer_lon",
    "d"."phone" AS "dealer_phone",
    "b"."available_for_test",
    "b"."in_stock",
    "b"."type",
    "b"."images",
    "c"."monthly_benefit_subsidy",
    "c"."contract_months",
    "c"."contract_months" AS "employee_contract_month",
    "c"."currency",
    "prices"."employee_price" AS "employee_full_price",
    "prices"."monthly_employee_price" AS "employee_monthly_price",
    "public"."specifications"("b".*) AS "specifications",
    "c"."insurance_provider",
    "c"."helmet_provider",
    "c"."show_final_buy",
    "prices"."final_price" AS "estimated_final_price"
   FROM (((("public"."bikes" "b"
     JOIN "public"."dealers" "d" ON (("d"."id" = "b"."dealer_id")))
     LEFT JOIN "public"."profiles" "me" ON (("me"."user_id" = "auth"."uid"())))
     LEFT JOIN "public"."companies" "c" ON (("c"."id" = "me"."company_id")))
     LEFT JOIN LATERAL "public"."calc_employee_prices"("b"."full_price", "c"."monthly_benefit_subsidy", "c"."contract_months", "c"."residual_pct") "prices"("employee_price", "monthly_employee_price", "final_price") ON (true))
  WHERE (("c"."copilot_bike_ids" IS NULL) OR ("b"."id" = ANY ("c"."copilot_bike_ids")));

CREATE OR REPLACE FUNCTION "public"."update_bike_benefit_status"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- HR terminal states: never overwrite automatically
  IF TG_OP = 'UPDATE'
     AND OLD.benefit_status IN (
       'insurance_claim'::public.benefit_status,
       'terminated'::public.benefit_status
     ) THEN
    RETURN NEW;
  END IF;

  -- Snap currency + contract_months only on new benefit creation
  IF TG_OP = 'INSERT' THEN
    SELECT t.currency, t.contract_months
    INTO   NEW.employee_currency, NEW.employee_contract_months
    FROM   public.get_company_terms_for_user(NEW.user_id) t;
  END IF;

  IF NEW.step IS NULL THEN
    NEW.benefit_status := 'inactive'::public.benefit_status;

  ELSIF NEW.step = 'choose_bike'::public.bike_benefit_step THEN
    IF TG_OP = 'UPDATE'
       AND (OLD.step IS NULL OR OLD.step <> 'choose_bike'::public.bike_benefit_step) THEN
      NEW.live_test_sent_at           := NULL;
      NEW.live_test_checked_in_at     := NULL;
      NEW.committed_at                := NULL;
      NEW.contract_requested_at       := NULL;
      NEW.contract_viewed_at          := NULL;
      NEW.contract_employee_signed_at := NULL;
      NEW.contract_employer_signed_at := NULL;
      NEW.contract_approved_at        := NULL;
      NEW.contract_declined_at        := NULL;
      NEW.delivered_at                := NULL;
      NEW.copilot_stopped_at          := NULL;
      NEW.live_test_booked_push_at    := NULL;
      NEW.live_test_today_push_at     := NULL;
      NEW.live_test_confirm_push_at   := NULL;
      NEW.live_test_next_day_push_at  := NULL;
      NEW.contract_status             := NULL;
      NEW.employee_full_price         := NULL;
      NEW.employee_monthly_price      := NULL;
      NEW.employee_contract_months    := NULL;
      NEW.employee_final_price        := NULL;
      NEW.employee_residual_pct       := NULL;
      DELETE FROM public.bike_orders WHERE bike_benefit_id = NEW.id;
      DELETE FROM public.contracts WHERE bike_benefit_id = NEW.id;
      -- Reset onboarding status when going back to choose_bike
      UPDATE public.profiles SET onboarding_status = false WHERE user_id = NEW.user_id;
    END IF;
    NEW.benefit_status := 'searching'::public.benefit_status;

  ELSIF NEW.step = 'book_live_test'::public.bike_benefit_step THEN
    IF NEW.live_test_sent_at IS NOT NULL THEN
      NEW.benefit_status := 'testing'::public.benefit_status;
    ELSE
      NEW.benefit_status := 'searching'::public.benefit_status;
    END IF;

  ELSIF NEW.step = 'commit_to_bike'::public.bike_benefit_step THEN
    IF NEW.bike_id IS NOT NULL THEN
      SELECT p.employee_price, p.monthly_employee_price, p.final_price, t.contract_months, c.residual_pct
      INTO   NEW.employee_full_price, NEW.employee_monthly_price, NEW.employee_final_price,
             NEW.employee_contract_months, NEW.employee_residual_pct
      FROM         public.bikes b
      JOIN         public.get_company_terms_for_user(NEW.user_id) t ON true
      JOIN         public.profiles pr ON pr.user_id = NEW.user_id
      JOIN         public.companies c ON c.id = pr.company_id
      CROSS JOIN LATERAL public.calc_employee_prices(
                   b.full_price, t.monthly_benefit_subsidy, t.contract_months, c.residual_pct
                 ) p
      WHERE  b.id = NEW.bike_id;
    END IF;

    IF NEW.committed_at IS NOT NULL THEN
      NEW.benefit_status := 'active'::public.benefit_status;
    ELSIF NEW.live_test_sent_at IS NOT NULL THEN
      NEW.benefit_status := 'testing'::public.benefit_status;
    ELSE
      NEW.benefit_status := 'searching'::public.benefit_status;
    END IF;

  ELSIF NEW.step = 'sign_contract'::public.bike_benefit_step THEN
    IF NEW.committed_at IS NOT NULL THEN
      NEW.benefit_status := 'active'::public.benefit_status;
    ELSE
      NEW.benefit_status := COALESCE(OLD.benefit_status, 'searching'::public.benefit_status);
    END IF;

  ELSIF NEW.step = 'pickup_delivery'::public.bike_benefit_step THEN
    NEW.benefit_status := COALESCE(OLD.benefit_status, 'active'::public.benefit_status);

  END IF;

  -- Mark onboarding complete when delivered_at is set
  IF TG_OP = 'UPDATE'
     AND OLD.delivered_at IS NULL
     AND NEW.delivered_at IS NOT NULL THEN
    UPDATE public.profiles SET onboarding_status = true WHERE user_id = NEW.user_id;
  END IF;

  RETURN NEW;
END;
$$;

DROP FUNCTION public.calc_employee_prices(numeric, numeric, integer);

UPDATE public.companies SET residual_pct = 15 WHERE name IN ('Cadran', 'Jpard');
