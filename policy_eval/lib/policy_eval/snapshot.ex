defmodule PolicyEval.Policy do
  @moduledoc """
  A row-level security policy with its expressions parsed and resolved.

  `using` and `with_check` are `{ir, type}` as `PolicyEval.Resolver` returns them, or `nil` when the
  policy has no such expression. `cmd` is the `pg_policy.polcmd` letter: `"r"` (SELECT), `"a"`
  (INSERT), `"w"` (UPDATE), `"d"` (DELETE) or `"*"` (ALL), and `roles` the names it applies to,
  with `"public"` for everyone.
  """

  @type expression :: {PolicyEval.IR.t(), PolicyEval.Resolver.type()}

  @type t :: %__MODULE__{
          name: String.t(),
          cmd: String.t(),
          permissive: boolean(),
          roles: [String.t()],
          using: expression | nil,
          with_check: expression | nil
        }

  defstruct [:name, :cmd, :permissive, :roles, :using, :with_check]
end

defmodule PolicyEval.Snapshot do
  @moduledoc """
  Everything `PolicyEval.PolicySet.decide/3` needs to know about the table, as plain data:
  the profile, whether RLS is on, who may bypass it or lacks the grants, and the policies.

  `new/2` takes the data as the caller reads it from the catalog, and the profile
  (`PolicyEval.Profile`):

    * `rls_enabled` and `rls_forced`: `relrowsecurity` and `relforcerowsecurity` of the table
    * `roles`: for the roles of the profile, a map with `bypass_rls` and the table privileges
      `select` and `insert` (`has_table_privilege`). `bypass_rls` is `rolsuper or rolbypassrls`:
      Postgres treats a superuser as having `BYPASSRLS`. A role that bypasses RLS and has the
      privilege is allowed without any policy, see `PolicyEval.PolicySet`
    * `policies`: maps with `name`, `cmd`, `permissive`, `roles`, `qual` and `with_check`, where
      the last two are the text of `pg_get_expr` (or `nil`). The expressions must have been
      printed with `search_path = ''`, so every name is qualified
    * `functions`: maps with `schema`, `name`, `language`, `volatility`, `security_definer`,
      `config`, `return_type` and `source` for the zero-argument functions in the platform
      schemas of the profile (see `PolicyEval.Catalog`). Optional, `[]` by default. Two
      definitions with the same name, for instance overloads, make calls to it unsupported
    * `unmodelled_setup`: a list of atoms. Optional, `[]` by default. Facts about the table or the
      session that the caller found and this library doesn't model, see "Limits that the caller
      must cover" in the README. Any entry makes every decision fall back

  Every expression is parsed and resolved once, here, so deciding is only evaluation.
  """

  alias PolicyEval.IR
  alias PolicyEval.Parser
  alias PolicyEval.Policy
  alias PolicyEval.Profile
  alias PolicyEval.Resolver

  @type role_info :: %{bypass_rls: boolean(), select: boolean(), insert: boolean()}

  @type t :: %__MODULE__{
          profile: Profile.t(),
          rls_enabled: boolean(),
          rls_forced: boolean(),
          roles: %{optional(String.t()) => role_info},
          policies: [Policy.t()],
          unmodelled_setup: [atom()]
        }

  defstruct [:profile, :rls_enabled, :rls_forced, :roles, :policies, unmodelled_setup: []]

  @doc "Builds a snapshot for `profile`, parsing and resolving the policy expressions."
  @spec new(map(), Profile.t()) :: t
  def new(
        %{rls_enabled: rls_enabled, rls_forced: rls_forced, roles: roles, policies: policies} = attrs,
        %Profile{} = profile
      ) do
    functions = Map.get(attrs, :functions, [])

    %__MODULE__{
      profile: profile,
      rls_enabled: rls_enabled,
      rls_forced: rls_forced,
      roles: roles,
      unmodelled_setup: Map.get(attrs, :unmodelled_setup, []),
      policies:
        Enum.map(policies, fn policy ->
          %Policy{
            name: policy.name,
            cmd: policy.cmd,
            permissive: policy.permissive,
            roles: policy.roles,
            using: expression(policy.qual, functions, profile),
            with_check: expression(policy.with_check, functions, profile)
          }
        end)
    }
  end

  @doc """
  The parts of the policies that aren't modelled: for each policy with an unsupported node in its
  `using` or `with_check`, its `cmd`, whether it is `permissive` and the reasons
  (`PolicyEval.IR.unsupported_reasons/1`). Policies without any are left out. There is no policy
  name in it, so like the reasons it can be logged.
  """
  @spec unsupported(t) :: [%{cmd: String.t(), permissive: boolean(), reasons: [term()]}]
  def unsupported(%__MODULE__{policies: policies}) do
    for policy <- policies, reasons = reasons(policy), reasons != [] do
      %{cmd: policy.cmd, permissive: policy.permissive, reasons: reasons}
    end
  end

  defp reasons(%Policy{using: using, with_check: with_check}) do
    for {ir, _type} <- [using, with_check], reason <- IR.unsupported_reasons(ir), uniq: true, do: reason
  end

  defp expression(nil, _functions, _profile), do: nil
  defp expression(text, functions, profile), do: text |> Parser.parse() |> Resolver.resolve(functions, profile)
end
