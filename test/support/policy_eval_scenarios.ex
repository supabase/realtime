defmodule PolicyEvalScenarios do
  @moduledoc """
  Scenarios on `realtime.messages`, which `Realtime.Tenants.PolicyEvalDifferentialTest` runs through
  `realtime.authorize`.

  A scenario is a set of policies, an environment (the settings that Realtime sets on a join, and
  the row), and the extensions it asks for. Each extension is asked for as a read and as a write,
  with the key `{operation, extension}`.

  The policy_eval tests translate these scenarios to their own example, the table `app.docs`
  (`policy_eval/test/support/example_scenarios.ex`), with more scenarios about the internals of the
  library. The two sets do not have to stay equal.
  """

  @own "c0ffee00-1111-4222-8333-444455556666"
  @other "deadbeef-0000-4000-8000-000000000001"

  # What realtime.authorize is called with by Authorization.authorize/5, for reads and writes
  @extensions ["broadcast", "presence"]

  @headers ~s({"x-client-info":"supabase-js/2.0"})

  # How the bodies of auth.uid()/auth.role()/auth.email() are called in test names
  @flavor_labels %{legacy: "legacy", supabase_auth: "supabase/auth"}

  @doc "How a body of `auth.uid()`, `auth.role()` and `auth.email()` is called in test names."
  @spec flavor_label(:legacy | :supabase_auth) :: String.t()
  def flavor_label(flavor), do: Map.fetch!(@flavor_labels, flavor)

  ## The environment of a case: what Realtime sets on a join, and the row

  @doc """
  The environment of a case. `sub`, `topic` and `extension` are as in a join, and nil is NULL.
  `claims` is the JSON text, built from the role and the sub unless given (as text, or as a map to
  encode). `extra_claims` are added to the built claims. The row has the topic and the extension,
  unless `row_topic` is given.
  """
  @spec env(keyword()) :: map()
  def env(opts) do
    role = Keyword.get(opts, :role, "authenticated")
    topic = Keyword.get(opts, :topic, "room:1")
    sub = Keyword.get(opts, :sub, @own)

    claims =
      case Keyword.fetch(opts, :claims) do
        {:ok, claims} when is_map(claims) ->
          JSON.encode!(claims)

        {:ok, claims} ->
          claims

        :error ->
          %{"role" => role}
          |> then(&if sub, do: Map.put(&1, "sub", sub), else: &1)
          |> Map.merge(Keyword.get(opts, :extra_claims, %{}))
          |> JSON.encode!()
      end

    %{
      role: role,
      topic: topic,
      row_topic: Keyword.get(opts, :row_topic, topic),
      extension: Keyword.get(opts, :extension, "broadcast"),
      sub: sub,
      claim_role: Keyword.get(opts, :claim_role, role),
      claims: claims,
      headers: Keyword.get(opts, :headers, @headers)
    }
  end

  @doc "The `PolicyEval.Env` of an environment, for one extension."
  @spec policy_eval_env(map(), String.t()) :: PolicyEval.Env.t()
  def policy_eval_env(env, extension) do
    PolicyEval.Env.new(
      %{
        "role" => env.role,
        "realtime.topic" => env.topic,
        "request.jwt.claims" => env.claims,
        "request.jwt.claim.sub" => env.sub,
        "request.jwt.claim.role" => env.claim_role,
        "request.headers" => env.headers
      },
      %{"topic" => text(env.row_topic), "extension" => text(extension)}
    )
  end

  defp text(nil), do: nil
  defp text(value), do: {:text, value}

  ## Scenarios

  # name, group and the options of a scenario:
  #   policies:   CREATE POLICY statements, run after the ones that are on the table are dropped
  #   setup:      statements run before them
  #   env:        see env/1
  #   functions:  :legacy | :supabase_auth, the bodies of auth.uid(), auth.role() and auth.email()
  #   extensions: what is asked for, both as read and write extensions
  defp scenario(group, name, policies, env_opts, opts \\ []) do
    env = env(env_opts)
    functions = Keyword.get(opts, :functions, :legacy)
    extensions = Keyword.get(opts, :extensions, @extensions)

    %{
      group: group,
      name: name,
      setup: functions_setup(functions) ++ Keyword.get(opts, :setup, []),
      policies: policies,
      questions:
        for(
          operation <- [:read, :write],
          extension <- extensions,
          do: {{operation, extension}, operation, policy_eval_env(env, extension)}
        ),
      detail: "functions: #{flavor_label(functions)}",
      env: env,
      extensions: extensions
    }
  end

  # The legacy bodies of auth.uid(), auth.role() and auth.email() are the ones of the supabase/postgres image,
  # supabase/auth's are what production projects run
  defp functions_setup(:legacy), do: [PolicyEvalPolicies.auth_jwt_statement()]

  defp functions_setup(:supabase_auth),
    do: [PolicyEvalPolicies.auth_jwt_statement(), PolicyEvalPolicies.supabase_auth_functions_statement()]

  defp policy_sql(name, definition), do: ~s(CREATE POLICY "#{name}" ON realtime.messages #{definition})

  @doc "User channels. The topics are for a user whose sub is the own uuid, and the subs are spellings of it."
  @spec user_channel_grid(:plain | :initplan, :legacy | :supabase_auth) :: [map()]
  def user_channel_grid(form, flavor) do
    policies = PolicyEvalPolicies.user_channel_policies(form)

    topics = [
      {"own uid", "user:#{@own}"},
      {"other uid", "user:#{@other}"},
      {"own uid in upper case", "user:#{String.upcase(@own)}"},
      {"lobby", "public:lobby"},
      {"lobby in upper case", "PUBLIC:LOBBY"},
      {"lobby inside another topic", "xpublic:lobbyy"},
      {"non-ASCII", "public:lobby:é"},
      {"non-ASCII, matches nothing", "café"},
      {"empty", ""},
      {"user: and nothing", "user:"},
      {"room", "room:1"}
    ]

    subs = [
      {"canonical", @own},
      {"upper case", String.upcase(@own)},
      {"braced", "{#{@own}}"},
      {"unhyphenated", String.replace(@own, "-", "")},
      {"empty", ""},
      {"missing", nil},
      {"not a uuid", "user_2abc"},
      {"another uuid", @other}
    ]

    full =
      for {topic_label, topic} <- topics, {sub_label, sub} <- subs do
        {"authenticated", topic_label, topic, sub_label, sub, []}
      end

    # No policy is for these, so only a few combinations
    other_roles =
      for role <- ["anon", "service_role"],
          {topic_label, topic} <- [{"own uid", "user:#{@own}"}, {"lobby", "public:lobby"}, {"empty", ""}],
          {sub_label, sub} <- [{"canonical", @own}, {"missing", nil}, {"not a uuid", "user_2abc"}] do
        {role, topic_label, topic, sub_label, sub, []}
      end

    # Claims that jsonb doesn't take as they are. supabase/auth's auth.uid() reads them when the sub is empty
    claim_variants = [
      {"NUL in a claim", [extra_claims: %{"note" => "a" <> <<0>> <> "b"}]},
      {"nested and numeric claims", [extra_claims: %{"n" => 1.5, "m" => %{"a" => [1, nil]}, "t" => true}]},
      {"duplicate sub in the claims", [claims: ~s({"role":"authenticated","sub":"#{@other}","sub":"#{@own}"})]}
    ]

    claims =
      for {claims_label, claim_opts} <- claim_variants,
          {topic_label, topic} <- [{"own uid", "user:#{@own}"}, {"lobby", "public:lobby"}],
          {sub_label, sub} <- [{"canonical", @own}, {"missing", nil}, {"empty", ""}] do
        {"authenticated", topic_label, topic, "#{sub_label}, #{claims_label}", sub, claim_opts}
      end

    for {role, topic_label, topic, sub_label, sub, claim_opts} <- full ++ other_roles ++ claims do
      scenario(
        "user channels #{form}, #{flavor_label(flavor)}",
        "user channels #{form} (#{flavor_label(flavor)}) #{role}, topic: #{topic_label}, sub: #{sub_label}",
        policies,
        Keyword.merge([role: role, topic: topic, sub: sub], claim_opts),
        functions: flavor
      )
    end
  end

  @doc "The policies of `Generators.policy_query/2`, see `PolicyEvalPolicies.generator_statements/2`."
  @spec generator_scenarios() :: [map()]
  def generator_scenarios do
    generators = fn names, params -> PolicyEvalPolicies.generator_statements(names, params) end

    # OR REPLACE: the database can have it already
    broken_setup = [
      "CREATE OR REPLACE FUNCTION public.test_log_error() RETURNS boolean AS $$ BEGIN RAISE EXCEPTION 'test error'; END $$ LANGUAGE plpgsql"
    ]

    topic_specific =
      for {label, names} <- [
            {"broadcast", [:authenticated_read_broadcast, :authenticated_write_broadcast]},
            {"presence", [:authenticated_read_presence, :authenticated_write_presence]},
            {"broadcast and presence",
             [:authenticated_read_broadcast_and_presence, :authenticated_write_broadcast_and_presence]},
            {"broadcast and presence, each",
             [
               :authenticated_read_broadcast,
               :authenticated_read_presence,
               :authenticated_write_broadcast,
               :authenticated_write_presence
             ]},
            {"write persistence", [:authenticated_write_persistence, :authenticated_write_broadcast]}
          ],
          role <- ["authenticated", "anon"],
          topic <- ["t1", "t2", "", "T1", "t1 "] do
        scenario("generators", "#{label}, #{role}, topic #{inspect(topic)}", generators.(names, %{topic: "t1"}),
          role: role,
          topic: topic
        )
      end

    for_sub =
      for sub <- [@own, @other, String.upcase(@own), "{#{@own}}", nil, "", "user_2abc"],
          topic <- ["t1", "t2"],
          flavor <- [:legacy, :supabase_auth] do
        scenario(
          "generators",
          "presence for sub, sub #{inspect(sub)}, topic #{topic} (#{flavor_label(flavor)})",
          generators.([:authenticated_read_presence_for_sub], %{topic: "t1", sub: @own}),
          [topic: topic, sub: sub],
          functions: flavor
        )
      end

    claim_policies =
      generators.(
        [:authenticated_read_broadcast_based_on_claim, :authenticated_read_presence_based_on_claim],
        %{topic: "t1"}
      )

    claims =
      for {label, json} <- [
            {"true", ~s({"broadcast_read":true,"presence_read":true})},
            {"false", ~s({"broadcast_read":false,"presence_read":false})},
            {"missing", ~s({"role":"authenticated"})},
            {"strings", ~s({"broadcast_read":"true","presence_read":"yes"})},
            {"string 0", ~s({"broadcast_read":"0","presence_read":"off"})},
            {"null", ~s({"broadcast_read":null,"presence_read":null})},
            {"mixed", ~s({"broadcast_read":true,"presence_read":false})},
            {"maybe", ~s({"broadcast_read":"maybe","presence_read":"maybe"})},
            {"one maybe", ~s({"broadcast_read":true,"presence_read":"maybe"})},
            {"numbers", ~s({"broadcast_read":1,"presence_read":0})},
            {"objects", ~s({"broadcast_read":{"a":1},"presence_read":[]})},
            {"duplicate keys",
             ~s({"broadcast_read":false,"broadcast_read":true,"presence_read":true,"presence_read":false})},
            {"array root", ~s(["broadcast_read"])},
            {"string root", ~s("broadcast_read")},
            {"empty object", "{}"},
            {"NUL escape", ~s({"broadcast_read":"\\u0000","presence_read":true})},
            {"NUL escape elsewhere", ~s({"x":"\\u0000","broadcast_read":true})},
            {"not json", "not json"},
            {"empty claims", ""}
          ],
          topic <- ["t1", "t2"] do
        scenario("generators", "claims #{label}, topic #{topic}", claim_policies, topic: topic, claims: json)
      end

    matching_sub =
      for sub <- [@own, @other, String.upcase(@own), "{#{@own}}", String.replace(@own, "-", ""), nil, "", "user_2abc"],
          flavor <- [:legacy, :supabase_auth] do
        scenario(
          "generators",
          "matching user sub, sub #{inspect(sub)} (#{flavor_label(flavor)})",
          generators.([:authenticated_read_matching_user_sub, :authenticated_write_matching_user_sub], %{sub: @own}),
          [sub: sub],
          functions: flavor
        )
      end

    matching_role =
      for role <- ["authenticated", "anon", "service_role"], flavor <- [:legacy, :supabase_auth] do
        scenario(
          "generators",
          "matching user role, #{role} (#{flavor_label(flavor)})",
          generators.([:read_matching_user_role, :write_matching_user_role], %{role: "authenticated"}),
          [role: role],
          functions: flavor
        )
      end

    everything =
      for role <- ["authenticated", "anon"], topic <- ["t1", ""] do
        scenario(
          "generators",
          "all topics, #{role}, topic #{inspect(topic)}",
          generators.([:authenticated_all_topic_read, :authenticated_all_topic_insert], %{}),
          role: role,
          topic: topic
        )
      end

    # A policy that raises. One of them next to a policy that is true: Postgres evaluates the
    # permissive ones in reverse name order (so the failing one first) but folds `x OR true`.
    broken =
      for {label, names} <- [
            {"alone", [:broken_read_presence, :broken_write_presence]},
            {"with a true policy",
             [
               :broken_read_presence,
               :broken_write_presence,
               :authenticated_all_topic_read,
               :authenticated_all_topic_insert
             ]}
          ] do
        scenario("generators", "broken policies #{label}", generators.(names, %{}), [], setup: broken_setup)
      end

    topic_specific ++ for_sub ++ claims ++ matching_sub ++ matching_role ++ everything ++ broken
  end

  @doc "How policies combine: permissive and restrictive, commands, roles, NULL, and what the library does not model."
  @spec combination_scenarios() :: [map()]
  def combination_scenarios do
    is_x = "realtime.topic() = 'x'"
    is_y = "realtime.topic() = 'y'"

    sets = [
      {"permissive policies are OR'd",
       [
         policy_sql("a", "FOR SELECT TO authenticated USING (#{is_x})"),
         policy_sql("b", "FOR SELECT TO authenticated USING (#{is_y})"),
         policy_sql("c", "FOR INSERT TO authenticated WITH CHECK (#{is_x})"),
         policy_sql("d", "FOR INSERT TO authenticated WITH CHECK (#{is_y})")
       ]},
      {"restrictive next to a permissive policy",
       [
         policy_sql("a", "FOR SELECT TO authenticated USING (true)"),
         policy_sql("r1", "AS RESTRICTIVE FOR SELECT TO authenticated USING (realtime.topic() <> 'x')"),
         policy_sql("r2", "AS RESTRICTIVE FOR SELECT TO authenticated USING (realtime.topic() <> 'y')"),
         policy_sql("c", "FOR INSERT TO authenticated WITH CHECK (true)"),
         policy_sql("r3", "AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK (realtime.topic() <> 'x')")
       ]},
      {"restrictive policies alone",
       [
         policy_sql("r1", "AS RESTRICTIVE FOR SELECT TO authenticated USING (true)"),
         policy_sql("r2", "AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK (true)")
       ]},
      {"no policy", []},
      {"NULL",
       [
         policy_sql("a", "FOR SELECT TO authenticated USING (realtime.topic() = NULL)"),
         policy_sql("b", "FOR INSERT TO authenticated WITH CHECK (realtime.topic() = NULL)")
       ]},
      {"NULL next to a true policy",
       [
         policy_sql("a", "FOR SELECT TO authenticated USING (realtime.topic() = NULL)"),
         policy_sql("b", "FOR SELECT TO authenticated USING (#{is_x})"),
         policy_sql("c", "FOR INSERT TO authenticated WITH CHECK (realtime.topic() = NULL)"),
         policy_sql("d", "FOR INSERT TO authenticated WITH CHECK (#{is_x})")
       ]},
      {"NULL in a restrictive policy",
       [
         policy_sql("a", "FOR SELECT TO authenticated USING (true)"),
         policy_sql("r", "AS RESTRICTIVE FOR SELECT TO authenticated USING (extension = NULL)"),
         policy_sql("c", "FOR INSERT TO authenticated WITH CHECK (true)"),
         policy_sql("s", "AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK (extension = NULL)")
       ]},
      {"FOR ALL with USING only", [policy_sql("a", "FOR ALL TO authenticated USING (#{is_x})")]},
      {"FOR ALL with USING and WITH CHECK",
       [policy_sql("a", "FOR ALL TO authenticated USING (#{is_x}) WITH CHECK (#{is_y})")]},
      {"FOR INSERT only", [policy_sql("a", "FOR INSERT TO authenticated WITH CHECK (#{is_x})")]},
      {"FOR SELECT only", [policy_sql("a", "FOR SELECT TO authenticated USING (#{is_x})")]},
      {"UPDATE and DELETE policies",
       [
         policy_sql("a", "FOR UPDATE TO authenticated USING (true) WITH CHECK (true)"),
         policy_sql("b", "FOR DELETE TO authenticated USING (true)")
       ]},
      {"a policy for anon", [policy_sql("a", "FOR ALL TO anon USING (true)")]},
      {"a policy for public", [policy_sql("a", "FOR ALL USING (#{is_x})")]},
      {"a policy for anon and authenticated", [policy_sql("a", "FOR ALL TO anon, authenticated USING (#{is_x})")]},
      {"a policy for service_role", [policy_sql("a", "FOR ALL TO service_role USING (true)")]},
      {"a restrictive policy for another role",
       [
         policy_sql("a", "FOR ALL TO authenticated, anon USING (true)"),
         policy_sql("r", "AS RESTRICTIVE FOR ALL TO anon USING (false)")
       ]},
      {"a mix of cmd for one name",
       [
         policy_sql("a", "FOR SELECT TO authenticated USING (true)"),
         policy_sql("b", "FOR ALL TO authenticated USING (false) WITH CHECK (true)")
       ]},
      {"the extension",
       [
         policy_sql("a", "FOR ALL TO authenticated USING (extension = 'broadcast')"),
         policy_sql("b", "FOR ALL TO authenticated USING (extension = 'presence' AND #{is_x})")
       ]},
      {"unsupported next to a decisive policy",
       [
         policy_sql("a", "FOR ALL TO authenticated USING (lower(realtime.topic()) = 'x')"),
         policy_sql("b", "FOR ALL TO authenticated USING (#{is_x})")
       ]},
      {"unsupported alone", [policy_sql("a", "FOR ALL TO authenticated USING (lower(realtime.topic()) = 'x')")]},
      {"a failing restrictive policy next to an unsupported one",
       [
         policy_sql("a", "FOR ALL TO authenticated USING (lower(realtime.topic()) = 'x')"),
         policy_sql("r", "AS RESTRICTIVE FOR ALL TO authenticated USING (#{is_y})")
       ]},
      {"unsupported restrictive policy",
       [
         policy_sql("a", "FOR ALL TO authenticated USING (#{is_x})"),
         policy_sql("r", "AS RESTRICTIVE FOR ALL TO authenticated USING (lower(realtime.topic()) = 'x')")
       ]},
      {"a boolean test the parser doesn't read",
       [policy_sql("a", "FOR ALL TO authenticated USING ((realtime.topic() = 'x') IS NOT FALSE)")]},
      # The probe row has the defaults of the other columns, which aren't modelled
      {"another column", [policy_sql("a", "FOR ALL TO authenticated USING (private = false)")]},
      {"another column or the topic",
       [policy_sql("a", "FOR ALL TO authenticated USING (event IS NULL OR realtime.topic() = 'x')")]},
      {"another column and the topic",
       [policy_sql("a", "FOR ALL TO authenticated USING (event IS NOT NULL AND realtime.topic() = 'x')")]},
      # The loader reads only the functions the profile knows, so auth.team() is not in the snapshot
      {"a function the snapshot doesn't have",
       [policy_sql("a", "FOR ALL TO authenticated USING (auth.team() IS NULL)")],
       ["CREATE FUNCTION auth.team() RETURNS text LANGUAGE sql STABLE AS $$ select null::text $$"]}
    ]

    for set <- sets, role <- ["authenticated", "anon"], topic <- ["x", "y", "z", ""] do
      {label, policies, setup} = with {label, policies} <- set, do: {label, policies, []}

      scenario("combination", "#{label}, #{role}, topic #{inspect(topic)}", policies, [role: role, topic: topic],
        setup: setup
      )
    end
  end

  @doc """
  The `realtime.messages` policies of the e2e fixtures (test/e2e/src/fixtures.ts), with their
  expressions and commands as they are there. They have to be decided by the library, not fall back.
  """
  @spec e2e_fixture_scenarios() :: [map()]
  def e2e_fixture_scenarios do
    policies = [
      policy_sql("receive on topic", "FOR SELECT TO authenticated USING (realtime.topic() like 'topic:%')"),
      policy_sql("broadcast on topic", "FOR INSERT TO authenticated WITH CHECK (realtime.topic() like 'topic:%')"),
      policy_sql("receive on read-only", "FOR SELECT TO authenticated USING (realtime.topic() like 'read-only:%')"),
      policy_sql("receive on no-persist", "FOR SELECT TO authenticated USING (realtime.topic() like 'no-persist:%')"),
      policy_sql(
        "broadcast on no-persist",
        "FOR INSERT TO authenticated WITH CHECK (realtime.topic() like 'no-persist:%' and realtime.messages.extension = 'broadcast')"
      )
    ]

    # topic_1 is a near miss: the `:` in the patterns is a literal
    for topic <- ["topic:1", "read-only:1", "no-persist:1", "other:1", "topic_1"] do
      scenario("e2e fixtures", "e2e fixture policies, topic #{inspect(topic)}", policies,
        role: "authenticated",
        topic: topic
      )
    end
  end

  @doc """
  `service_role` as the tenant database sets it up, with `BYPASSRLS` and its grants, and no setup
  that changes it. The policies would deny, fall back or raise for any other role, and some name
  `service_role` itself. Postgres applies none of them to a role that bypasses RLS, so every join
  is allowed, and the library has to decide that, not fall back.
  """
  @spec service_role_scenarios() :: [map()]
  def service_role_scenarios do
    sets = [
      {"no policy", []},
      {"a policy for other roles", [policy_sql("a", "FOR ALL TO authenticated USING (true) WITH CHECK (true)")]},
      {"a restrictive policy that denies service_role",
       [
         policy_sql("a", "FOR ALL TO service_role USING (true) WITH CHECK (true)"),
         policy_sql("r", "AS RESTRICTIVE FOR ALL TO service_role USING (false) WITH CHECK (false)")
       ]},
      {"a policy the library can't evaluate",
       [policy_sql("a", "FOR ALL USING (exists (select 1 from pg_class)) WITH CHECK (true)")]},
      {"a policy for a role the library doesn't model",
       [policy_sql("a", "FOR ALL TO postgres USING (true) WITH CHECK (true)")]},
      {"a policy that raises", [policy_sql("a", "FOR ALL USING (auth.uid() is null) WITH CHECK (true)")]}
    ]

    for {label, policies} <- sets, topic <- ["x", ""] do
      scenario("service_role", "#{label}, topic #{inspect(topic)}", policies,
        role: "service_role",
        topic: topic,
        sub: "user_2abc"
      )
    end
  end

  @doc """
  Notification channels: a user reads and broadcasts on the topics that start with
  `notify:<uid>:`, with `starts_with`, in the initplan form `(select auth.uid())`.

  The library has to decide the `:decided` subs, a uuid in any spelling or none, not fall back.
  The `:other` subs make `auth.uid()` raise, so the library can fall back there, but it must not
  give another answer than Postgres.
  """
  @spec notify_channel_scenarios(:decided | :other, :legacy | :supabase_auth) :: [map()]
  def notify_channel_scenarios(subs, flavor) when subs in [:decided, :other] do
    condition = """
    extension = 'broadcast'
    AND (select auth.uid()) IS NOT NULL
    AND starts_with((select realtime.topic()), 'notify:' || (select auth.uid())::text || ':')
    """

    policies = [
      policy_sql("users receive their notifications", "FOR SELECT TO authenticated USING (#{condition})"),
      policy_sql("users send their notifications", "FOR INSERT TO authenticated WITH CHECK (#{condition})")
    ]

    topics = [
      {"own prefix", "notify:#{@own}:inbox"},
      {"own prefix and nothing", "notify:#{@own}:"},
      {"own uid without the colon", "notify:#{@own}"},
      {"own uid in upper case", "notify:#{String.upcase(@own)}:inbox"},
      {"other uid", "notify:#{@other}:inbox"},
      {"prefix in upper case", "NOTIFY:#{@own}:inbox"},
      {"prefix inside another topic", "xnotify:#{@own}:inbox"},
      {"non-ASCII after the prefix", "notify:#{@own}:é"},
      {"notify: and nothing", "notify:"},
      {"empty", ""}
    ]

    for {role, topic_label, topic, sub_label, sub} <- notify_cases(subs, topics) do
      scenario(
        "notify channels, #{flavor_label(flavor)}",
        "notify channels (#{flavor_label(flavor)}) #{role}, topic: #{topic_label}, sub: #{sub_label}",
        policies,
        [role: role, topic: topic, sub: sub],
        functions: flavor
      )
    end
  end

  defp notify_cases(:decided, topics) do
    subs = [
      {"canonical", @own},
      {"upper case", String.upcase(@own)},
      {"braced", "{#{@own}}"},
      {"unhyphenated", String.replace(@own, "-", "")},
      {"missing", nil},
      {"another uuid", @other}
    ]

    authenticated = for {tl, t} <- topics, {sl, s} <- subs, do: {"authenticated", tl, t, sl, s}

    # No policy is for anon, so only a few combinations
    anon = for {tl, t} <- Enum.take(topics, 2), {sl, s} <- [{"canonical", @own}], do: {"anon", tl, t, sl, s}

    authenticated ++ anon
  end

  defp notify_cases(:other, topics) do
    for {tl, t} <- Enum.take(topics, 2),
        {sl, s} <- [{"empty", ""}, {"not a uuid", "user_2abc"}],
        do: {"authenticated", tl, t, sl, s}
  end

  @doc """
  Organization channels: a member reads and broadcasts on the topics that start with `<org_id>:`,
  where `org_id` is a text claim. No guard is in front of `starts_with`, so its own NULL decides
  when the claim is missing or JSON null. An empty claim gives the prefix `:`.

  The library has to decide all of them, not fall back.
  """
  @spec org_channel_scenarios() :: [map()]
  def org_channel_scenarios do
    prefix = "((select auth.jwt()) ->> 'org_id') || ':'"

    policies = [
      policy_sql("members receive on their organization", """
      FOR SELECT TO authenticated USING (starts_with((select realtime.topic()), #{prefix}))
      """),
      policy_sql("members send on their organization", """
      FOR INSERT TO authenticated
      WITH CHECK (starts_with(realtime.topic(), #{prefix}) AND extension = 'broadcast')
      """)
    ]

    topics = [
      {"own organization", "acme:lobby"},
      {"own organization and nothing", "acme:"},
      {"own organization without the colon", "acme"},
      {"organization in upper case", "ACME:lobby"},
      {"another organization", "other:lobby"},
      {"no organization", ":lobby"},
      {"empty", ""}
    ]

    claims = [
      {"acme", %{"org_id" => "acme"}},
      {"upper case", %{"org_id" => "ACME"}},
      {"with the colon", %{"org_id" => "acme:"}},
      {"a LIKE wildcard", %{"org_id" => "%"}},
      {"empty", %{"org_id" => ""}},
      {"JSON null", %{"org_id" => nil}},
      {"missing", %{}}
    ]

    for {topic_label, topic} <- topics, {claim_label, extra_claims} <- claims do
      scenario(
        "organization channels",
        "organization channels, topic: #{topic_label}, org_id: #{claim_label}",
        policies,
        topic: topic,
        extra_claims: extra_claims
      )
    end
  end

  @doc """
  Draft channels: a user reads and broadcasts on every topic but the ones that start with
  `drafts:<uid>:`, with `NOT starts_with` and no guard. Without a sub the prefix is NULL, so the
  policy is NULL and Postgres denies. An evaluator that gave false for that `starts_with` would
  allow.

  The library has to decide all of them, not fall back.
  """
  @spec draft_channel_scenarios(:legacy | :supabase_auth) :: [map()]
  def draft_channel_scenarios(flavor) do
    condition = "NOT starts_with((select realtime.topic()), 'drafts:' || (select auth.uid())::text || ':')"

    policies = [
      policy_sql("users receive on all but their drafts", "FOR SELECT TO authenticated USING (#{condition})"),
      policy_sql("users send on all but their drafts", "FOR INSERT TO authenticated WITH CHECK (#{condition})")
    ]

    topics = [
      {"own drafts", "drafts:#{@own}:1"},
      {"own drafts and nothing", "drafts:#{@own}:"},
      {"own uid without the colon", "drafts:#{@own}"},
      {"other drafts", "drafts:#{@other}:1"},
      {"lobby", "public:lobby"},
      {"empty", ""}
    ]

    subs = [
      {"canonical", @own},
      {"upper case", String.upcase(@own)},
      {"missing", nil},
      {"another uuid", @other}
    ]

    for {topic_label, topic} <- topics, {sub_label, sub} <- subs do
      scenario(
        "draft channels, #{flavor_label(flavor)}",
        "draft channels (#{flavor_label(flavor)}), topic: #{topic_label}, sub: #{sub_label}",
        policies,
        [topic: topic, sub: sub],
        functions: flavor
      )
    end
  end

  @doc """
  Inbox channels: a user reads and broadcasts on `inbox:<email>`, with `auth.email()`.

  Realtime does not set `request.jwt.claim.email`, so the legacy `auth.email()` is always NULL and
  every join is denied. supabase/auth's reads the `email` field of the claims. The library has to
  decide all of them, not fall back.
  """
  @spec email_channel_scenarios(:legacy | :supabase_auth) :: [map()]
  def email_channel_scenarios(flavor) do
    condition = "realtime.topic() = 'inbox:' || auth.email()"

    policies = [
      policy_sql("users receive on their inbox", "FOR SELECT TO authenticated USING (#{condition})"),
      policy_sql("users send on their inbox", "FOR INSERT TO authenticated WITH CHECK ((select #{condition}))")
    ]

    topics = [
      {"own inbox", "inbox:ana@example.com"},
      {"own inbox in upper case", "inbox:ANA@EXAMPLE.COM"},
      {"another inbox", "inbox:bob@example.com"},
      {"inbox: and nothing", "inbox:"},
      {"empty", ""}
    ]

    claims = [
      {"own", %{"email" => "ana@example.com"}},
      {"upper case", %{"email" => "ANA@EXAMPLE.COM"}},
      {"empty", %{"email" => ""}},
      {"JSON null", %{"email" => nil}},
      {"missing", %{}}
    ]

    for {topic_label, topic} <- topics, {claim_label, extra_claims} <- claims do
      scenario(
        "inbox channels, #{flavor_label(flavor)}",
        "inbox channels (#{flavor_label(flavor)}), topic: #{topic_label}, email: #{claim_label}",
        policies,
        [topic: topic, extra_claims: extra_claims],
        functions: flavor
      )
    end
  end

  @doc """
  Policies that read a nested claim with `auth.jwt() -> 'app_metadata' ->> ...`, in the plain form
  and in the initplan form `(select auth.jwt())`.

  The library has to decide the `:well_formed` claims, not fall back. In those claims, `app_metadata`
  is an object, JSON null, a string or missing, and each value in it is a string or JSON null. The
  `:other` claims have numbers, objects, duplicate keys or a NUL escape, or they are not an object
  or not JSON. For those, the library can fall back, but it must not give another answer than Postgres.
  """
  @spec nested_claim_scenarios(:well_formed | :other) :: [map()]
  def nested_claim_scenarios(shapes) when shapes in [:well_formed, :other] do
    policies = [
      policy_sql("read the team channel", """
      FOR SELECT TO authenticated
      USING (realtime.topic() = 'team:' || (auth.jwt() -> 'app_metadata' ->> 'team'))
      """),
      policy_sql("admins read every channel", """
      FOR SELECT TO authenticated
      USING ((select auth.jwt()) -> 'app_metadata' ->> 'role' = 'admin')
      """),
      policy_sql("broadcast on the team channel", """
      FOR INSERT TO authenticated
      WITH CHECK (realtime.topic() = 'team:' || ((select auth.jwt()) -> 'app_metadata' ->> 'team') AND extension = 'broadcast')
      """)
    ]

    for {label, env_opts} <- nested_claims(shapes), topic <- ["team:red", "team:blue"] do
      scenario(
        "nested claims",
        "nested claims, #{label}, topic #{inspect(topic)}",
        policies,
        [topic: topic] ++ env_opts
      )
    end
  end

  # Added to the claims that env/1 builds, so each has a role and a sub
  defp nested_claims(:well_formed) do
    for {label, extra_claims} <- [
          {"the red team", %{"app_metadata" => %{"team" => "red"}}},
          {"the red team, admin", %{"app_metadata" => %{"team" => "red", "role" => "admin"}}},
          {"the blue team", %{"app_metadata" => %{"team" => "blue"}}},
          {"admin without a team", %{"app_metadata" => %{"role" => "admin"}}},
          {"app_metadata without a team", %{"app_metadata" => %{}}},
          {"no app_metadata", %{}},
          {"app_metadata is null", %{"app_metadata" => nil}},
          {"app_metadata is a string", %{"app_metadata" => "red"}},
          {"a team that is null", %{"app_metadata" => %{"team" => nil}}},
          {"the team in user_metadata", %{"user_metadata" => %{"team" => "red"}}}
        ] do
      {label, [extra_claims: extra_claims]}
    end
  end

  # The JSON text of the claims, as it is
  defp nested_claims(:other) do
    for {label, claims} <- [
          {"a team that is a number", ~s({"role":"authenticated","app_metadata":{"team":1}})},
          {"a team that is an object", ~s({"role":"authenticated","app_metadata":{"team":{"id":"red"}}})},
          {"the red team, a role that is a number",
           ~s({"role":"authenticated","app_metadata":{"team":"red","role":1}})},
          {"duplicate app_metadata, the last wins",
           ~s({"role":"authenticated","app_metadata":{"team":"blue"},"app_metadata":{"team":"red"}})},
          {"NUL escape in the team", ~s({"role":"authenticated","app_metadata":{"team":"\\u0000"}})},
          {"array root", ~s([{"app_metadata":{"team":"red"}}])},
          {"not JSON", "not json"},
          {"empty claims", ""}
        ] do
      {label, [claims: claims]}
    end
  end

  @doc """
  Policies that read a claim with `current_setting('request.jwt.claims', true)::json`, as json
  rather than jsonb. They have to be decided by the library, not fall back.
  """
  @spec json_claim_scenarios() :: [map()]
  def json_claim_scenarios do
    using = "(current_setting('request.jwt.claims', true)::json ->> 'email') LIKE '%@supabase.io'"

    policies = [
      policy_sql("receive by email domain", "FOR SELECT TO authenticated USING (#{using})"),
      policy_sql("broadcast by email domain", "FOR INSERT TO authenticated WITH CHECK (#{using})")
    ]

    # The last two are near misses: another domain that ends the same, and the domain not at the end
    for {label, claims} <- [
          {"in the domain", %{"email" => "ada@supabase.io"}},
          {"another domain", %{"email" => "ada@example.com"}},
          {"no email", %{}},
          {"email null", %{"email" => nil}},
          {"a domain that ends the same", %{"email" => "ada@notsupabase.io"}},
          {"the domain not at the end", %{"email" => "ada@supabase.io.example.com"}}
        ] do
      scenario("json claims", "email domain from json claims, #{label}", policies,
        role: "authenticated",
        extra_claims: claims
      )
    end ++ json_flag_scenarios()
  end

  # A boolean flag in the claims, compared as text, and the topic from an initplan
  defp json_flag_scenarios do
    using = """
    ((current_setting('request.jwt.claims', true)::json ->> 'my_flag') = 'true'
      AND (select realtime.topic()) = 'flagged:lobby')
    """

    policies = [
      policy_sql("flagged users receive", "FOR SELECT TO authenticated USING #{using}"),
      policy_sql("flagged users send", "FOR INSERT TO authenticated WITH CHECK #{using}")
    ]

    for {label, claims} <- [
          {"flag true", %{"my_flag" => true}},
          {"flag false", %{"my_flag" => false}},
          {"flag the string true", %{"my_flag" => "true"}},
          {"flag the string TRUE", %{"my_flag" => "TRUE"}},
          {"flag null", %{"my_flag" => nil}},
          {"no flag", %{}}
        ],
        topic <- ["flagged:lobby", "flagged:other"] do
      scenario("json claims", "json flag claim, #{label}, topic #{inspect(topic)}", policies,
        role: "authenticated",
        topic: topic,
        extra_claims: claims
      )
    end
  end

  @doc """
  Everything the library doesn't model has to be a fallback, not an answer. The setups change the
  database in the transaction of the scenario, and roll back with it.
  """
  @spec snapshot_scenarios(pos_integer()) :: [map()]
  def snapshot_scenarios(server_version_num) do
    policies = [
      policy_sql("a", "FOR SELECT TO authenticated, anon USING (realtime.topic() = 'x')"),
      policy_sql("b", "FOR INSERT TO authenticated, anon WITH CHECK (realtime.topic() = 'x')")
    ]

    setups = [
      {"baseline", []},
      {"RLS disabled", ["ALTER TABLE realtime.messages DISABLE ROW LEVEL SECURITY"]},
      {"RLS forced", ["ALTER TABLE realtime.messages FORCE ROW LEVEL SECURITY"]},
      {"no INSERT for authenticated", ["REVOKE INSERT ON realtime.messages FROM authenticated"]},
      {"no INSERT for anon", ["REVOKE INSERT ON realtime.messages FROM anon"]},
      {"authenticated bypasses RLS", ["ALTER ROLE authenticated BYPASSRLS"]},
      {"anon bypasses RLS", ["ALTER ROLE anon BYPASSRLS"]},
      {"anon is a superuser", ["ALTER ROLE anon SUPERUSER"]},
      {"service_role does not bypass RLS", ["ALTER ROLE service_role NOBYPASSRLS"]},
      {"no INSERT for service_role", ["REVOKE INSERT ON realtime.messages FROM service_role"]},
      {"no SELECT for service_role", ["REVOKE SELECT ON realtime.messages FROM service_role"]},
      {"a restrictive policy for service_role that denies",
       [policy_sql("deny", "AS RESTRICTIVE FOR ALL TO service_role USING (false) WITH CHECK (false)")]},
      {"a policy for a role authenticated is a member of",
       [
         "CREATE ROLE policy_eval_team NOLOGIN",
         "GRANT policy_eval_team TO authenticated",
         policy_sql("team", "FOR ALL TO policy_eval_team USING (true) WITH CHECK (true)")
       ]},
      {"a policy for a role authenticated is not a member of",
       [
         "CREATE ROLE policy_eval_team NOLOGIN",
         policy_sql("team", "FOR ALL TO policy_eval_team USING (true) WITH CHECK (true)")
       ]}
    ]

    # GRANT ... WITH INHERIT is PG16 syntax
    setups =
      if server_version_num >= 160_000 do
        setups ++
          [
            {"a policy for a role authenticated is a member of, without inheritance",
             [
               "CREATE ROLE policy_eval_team NOLOGIN",
               "GRANT policy_eval_team TO authenticated WITH INHERIT FALSE",
               policy_sql("team", "FOR ALL TO policy_eval_team USING (true) WITH CHECK (true)")
             ]}
          ]
      else
        setups
      end

    for {label, setup} <- setups, role <- ["authenticated", "anon", "service_role"], topic <- ["x", "y"] do
      {extra_policies, setup} = Enum.split_with(setup, &String.starts_with?(&1, "CREATE POLICY"))

      scenario(
        "snapshot",
        "#{label}, #{role}, topic #{inspect(topic)}",
        policies ++ extra_policies,
        [role: role, topic: topic],
        setup: setup
      )
    end
  end

  @doc """
  Setups the loader reports, so that every answer is a fallback (`unmodelled_setup` of
  `PolicyEval.Snapshot`). Each changes what Postgres answers: the membership lets `anon` do what a
  policy for `authenticated` allows, one trigger raises on every probe row, and the other skips the
  row, which makes Postgres report a write as allowed that the policies deny.
  """
  @spec unmodelled_setup_scenarios() :: [map()]
  def unmodelled_setup_scenarios do
    policies = [
      policy_sql("a", "FOR SELECT TO authenticated, anon USING (realtime.topic() = 'x')"),
      policy_sql("b", "FOR INSERT TO authenticated, anon WITH CHECK (realtime.topic() = 'x')")
    ]

    setups = [
      {"anon is a member of authenticated, which has a permissive policy", ["authenticated", "anon", "service_role"],
       ["GRANT authenticated TO anon"],
       [policy_sql("members", "FOR ALL TO authenticated USING (true) WITH CHECK (true)")]},
      {"a trigger that raises", ["authenticated", "anon", "service_role"],
       [
         "CREATE FUNCTION public.policy_eval_raise() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no'; END $$",
         "CREATE TRIGGER policy_eval_raise BEFORE INSERT ON realtime.messages FOR EACH ROW EXECUTE FUNCTION public.policy_eval_raise()"
       ], []},
      {"a trigger that skips the row", ["authenticated", "anon", "service_role"],
       [
         "CREATE FUNCTION public.policy_eval_skip() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$",
         "CREATE TRIGGER policy_eval_skip BEFORE INSERT ON realtime.messages FOR EACH ROW EXECUTE FUNCTION public.policy_eval_skip()"
       ], []}
    ]

    for {label, roles, setup, extra_policies} <- setups, role <- roles, topic <- ["x", "y"] do
      scenario("unmodelled setup", "#{label}, #{role}, topic #{inspect(topic)}", policies ++ extra_policies,
        role: role,
        topic: topic
      )
      |> Map.update!(:setup, &(&1 ++ setup))
    end
  end

  @doc """
  A write is a plain INSERT: `realtime.authorize` runs no SELECT on a write-only call. So the SELECT
  privilege and the SELECT policies don't change a write, see `PolicyEval.PolicySet`. Each scenario
  has an INSERT policy, and a SELECT setup that makes a SELECT of the table fail even when it reads
  no rows: a missing SELECT privilege, or a SELECT policy that Postgres can't plan. A read can
  raise, and a write still gets the answer of the INSERT policy.
  """
  @spec write_ignores_select_scenarios() :: [map()]
  def write_ignores_select_scenarios do
    insert_policy = policy_sql("insert", "FOR INSERT TO authenticated, anon WITH CHECK (realtime.topic() = 'x')")

    revokes = [
      {"no SELECT for authenticated", ["REVOKE SELECT ON realtime.messages FROM authenticated"]},
      {"no SELECT for anon", ["REVOKE SELECT ON realtime.messages FROM anon"]},
      {"a column privilege only",
       [
         "REVOKE SELECT ON realtime.messages FROM authenticated",
         "GRANT SELECT (id) ON realtime.messages TO authenticated"
       ]}
    ]

    from_revokes =
      for {label, setup} <- revokes, role <- ["authenticated", "anon"], topic <- ["x", "y"] do
        scenario(
          "write ignores select",
          "#{label}, #{role}, topic #{inspect(topic)}",
          [policy_sql("select", "FOR SELECT TO authenticated, anon USING (realtime.topic() = 'x')"), insert_policy],
          [role: role, topic: topic],
          setup: setup
        )
      end

    # A SELECT policy that fails in a way that doesn't need a row: when it is expanded, or evaluated at plan time
    select_policies = [
      {"a policy that reads the table",
       "EXISTS (SELECT 1 FROM realtime.messages m2 WHERE m2.topic = realtime.topic())"},
      {"a policy that divides by zero", "1 / 0 = 1"},
      {"a policy with a constant that raises", "('x' || '')::int = 1"},
      {"a policy that raises for this sub", "(auth.uid())::text = 'x'"},
      {"a policy that raises for this sub, and a true one", "(auth.uid())::text = 'x' OR true"},
      {"a policy that raises for this claim", "(auth.jwt() ->> 'n')::int > 0"},
      # A column against something stable that raises: the planner evaluates that when it estimates the
      # selectivity, so it may raise while planning, with the policy fully modelled
      {"a column against a stable expression that raises for this sub", "extension = (auth.uid())::text"},
      {"a column against a stable expression that raises for this sub, concatenated",
       "topic = 'user:' || (auth.uid())::text"},
      {"a column against a stable expression that raises for this claim",
       "extension = ((auth.jwt() ->> 'n')::boolean)::text"}
    ]

    from_policies =
      for {label, qual} <- select_policies, role <- ["authenticated", "anon"], sub <- [@own, "user_2abc"] do
        scenario(
          "write ignores select",
          "#{label}, #{role}, sub #{inspect(sub)}",
          [policy_sql("select", "FOR SELECT TO authenticated, anon USING (#{qual})"), insert_policy],
          role: role,
          topic: "x",
          sub: sub,
          extra_claims: %{"n" => "x"}
        )
      end

    from_revokes ++ from_policies
  end

  @doc """
  A topic or a sub that Postgres rejects as input, before any policy runs

  an overlong UTF-8 encoding and a NUL byte. The policies allow every topic but `x`,
  so comparing the bytes would allow these, and `service_role` bypasses RLS, so it
  would be allowed without any policy.
  """
  @spec rejected_text_scenarios() :: [map()]
  def rejected_text_scenarios do
    policies = [
      policy_sql("not x", "FOR SELECT TO authenticated, anon USING (realtime.topic() <> 'x')"),
      policy_sql("not x, write", "FOR INSERT TO authenticated, anon WITH CHECK (realtime.topic() <> 'x')")
    ]

    for {label, text} <- [{"isn't valid UTF-8", <<97, 224, 128, 98>>}, {"contains a NUL byte", "a\0b"}],
        role <- ["authenticated", "anon", "service_role"],
        # The claims are given, so that the sub is only in its setting: it can't be JSON as it is
        {field, env_opts} <- [topic: [topic: text], sub: [sub: text, claims: %{"role" => role}]] do
      scenario("rejected text", "a #{field} that #{label}, #{role}", policies, [role: role] ++ env_opts)
    end
  end

  @doc """
  A policy that raises next to one that allows. The permissive policies are evaluated in reverse
  name order, so b_raises before a_allow. Whether that makes the call raise depends on what
  Postgres does with `b_raises OR a_allow` before it runs. The library can't tell, so it has to
  fall back where Postgres raises, whatever the other policy says: a decided answer there is a
  mismatch.
  """
  @spec raising_policy_scenarios() :: [map()]
  def raising_policy_scenarios do
    raising_policies = fn raises, allow ->
      [
        policy_sql("a_allow", "FOR SELECT TO authenticated USING (#{allow})"),
        policy_sql("b_raises", "FOR SELECT TO authenticated USING (#{raises})"),
        policy_sql("c_allow", "FOR INSERT TO authenticated WITH CHECK (#{allow})"),
        policy_sql("d_raises", "FOR INSERT TO authenticated WITH CHECK (#{raises})")
      ]
    end

    cast_raises = "(auth.jwt() ->> 'n')::int > 0"
    uid_raises = "(auth.uid())::text = 'x'"

    for {label, raises, allow, env_opts} <- [
          # `b OR true` is simplified to true before anything runs, so Postgres never evaluates what raises
          {"int cast of a claim, a policy that is constant true", cast_raises, "true", [extra_claims: %{"n" => "x"}]},
          {"uid cast, a policy that is constant true", uid_raises, "true", [sub: "user_2abc"]},
          # A policy that isn't constant is where the failing one runs first and raises
          {"int cast of a claim, a policy on the extension", cast_raises, "extension = 'broadcast'",
           [extra_claims: %{"n" => "x"}]},
          {"uid cast, a policy on the extension", uid_raises, "extension = 'broadcast'", [sub: "user_2abc"]},
          {"uid cast, a policy on the topic", uid_raises, "realtime.topic() = 'room:1'", [sub: "user_2abc"]},
          {"int cast of a claim, a policy on the topic", cast_raises, "realtime.topic() = 'room:1'",
           [extra_claims: %{"n" => "x"}]}
        ] do
      scenario("raising policies", label, raising_policies.(raises, allow), env_opts)
    end
  end

  @doc """
  Every scenario of this module, for a test that runs them all at once. A new group of scenarios
  has to be added here too.
  """
  @spec all(integer()) :: [map()]
  def all(server_version_num) do
    flavors = [:legacy, :supabase_auth]

    List.flatten([
      for(form <- [:plain, :initplan], flavor <- flavors, do: user_channel_grid(form, flavor)),
      generator_scenarios(),
      combination_scenarios(),
      e2e_fixture_scenarios(),
      service_role_scenarios(),
      for(subs <- [:decided, :other], flavor <- flavors, do: notify_channel_scenarios(subs, flavor)),
      org_channel_scenarios(),
      Enum.map(flavors, &draft_channel_scenarios/1),
      Enum.map(flavors, &email_channel_scenarios/1),
      Enum.map([:well_formed, :other], &nested_claim_scenarios/1),
      json_claim_scenarios(),
      snapshot_scenarios(server_version_num),
      unmodelled_setup_scenarios(),
      write_ignores_select_scenarios(),
      rejected_text_scenarios(),
      raising_policy_scenarios()
    ])
  end
end
