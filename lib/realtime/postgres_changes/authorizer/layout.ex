defmodule Realtime.PostgresChanges.Authorizer.Layout do
  @moduledoc """
  Groups the subscriptions into checks, classes and emission shapes, once per subscriptions version.
  A group is referred to by its index in `groups/2`, and a class by the index of its first group.
  """

  alias Realtime.PostgresChanges.Authorizer.Checks.Jobs
  alias Realtime.PostgresChanges.Authorizer.Relations
  alias Realtime.PostgresChanges.Authorizer.Rows
  alias Realtime.PostgresChanges.PolicyClaims

  @filter_kinds %{"*" => :all, "INSERT" => :insert, "UPDATE" => :update, "DELETE" => :delete}
  @filter_actions %{"*" => ["I", "U", "D"], "INSERT" => ["I"], "UPDATE" => ["U"], "DELETE" => ["D"]}

  @doc false
  # The subscribers of a relation with the same claims share a check, and with the same filters too, a group.
  def groups(subscriptions, relations) do
    checks =
      for {relid, subs} <- subscriptions,
          is_map_key(relations, relid),
          check <- relation_checks(relid, Map.fetch!(relations, relid), subs),
          do: check

    groups =
      for {{shared, subs}, check} <- Enum.with_index(checks), {filters, subs} <- Enum.group_by(subs, & &1.filters) do
        Map.merge(shared, %{
          check: check,
          filters: filters,
          subs: Enum.map(subs, &{&1.id, Map.fetch!(@filter_kinds, &1.action_filter), &1.selected_columns, &1.node}),
          actions: subs |> Enum.flat_map(&Map.fetch!(@filter_actions, &1.action_filter)) |> Enum.uniq()
        })
      end

    List.to_tuple(groups)
  end

  # Checks get only the projected claims: policies parse the claims on every row they scan, so a
  # check's cost grows with their size.
  defp relation_checks(relid, relation, subs) do
    pk_errors = subs |> Enum.uniq_by(& &1.role) |> Map.new(&{&1.role, Relations.pk_error(relation, &1.role)})

    for {claims_key, [first | _] = subs} <- Enum.group_by(subs, &PolicyClaims.group_key(&1, relation.claim_keys)) do
      shared = %{
        relid: relid,
        role: first.role,
        claims_json: PolicyClaims.check_claims(claims_key),
        sub: PolicyClaims.check_sub(claims_key, first),
        deletes_only: Map.fetch!(pk_errors, first.role) != nil
      }

      {shared, subs}
    end
  end

  @doc false
  def layout(groups, relations) do
    indexed = groups |> Tuple.to_list() |> Enum.with_index(fn group, gidx -> {gidx, group} end)
    filter_sets = for({_gidx, %{filters: [_ | _]} = g} <- indexed, uniq: true, do: {g.relid, g.filters})
    set_ids = filter_sets |> Enum.with_index() |> Map.new()

    classes_by_relid =
      indexed
      |> Enum.group_by(fn {_gidx, group} -> group.relid end)
      |> Map.new(fn {relid, groups} ->
        {relid, groups |> classes(set_ids) |> put_jobs(Map.fetch!(relations, relid))}
      end)

    %{
      classes_by_relid: classes_by_relid,
      wire_sets: Enum.map(filter_sets, fn {relid, filters} -> %{relid: relid, filters: filters} end),
      compared: compared(filter_sets),
      relations: relations
    }
  end

  # Classes let a batch work out which changes pass once per class, not once per subscriber.
  defp classes(groups, set_ids) do
    groups
    |> Enum.group_by(fn {_gidx, g} ->
      {Enum.sort(g.actions), g.deletes_only, Map.get(set_ids, {g.relid, g.filters})}
    end)
    |> Enum.map(fn {{actions, deletes_only, set}, [{key, _group} | _] = groups} ->
      %{key: key, actions: actions, deletes_only: deletes_only, set: set, groups: groups}
    end)
  end

  defp put_jobs(classes, %{rls?: false}), do: Enum.map(classes, &Map.put(&1, :jobs, []))

  defp put_jobs(classes, relation) do
    jobs =
      classes
      |> Enum.reject(& &1.deletes_only)
      |> Jobs.class_jobs(PolicyClaims.claim_settings?(relation.claim_keys))

    Enum.map(classes, &Map.put(&1, :jobs, Map.get(jobs, &1.key, [])))
  end

  # How many filters decode_batch compares with every change of a relation: `eq` ones are joined.
  defp compared(filter_sets) do
    for {relid, filters} <- filter_sets,
        filter <- filters,
        filter["op"] != "eq" or filter["negate"] == true,
        reduce: %{},
        do: (acc -> Map.update(acc, relid, 1, &(&1 + 1)))
  end

  @doc false
  # Subscribers with the same role and selected columns get the same row, a shape, numbered per relation.
  def emission(groups, layout, relations) do
    groups = Tuple.to_list(groups)
    shape_keys = shape_keys(groups)
    shape_ids = Map.new(shape_keys, fn {relid, keys} -> {relid, keys |> Enum.with_index() |> Map.new()} end)

    shapes =
      Map.new(shape_keys, fn {relid, keys} ->
        relation = Map.fetch!(relations, relid)
        {relid, keys |> Enum.map(fn {role, selected} -> Rows.shape(relation, role, selected) end) |> List.to_tuple()}
      end)

    members =
      Enum.map(groups, fn group ->
        ids = Map.fetch!(shape_ids, group.relid)
        for {id, kind, selected, node} <- group.subs, do: {id, kind, Map.fetch!(ids, {group.role, selected}), node}
      end)

    errors =
      for {%{deletes_only: true, relid: relid}, subs} <- Enum.zip(groups, members), reduce: %{} do
        acc -> Map.update(acc, relid, subs, &(subs ++ &1))
      end

    class_gidxs =
      for {_relid, classes} <- layout.classes_by_relid, class <- classes, into: %{} do
        {class.key, Enum.map(class.groups, fn {gidx, _group} -> gidx end)}
      end

    %{
      members: List.to_tuple(members),
      shapes: shapes,
      errors: errors,
      class_gidxs: class_gidxs,
      group_checks: groups |> Enum.map(& &1.check) |> List.to_tuple()
    }
  end

  defp shape_keys(groups) do
    for(g <- groups, {_id, _kind, selected, _node} <- g.subs, uniq: true, do: {g.relid, {g.role, selected}})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {relid, keys} ->
      {relid, Enum.sort_by(keys, fn {role, selected} -> {role, Rows.selected_key(selected)} end)}
    end)
  end
end
