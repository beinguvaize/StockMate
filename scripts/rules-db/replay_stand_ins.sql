-- Tables the migrations or the functions read and that were not captured: only the columns
-- they name. Not production's definitions. For replay.sh.
CREATE TABLE public.tenants (id uuid PRIMARY KEY, name text, plan text, plan_status text, status text, owner_id uuid,
  trial_ends_at timestamptz, plan_expires_at timestamptz, current_period_end timestamptz, subscription_status text,
  trial_end_date timestamptz, plan_paid_until timestamptz, plan_after_period text, created_at timestamptz DEFAULT now(),
  updated_at timestamptz, deleted_at timestamptz, settings jsonb,
  business_type text NOT NULL DEFAULT 'RETAIL', modules jsonb NOT NULL DEFAULT '{}');
CREATE TABLE IF NOT EXISTS auth.users (id uuid PRIMARY KEY, email text);
CREATE TABLE public.vehicles (id text PRIMARY KEY, tenant_id uuid, name text, deleted_at timestamptz);
CREATE TABLE public.routes (id text PRIMARY KEY, tenant_id uuid, "vehicleId" text, "driverId" text, status text,
  final_odometer text, actual_cash numeric, reconciled_at text, deleted_at timestamptz);
CREATE TABLE public.audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, actor_id uuid, actor_email text,
  action text, entity_type text, entity_id text, summary text, metadata jsonb, created_at timestamptz DEFAULT now());
