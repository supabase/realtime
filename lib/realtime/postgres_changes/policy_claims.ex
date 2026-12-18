defmodule Realtime.PostgresChanges.PolicyClaims do
  @moduledoc """
  Works out which JWT claims a relation's RLS policies read, so subscribers with the same role and
  values for those claims share one RLS check. A wrong answer leaks rows between users, so anything
  not understood is `:all` (compare whole claims).
  """

  use Realtime.Logs

  import Postgrex, only: [query: 4]

  alias PolicyEval.Catalog
  alias Realtime.Tenants.PolicyEvalProfile

  @type reads :: :all | {:keys, [String.t()], boolean()}

  # A policy reading its own table recurses infinitely when run, so that dependency is left out.
  @sql """
  WITH RECURSIVE reach(relid) AS (
    SELECT r FROM unnest($1::oid[]) r
    UNION
    SELECT d.refobjid
    FROM reach
    JOIN pg_catalog.pg_class c ON c.oid = reach.relid AND c.relrowsecurity
    JOIN pg_catalog.pg_policy p ON p.polrelid = c.oid
    JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_policy'::regclass AND d.objid = p.oid
     AND d.refclassid = 'pg_catalog.pg_class'::regclass AND d.refobjid <> c.oid
  )
  SELECT c.oid::int8, c.relkind::text, c.relrowsecurity, p.oid IS NOT NULL,
         pg_catalog.pg_get_expr(p.polqual, p.polrelid), pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid),
         coalesce((
           SELECT json_agg(json_build_object(
                    'class', d.refclassid::regclass::text, 'oid', d.refobjid::int8,
                    'schema', n.nspname, 'name', f.proname, 'nargs', f.pronargs, 'language', l.lanname,
                    'volatility', f.provolatile::text, 'security_definer', f.prosecdef,
                    'config', f.proconfig, 'return_type', f.prorettype::regtype::text, 'source', f.prosrc))
           FROM pg_catalog.pg_depend d
           LEFT JOIN pg_catalog.pg_proc f ON d.refclassid = 'pg_catalog.pg_proc'::regclass AND f.oid = d.refobjid
           LEFT JOIN pg_catalog.pg_namespace n ON n.oid = f.pronamespace
           LEFT JOIN pg_catalog.pg_language l ON l.oid = f.prolang
           WHERE d.classid = 'pg_catalog.pg_policy'::regclass AND d.objid = p.oid
             AND NOT (d.refclassid = 'pg_catalog.pg_class'::regclass AND d.refobjid = p.polrelid)
         ), '[]')
  FROM reach
  JOIN pg_catalog.pg_class c ON c.oid = reach.relid
  LEFT JOIN pg_catalog.pg_policy p ON p.polrelid = c.oid AND c.relrowsecurity
  ORDER BY c.oid, p.oid
  """

  @doc "Returns the claims each relation's policies can read. Fails closed: `:all` on any error."
  @spec read(DBConnection.conn(), [non_neg_integer()]) :: %{non_neg_integer() => reads()}
  def read(_conn, []), do: %{}

  def read(conn, relids) do
    case query(conn, @sql, [relids], cache_statement: "realtime_authorize_policy_reads") do
      {:ok, %Postgrex.Result{rows: rows}} -> analyze(relids, rows)
      {:error, error} -> all(relids, inspect(error))
    end
  rescue
    error -> all(relids, Exception.message(error))
  end

  defp all(relids, reason) do
    log_warning("RlsClaimKeysFailed", "subscribers are grouped by their whole claims: #{reason}")
    Map.new(relids, &{&1, :all})
  end

  defp analyze(relids, rows) do
    rels =
      rows
      |> Enum.group_by(&hd/1)
      |> Map.new(fn {relid, [[_, kind, rls?, _, _, _, _] | _] = policies} ->
        policies = for [_, _, _, true, qual, check, deps] <- policies, do: %{exprs: [qual, check], deps: deps}
        {relid, %{kind: kind, rls?: rls?, policies: policies}}
      end)

    known = PolicyEvalProfile.profile().functions

    Map.new(relids, fn relid ->
      case relation_keys(relid, rels, known, []) do
        {:ok, keys} ->
          {settings, keys} = keys |> MapSet.to_list() |> Enum.split_with(&(&1 == :settings))
          {relid, {:keys, Enum.sort(keys), settings != []}}

        :all ->
          {relid, :all}
      end
    end)
  end

  # A view runs as its owner, or reads through objects this doesn't follow.
  defp relation_keys(relid, rels, known, path) do
    case if(relid in path, do: :cycle, else: Map.get(rels, relid)) do
      :cycle -> :all
      %{kind: kind} when kind not in ["r", "p"] -> :all
      %{rls?: false} -> {:ok, MapSet.new()}
      %{policies: policies} -> all_keys(policies, &policy_keys(&1, rels, known, [relid | path]))
      nil -> :all
    end
  end

  defp policy_keys(%{exprs: exprs, deps: deps}, rels, known, path) do
    with {:ok, tables, from_functions} <- dependencies(deps, known),
         {:ok, from_text} <- all_keys(for(expr <- exprs, expr != nil, do: expr), &expr_keys/1),
         {:ok, from_tables} <- all_keys(tables, &relation_keys(&1, rels, known, path)) do
      {:ok, from_functions |> MapSet.union(from_text) |> MapSet.union(from_tables)}
    end
  end

  defp all_keys(items, fun) do
    Enum.reduce_while(items, {:ok, MapSet.new()}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, keys} -> {:cont, {:ok, MapSet.union(acc, keys)}}
        :all -> {:halt, :all}
      end
    end)
  end

  defp dependencies(deps, known) do
    Enum.reduce_while(deps, {:ok, [], MapSet.new()}, fn
      %{"class" => "pg_class", "oid" => oid}, {:ok, tables, keys} ->
        {:cont, {:ok, Enum.uniq([oid | tables]), keys}}

      %{"class" => "pg_proc"} = function, {:ok, tables, keys} ->
        case function_keys(function, known) do
          {:ok, more} -> {:cont, {:ok, tables, MapSet.union(keys, more)}}
          :all -> {:halt, :all}
        end

      _other, _acc ->
        {:halt, :all}
    end)
  end

  # auth.jwt() reads every claim, so it only counts in the forms expr_keys/1 recognises.
  @auth_keys %{"uid" => ["sub", :settings], "role" => ["role", :settings], "email" => ["email"], "jwt" => []}

  defp function_keys(%{"schema" => "auth", "name" => name, "nargs" => 0} = f, known)
       when is_map_key(@auth_keys, name) do
    definition =
      Map.new(
        ~w(schema name language volatility security_definer config return_type source)a,
        &{&1, f[Atom.to_string(&1)]}
      )

    case Catalog.inline(definition, known) do
      {:ok, _} -> {:ok, MapSet.new(Map.fetch!(@auth_keys, name))}
      :error -> :all
    end
  end

  defp function_keys(_function, _known), do: :all

  # As pg_get_expr prints them; the auth schema prefix depends on search_path, GUC names ignore case.
  @setting ~S"current_setting\('request\.jwt\.claims'::text(?:, (?:true|false))?\)"
  @claims_read Regex.compile!(
                 ~S|(?<![\w$"])\((?:NULLIF\(| <>
                   @setting <> ~S", ''::text\)|" <> @setting <> ~S")\)::jsonb? (?:->>|->) '((?:[^']|'')*)'::text",
                 "i"
               )
  @claim_setting ~r/(?<![\w$".])current_setting\('request\.jwt\.claim\.((?:[^']|'')+)'::text(?:, (?:true|false))?\)/i
  @jwt_read ~r/(?<![\w$".])(?:auth\.)?jwt\(\) (?:->>|->) '((?:[^']|'')*)'::text/

  # None of these reads a setting, runs SQL or reads a table. Type names are here because
  # pg_get_expr prints typmods as calls (`numeric(10,2)`).
  @builtins MapSet.new(~w(
              coalesce nullif greatest least lower upper btrim ltrim rtrim trim length char_length
              split_part starts_with concat concat_ws substr substring replace left right strpos position
              now abs array_length cardinality array_position array_positions array row extract
              jsonb_array_elements jsonb_array_elements_text json_array_elements json_array_elements_text
              count max min sum avg bool_and bool_or every array_agg
              varying numeric decimal character char varchar bpchar timestamp time interval bit
              uid role email auth.uid auth.role auth.email current_setting
            ))

  defp expr_keys(expr) do
    {rest, keys} =
      Enum.reduce([{@claims_read, false}, {@claim_setting, true}, {@jwt_read, false}], {expr, []}, fn {regex, any_case?},
                                                                                                      {text, keys} ->
        found = for [_, key] <- Regex.scan(regex, text), do: String.replace(key, "''", "'")
        found = if any_case?, do: Enum.map(found, &String.downcase/1), else: found
        {Regex.replace(regex, text, " ? "), found ++ keys}
      end)

    settings = for [_, key] <- Regex.scan(@claim_setting, expr), String.downcase(key) in ["sub", "role"], do: :settings
    keys = settings ++ keys

    cond do
      rest =~ ~r/request\.jwt\.claim/i -> :all
      rest =~ ~r/jwt\(/i -> :all
      rest =~ ~r/current_setting\((?!'(?:[^']|'')*'::text[,)])/i -> :all
      not calls_only_builtins?(rest) -> :all
      true -> {:ok, MapSet.new(keys)}
    end
  end

  # Splitting on quotes puts code at even positions; inputs that would misplace a literal
  # (odd quote count, E'' literals, quoted identifiers) fall back rather than guess.
  defp calls_only_builtins?(text) do
    parts = String.split(text, "'")
    code = parts |> Enum.take_every(2)

    rem(length(parts), 2) == 1 and
      Enum.all?(code, fn part ->
        rem(part |> String.graphemes() |> Enum.count(&(&1 == "\"")), 2) == 0 and
          not (part =~ ~r/(?<![\w$])[Ee]\z/) and
          not (part =~ ~r/"\(/) and
          ~r/((?:[A-Za-z_][\w$]*\.)?[A-Za-z_][\w$]*)\(/
          |> Regex.scan(part, capture: :all_but_first)
          |> Enum.all?(fn [name] ->
            MapSet.member?(@builtins, name |> String.downcase() |> String.replace_prefix("pg_catalog.", ""))
          end)
      end)
  end

  @doc "The key subscribers are grouped by for RLS checks: role and read claims, or the whole claims."
  @spec group_key(map(), reads() | nil) :: term()
  def group_key(%{claims: claims, role: role}, {:keys, keys, _settings?}) when is_map(claims),
    do: {:projected, role, Map.take(claims, ["role" | keys])}

  def group_key(%{claims_json: claims_json}, _reads), do: {:claims, claims_json}

  @doc "The claims JSON a group's check runs under."
  @spec check_claims(term()) :: String.t()
  def check_claims({:projected, _role, claims}), do: Jason.encode!(claims)
  def check_claims({:claims, claims_json}), do: claims_json

  @doc "Whether checks set `request.jwt.claim.sub`/`.role`; skipped only when no policy reads them."
  @spec claim_settings?(reads() | nil) :: boolean()
  def claim_settings?({:keys, _keys, settings?}), do: settings?
  def claim_settings?(_reads), do: true

  @doc "The `request.jwt.claim.sub` a group's check sets; `\"\"` makes auth.uid() fall back to the claims."
  @spec check_sub(term(), map()) :: String.t()
  def check_sub({:projected, _role, claims}, _member), do: sub(claims)
  def check_sub({:claims, _claims_json}, %{claims: claims}), do: sub(claims)

  defp sub(%{"sub" => sub}) when is_binary(sub), do: sub
  defp sub(_claims), do: ""
end
