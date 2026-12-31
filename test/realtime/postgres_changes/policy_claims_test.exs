defmodule Realtime.PostgresChanges.PolicyClaimsTest do
  use Realtime.DataCase, async: true

  alias Realtime.PostgresChanges.PolicyClaims
  alias Realtime.Database

  setup ctx do
    if ctx[:pure] do
      :ok
    else
      tenant = TestTenantDb.checkout_tenant(run_migrations: true)
      {:ok, conn} = Database.connect(tenant, "realtime_rls", :stop)
      %{conn: conn}
    end
  end

  # Runs `sql` against fresh tables in a transaction that is rolled back, and returns what
  # PolicyClaims reads for public.claims_t.
  defp reads(conn, sql) do
    {:error, result} =
      Postgrex.transaction(conn, fn tx ->
        for statement <-
              [
                "create table public.claims_t (id int primary key, grp text, owner text)",
                "create table public.claims_u (id int primary key, grp text, owner text)",
                "alter table public.claims_t enable row level security",
                PolicyEvalPolicies.auth_jwt_statement()
              ] ++ List.wrap(sql),
            do: Postgrex.query!(tx, statement, [])

        %{rows: [[relid]]} = Postgrex.query!(tx, "select 'public.claims_t'::regclass::oid::int8", [])
        Postgrex.rollback(tx, Map.fetch!(PolicyClaims.read(tx, [relid]), relid))
      end)

    result
  end

  @claim "(current_setting('request.jwt.claims', true)::jsonb"

  test "a claim read by key", %{conn: conn} do
    assert reads(conn, "create policy p on public.claims_t using (grp = #{@claim} ->> 'grp'))") ==
             {:keys, ["grp"], false}
  end

  test "the nullif form and request.jwt.claim.k read their key", %{conn: conn} do
    assert reads(conn, [
             "create policy p on public.claims_t using (grp = (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'org'))",
             "create policy q on public.claims_t using (owner = current_setting('request.jwt.claim.sub', true))"
           ]) == {:keys, ["org", "sub"], true}
  end

  test "setting names ignore case, as in Postgres, and claim names don't", %{conn: conn} do
    assert reads(
             conn,
             "create policy p on public.claims_t using (owner = current_setting('request.jwt.claim.SUB', true))"
           ) ==
             {:keys, ["sub"], true}

    assert reads(conn, "create policy p on public.claims_t using (grp = #{@claim} ->> 'Org'))") ==
             {:keys, ["Org"], false}
  end

  test "auth.jwt() by key reads the top-level key, whole reads everything", %{conn: conn} do
    assert reads(conn, "create policy p on public.claims_t using (grp = auth.jwt() -> 'app_metadata' ->> 'org')") ==
             {:keys, ["app_metadata"], false}

    assert reads(conn, "create policy p on public.claims_t using (auth.jwt() @> '{\"a\": 1}')") == :all
  end

  test "policies of every command count", %{conn: conn} do
    assert reads(conn, [
             "create policy p on public.claims_t for select using (grp = #{@claim} ->> 'grp'))",
             "create policy q on public.claims_t for update using (owner = #{@claim} ->> 'sub'))"
           ]) == {:keys, ["grp", "sub"], false}
  end

  test "an unknown function, a changed auth function or a computed setting name read everything", %{conn: conn} do
    for sql <- [
          [
            "create function public.claims_f() returns text language sql stable as $$ select 'x' $$",
            "create policy p on public.claims_t using (grp = public.claims_f())"
          ],
          [
            "create or replace function auth.uid() returns uuid language sql stable as $$ select (current_setting('request.jwt.claims', true)::jsonb ->> 'grp')::uuid $$",
            "create policy p on public.claims_t using (owner = auth.uid()::text)"
          ],
          "create policy p on public.claims_t using (grp = current_setting('request.jwt.' || 'claims', true))",
          "create policy p on public.claims_t using (grp = lower(current_setting('request.jwt.claims', true))::jsonb ->> 'grp')"
        ],
        do: assert(reads(conn, sql) == :all)
  end

  test "a table read under RLS adds its policies' claims, one without RLS adds none", %{conn: conn} do
    exists =
      "create policy p on public.claims_t using (exists (select 1 from public.claims_u u where u.grp = claims_t.grp))"

    assert reads(conn, exists) == {:keys, [], false}

    assert reads(conn, [
             "alter table public.claims_u enable row level security",
             "create policy own on public.claims_u using (owner = #{@claim} ->> 'sub'))",
             exists
           ]) == {:keys, ["sub"], false}
  end

  test "a view or a cycle reads everything", %{conn: conn} do
    for sql <- [
          [
            "create view public.claims_v as select * from public.claims_u",
            "create policy p on public.claims_t using (exists (select 1 from public.claims_v v where v.grp = claims_t.grp))"
          ],
          [
            "alter table public.claims_u enable row level security",
            "create policy p on public.claims_t using (exists (select 1 from public.claims_u u where u.grp = claims_t.grp))",
            "create policy q on public.claims_u using (exists (select 1 from public.claims_t t where t.grp = claims_u.grp))"
          ]
        ],
        do: assert(reads(conn, sql) == :all)
  end

  test "claim settings are only needed by policies that read them", %{conn: conn} do
    for {sql, expected} <- [
          {"create policy p on public.claims_t using (owner = auth.uid()::text)", {:keys, ["sub"], true}},
          {"create policy p on public.claims_t using (auth.role() = 'authenticated')", {:keys, ["role"], true}},
          {"create policy p on public.claims_t using (owner = current_setting('request.jwt.claim.role', true))",
           {:keys, ["role"], true}},
          {"create policy p on public.claims_t using (owner = #{@claim} ->> 'sub'))", {:keys, ["sub"], false}},
          {"create policy p on public.claims_t using (owner = auth.email())", {:keys, ["email"], false}},
          {[
             "alter table public.claims_u enable row level security",
             "create policy own on public.claims_u using (owner = auth.uid()::text)",
             "create policy p on public.claims_t using (exists (select 1 from public.claims_u u where u.grp = claims_t.grp))"
           ], {:keys, ["sub"], true}}
        ],
        do: assert(reads(conn, sql) == expected)
  end

  @tag pure: true
  test "claim_settings? and check_sub" do
    assert PolicyClaims.claim_settings?({:keys, ["sub"], true})
    refute PolicyClaims.claim_settings?({:keys, ["sub"], false})
    assert PolicyClaims.claim_settings?(:all)

    member = %{claims: %{"role" => "authenticated", "sub" => "a"}}
    assert PolicyClaims.check_sub({:projected, "authenticated", %{"sub" => "a"}}, member) == "a"
    assert PolicyClaims.check_sub({:projected, "authenticated", %{"role" => "authenticated"}}, member) == ""
    assert PolicyClaims.check_sub({:claims, "{}"}, member) == "a"
    assert PolicyClaims.check_sub({:claims, "{}"}, %{claims: %{"sub" => 1}}) == ""
  end

  test "RLS without policies reads nothing", %{conn: conn} do
    assert reads(conn, []) == {:keys, [], false}
  end

  @tag pure: true
  test "group_key projects the claims read, or falls back to the whole claims" do
    sub = fn claims -> %{claims: claims, claims_json: Jason.encode!(claims), role: claims["role"]} end
    a = sub.(%{"role" => "authenticated", "sub" => "a", "grp" => 1})
    b = sub.(%{"role" => "authenticated", "sub" => "b", "grp" => 1})
    c = sub.(%{"role" => "anon", "sub" => "c", "grp" => 1})

    assert PolicyClaims.group_key(a, {:keys, ["grp"], false}) == PolicyClaims.group_key(b, {:keys, ["grp"], false})
    assert PolicyClaims.group_key(a, {:keys, ["grp"], false}) != PolicyClaims.group_key(c, {:keys, ["grp"], false})
    assert PolicyClaims.group_key(a, {:keys, ["sub"], false}) != PolicyClaims.group_key(b, {:keys, ["sub"], false})
    assert PolicyClaims.group_key(a, :all) != PolicyClaims.group_key(b, :all)
  end
end
