defmodule Realtime.Tenants.Migrations.GrantRealtimeAdminToPostgresWithoutPolicyGrants do
  @moduledoc false

  use Ecto.Migration

  # postgres must be able to manage policies on the realtime tables, which supabase_realtime_admin
  # owns. Where supautils.policy_grants does not give postgres that right, postgres needs
  # membership in supabase_realtime_admin. Tenants loaded from an older dump never got it.
  def up do
    execute("""
    DO $$
    DECLARE
      grants text := coalesce(current_setting('supautils.policy_grants', true), '');
    BEGIN
      IF NOT (grants LIKE '%realtime.messages%' AND grants LIKE '%realtime.subscription%') THEN
        GRANT supabase_realtime_admin TO postgres;
      END IF;
    END $$;
    """)
  end

  # Tenants that ran every migration had this membership before, so it stays.
  def down, do: :ok
end
