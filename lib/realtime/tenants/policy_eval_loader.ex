defmodule Realtime.Tenants.PolicyEvalLoader do
  @moduledoc """
  Reads a tenant's `realtime.messages` row-level security state out of Postgres and builds the
  `PolicyEval.Snapshot` policy_eval decides policies against.

  The queries and row-shaping here are the ones proven against real Postgres by
  `test/realtime/tenants/policy_eval_differential_test.exs`: this module is that test's loader, moved
  out of test code so production code (`Realtime.Tenants.PolicyEvalShadow`) and the differential test
  both run the same logic instead of two copies drifting apart.
  """

  require Logger

  alias PolicyEval.Snapshot
  alias Realtime.Database
  alias Realtime.Tenants.PolicyEvalProfile

  @functions_query """
  select n.nspname, p.proname, l.lanname, p.provolatile::text, p.prosecdef, p.proconfig,
         p.prorettype::regtype::text, p.prosrc
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  join pg_language l on l.oid = p.prolang
  where p.pronargs = 0 and (n.nspname, p.proname) in (('auth', 'uid'), ('auth', 'jwt'), ('auth', 'role'), ('auth', 'email'), ('realtime', 'topic'))
  order by n.nspname, p.proname
  """

  @policies_query """
  select polname, polcmd::text, polpermissive,
         array(select case when r = 0 then 'public' else r::regrole::text end from unnest(polroles) r),
         pg_get_expr(polqual, polrelid), pg_get_expr(polwithcheck, polrelid)
  from pg_policy where polrelid = 'realtime.messages'::regclass order by polname
  """

  @table_query "select relrowsecurity, relforcerowsecurity from pg_class where oid = 'realtime.messages'::regclass"

  # A superuser always bypasses RLS, like a role with BYPASSRLS, and has every privilege
  # (https://www.postgresql.org/docs/current/ddl-rowsecurity.html).
  @roles_query """
  select r.rolname, r.rolsuper or r.rolbypassrls,
         has_table_privilege(r.rolname, 'realtime.messages', 'SELECT'),
         has_table_privilege(r.rolname, 'realtime.messages', 'INSERT')
  from pg_roles r where r.rolname = any($1)
  """

  # What the library doesn't model and the owner of a project can set up, one boolean each and both
  # in one statement, so that a load pays one round trip for them. $1 is the roles the library
  # decides for and the roles a policy can name. In the order of the columns:
  #
  #   * role membership: a role the library decides for that is a member of another role a policy
  #     can name. Policies apply by inherited membership
  #     (https://www.postgresql.org/docs/current/sql-createpolicy.html). A role that bypasses RLS
  #     gets no policies applied, and pg_has_role is always true for a superuser, so those are left
  #     out. Roles that don't exist are not in pg_roles, so they are not considered.
  #   * triggers: a trigger on the table or one of its partitions, unless it is disabled.
  #     realtime.authorize inserts probe rows, so a trigger can skip or change the row, or fail the
  #     call. Every trigger counts, not only the ones for INSERT: telling them apart takes the bits
  #     of tgtype, which https://www.postgresql.org/docs/current/catalog-pg-trigger.html doesn't
  #     list.
  @unmodelled_setup_query """
  select
    exists(
      select 1
      from pg_roles m
      join pg_roles r on r.oid <> m.oid
      where m.rolname = any($1) and r.rolname = any($1)
        and not (m.rolsuper or m.rolbypassrls)
        and pg_has_role(m.oid, r.oid, 'MEMBER')
    ),
    (
      with recursive tables(oid) as (
        select 'realtime.messages'::regclass::oid
        union
        select i.inhrelid from pg_inherits i join tables t on i.inhparent = t.oid
      )
      select exists(
        select 1
        from pg_trigger g
        where g.tgrelid in (select oid from tables)
          and not g.tgisinternal
          and g.tgenabled <> 'D'
      )
    )
  """

  @doc """
  Loads a tenant's snapshot: opens a transaction on `db_conn`, reads everything `PolicyEval.Snapshot.new/2`
  needs, and parses and resolves every policy expression once, outside the transaction, for the
  profile of `realtime.messages` (`Realtime.Tenants.PolicyEvalProfile`).

  `db_conn` is whatever connection the caller already has for the tenant (the same one
  `Realtime.Tenants.Authorization` uses for the real check) — this module has no opinion on how it
  was obtained. The tenant's connection pool can be as small as one connection
  (`Database.pool_size_by_application_name/2`, `"realtime_connect" -> settings["db_pool"] || 1`) — the
  same pool the real check needs.

  Option `queue:` (default `false`): by default the load doesn't wait for a connection. Shadow mode
  and background refreshes are work nobody is waiting on, and queueing for a connection would risk
  delaying real traffic, so a tenant with no connection free right now is just another unavailable
  snapshot. With `queue: true` it waits like any other query, for a load that callers are waiting on
  (`Realtime.Tenants.PolicyEvalEnforce`).

  If some policies have parts policy_eval can't model, logs them once at `info`
  (`PolicyEvalUnsupportedPolicies`, see `PolicyEval.Snapshot.unsupported/1`). That is once per load, so
  roughly once per cache `refresh_after` and only for tenants with the shadow or the enforce flag on,
  and it shows which constructs to support next. It holds no policy names or SQL, by construction.
  """
  @spec load(DBConnection.conn(), String.t(), queue: boolean()) :: {:ok, Snapshot.t()} | {:error, term()}
  def load(db_conn, tenant_id, load_opts \\ []) do
    telemetry = [:realtime, :tenants, :policy_eval_snapshot_load]
    opts = Keyword.merge([queue: false, telemetry: telemetry, tenant_id: tenant_id], load_opts)

    # A transaction, not plain queries: read/1 pins `SET LOCAL search_path = ''`, which only takes
    # effect inside a transaction block.
    case Database.transaction(db_conn, &read/1, opts) do
      {:ok, input} ->
        snapshot = Snapshot.new(input, PolicyEvalProfile.profile())
        log_unsupported(snapshot, tenant_id)
        {:ok, snapshot}

      {:error, _} = error ->
        error
    end
  end

  defp log_unsupported(snapshot, tenant_id) do
    case Snapshot.unsupported(snapshot) do
      [] ->
        :ok

      unsupported ->
        code = "PolicyEvalUnsupportedPolicies"
        # no tenant metadata, as we do not want this experiment going to their logs confusing them
        # so log tenant inside of the message
        Logger.info("#{code}: #{inspect(%{tenant_id: tenant_id, unsupported: unsupported})}", error_code: code)
    end
  end

  @doc """
  Reads a tenant's RLS state from an already-open connection, inside a transaction, as the map
  `PolicyEval.Snapshot.new/2` expects.

  The deparsed policy text (`pg_get_expr`) and function source are qualified by the session's
  search_path, so it is pinned to `''` for the duration and restored after, the way
  `PolicyEval.Snapshot`'s moduledoc requires. Only has effect inside a transaction block, which is why
  this (and `read_functions/1`) must run inside one.

  `unmodelled_setup` lists what the library doesn't model (`PolicyEval.Snapshot`) and the owner of a
  Supabase project can set up, sorted. Any entry makes every decision fall back:

    * `:role_membership`: a role the library decides for is a member of another role a policy can
      name. Policies apply by inherited membership
      (https://www.postgresql.org/docs/current/sql-createpolicy.html). A role that bypasses RLS is
      left out, no policy applies to it
    * `:triggers`: a trigger on the table or a partition that isn't disabled. `realtime.authorize`
      inserts probe rows, so the triggers run as part of the real check, and the library only
      looks at the policies. A trigger that raises fails the check. A `BEFORE INSERT` trigger can
      change the row before the policy is checked against it
      (https://www.postgresql.org/docs/current/sql-createpolicy.html), or skip the row, and the
      write then comes back allowed whatever the policies say

  The other limits that the library names for its caller are not checked. They take a superuser,
  which the owner of a Supabase project isn't (tried as that role on Postgres 15 and 17): it can't
  set a default for the settings the policies read, the `search_path` of the role Realtime connects
  as isn't its to change and wins over a database default, it can't revoke privileges on the known
  functions, and a database's encoding is fixed when it is created.
  """
  @spec read(DBConnection.t()) :: map()
  def read(conn) do
    with_empty_search_path(conn, fn ->
      %{rows: [[rls_enabled, rls_forced]]} = Postgrex.query!(conn, @table_query, [])
      %{rows: roles} = Postgrex.query!(conn, @roles_query, [PolicyEvalProfile.profile().roles])
      %{rows: policies} = Postgrex.query!(conn, @policies_query, [])

      %{
        unmodelled_setup: unmodelled_setup(conn),
        rls_enabled: rls_enabled,
        rls_forced: rls_forced,
        roles:
          Map.new(roles, fn [name, bypass_rls, select, insert] ->
            {name, %{bypass_rls: bypass_rls, select: select, insert: insert}}
          end),
        policies:
          for [name, cmd, permissive, roles, qual, with_check] <- policies do
            %{name: name, cmd: cmd, permissive: permissive, roles: roles, qual: qual, with_check: with_check}
          end,
        functions: read_functions(conn)
      }
    end)
  end

  @doc """
  Reads the tenant's definitions of `auth.uid/jwt/role/email` and `realtime.topic`, the ones
  `Realtime.Tenants.PolicyEvalProfile` knows, from an already-open connection, inside a transaction.
  """
  @spec read_functions(DBConnection.t()) :: [map()]
  def read_functions(conn) do
    with_empty_search_path(conn, fn ->
      %{rows: functions} = Postgrex.query!(conn, @functions_query, [])

      for [schema, name, language, volatility, security_definer, config, return_type, source] <- functions do
        %{
          schema: schema,
          name: name,
          language: language,
          volatility: volatility,
          security_definer: security_definer,
          config: config,
          return_type: return_type,
          source: source
        }
      end
    end)
  end

  defp unmodelled_setup(conn) do
    profile = PolicyEvalProfile.profile()
    roles = Enum.uniq(profile.roles ++ profile.policy_roles)
    %{rows: [[role_membership, triggers]]} = Postgrex.query!(conn, @unmodelled_setup_query, [roles])

    for {kind, true} <- [role_membership: role_membership, triggers: triggers], do: kind
  end

  defp with_empty_search_path(conn, fun) do
    %{rows: [[search_path]]} = Postgrex.query!(conn, "SELECT current_setting('search_path')", [])
    Postgrex.query!(conn, "SET LOCAL search_path = ''", [])
    value = fun.()
    Postgrex.query!(conn, "SELECT set_config('search_path', $1, true)", [search_path])
    value
  end
end
