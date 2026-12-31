defmodule Realtime.PostgresChanges.Pgoutput do
  @moduledoc """
  Turns pgoutput (protocol version 1) messages, parsed by `Realtime.Adapters.Postgres.Decoder`, into
  the wal2json-shaped changes that `realtime.decode_batch` takes. Each decoding session sends a
  relation before its first change.
  """

  alias Realtime.Adapters.Postgres.Decoder
  alias Realtime.Adapters.Postgres.Decoder.Messages.Begin
  alias Realtime.Adapters.Postgres.Decoder.Messages.Delete
  alias Realtime.Adapters.Postgres.Decoder.Messages.Insert
  alias Realtime.Adapters.Postgres.Decoder.Messages.Relation
  alias Realtime.Adapters.Postgres.OidDatabase

  @bytea_oid 17

  # The decoder names built-in types, whose oids are all below FirstNormalObjectId (16384).
  @type_oids for oid <- 1..16_383,
                 name = OidDatabase.name_for_type_id(oid),
                 is_binary(name),
                 into: %{},
                 do: {name, oid}

  @type change :: {%Jason.Fragment{}, map()}

  @doc """
  Decodes changes to the relations in `relids` to JSON with their metadata.
  """
  @spec decode([binary()], MapSet.t(non_neg_integer())) :: [change()]
  def decode(messages, relids) do
    state = %{relations: %{}, timestamp: nil, commit_us: nil, relids: relids}

    {changes, _state} =
      Enum.flat_map_reduce(messages, state, fn message, state ->
        case decode_message(message, state) do
          {:change, change, state} -> {[change], state}
          {:state, state} -> {[], state}
        end
      end)

    changes
  end

  defp decode_message(<<"B", _::binary>> = message, state) do
    %Begin{commit_timestamp: timestamp} = Decoder.decode_message(message, state.relations)
    {:state, %{state | timestamp: DateTime.to_iso8601(timestamp), commit_us: DateTime.to_unix(timestamp, :microsecond)}}
  end

  defp decode_message(<<"R", _::binary>> = message, state) do
    %Relation{id: relid, namespace: schema, name: table, columns: columns} =
      Decoder.decode_message(message, state.relations)

    schema = if schema == "", do: "pg_catalog", else: schema

    relation = %{
      relid: relid,
      schema: schema,
      table: table,
      columns: Enum.map(columns, &column/1),
      wanted?: MapSet.member?(state.relids, relid),
      json: ~s("relid":#{relid},"schema":#{Jason.encode_to_iodata!(schema)},"table":#{Jason.encode_to_iodata!(table)})
    }

    {:state, put_in(state.relations[relid], relation)}
  end

  # The relid is read from the header so changes to unsubscribed relations are never decoded.
  defp decode_message(<<action, relid::32, _::binary>> = message, state) when action in [?I, ?U, ?D] do
    relation = relation!(state, relid)

    if relation.wanted? do
      change = Decoder.decode_message(message, state.relations)
      new = new_values(change)
      json = build(<<action>>, relation, state.timestamp, identity(relation, change, new), new)

      meta = %{
        relid: relid,
        action: <<action>>,
        schema: relation.schema,
        table: relation.table,
        commit_us: state.commit_us,
        bytes: byte_size(json)
      }

      {:change, {Jason.Fragment.new(json), meta}, state}
    else
      {:state, state}
    end
  end

  defp decode_message(_message, state), do: {:state, state}

  defp column(%{name: name, type: type, flags: flags}) do
    typeoid = Map.get(@type_oids, type, type)

    %{
      name: name,
      typeoid: typeoid,
      key?: :key in flags,
      json: ~s({"name":#{Jason.encode_to_iodata!(name)},"typeoid":#{typeoid},"value":)
    }
  end

  defp new_values(%Delete{}), do: nil
  defp new_values(%{tuple_data: new}), do: Tuple.to_list(new)

  defp identity(_relation, %Insert{}, _new), do: []
  defp identity(relation, %{changed_key_tuple_data: nil, old_tuple_data: nil}, new), do: columns(relation, new, true)

  defp identity(relation, %{changed_key_tuple_data: nil, old_tuple_data: old}, _new),
    do: columns(relation, Tuple.to_list(old), false)

  defp identity(relation, %{changed_key_tuple_data: key}, _new), do: columns(relation, Tuple.to_list(key), true)

  defp build(action, relation, timestamp, identity, new) do
    columns = if new, do: [~s(,"columns":), column_array(columns(relation, new, false))], else: []
    identity = if identity == [], do: [], else: [~s(,"identity":), column_array(identity)]

    [
      ~s({"action":"),
      action,
      ~s(",),
      relation.json,
      ~s(,"timestamp":"),
      timestamp,
      ?",
      columns,
      identity,
      ?}
    ]
    |> IO.iodata_to_binary()
  end

  defp column_array(columns), do: [?[, Enum.map_intersperse(columns, ?,, &column_json/1), ?]]

  defp column_json({column, nil}), do: [column.json, "null}"]
  defp column_json({column, value}), do: [column.json, Jason.encode_to_iodata!(value), ?}]

  defp columns(relation, values, key_only?), do: columns(relation.columns, values, key_only?, [])

  defp columns([], [], _key_only?, acc), do: Enum.reverse(acc)

  defp columns([_column | columns], [:unchanged_toast | values], key_only?, acc),
    do: columns(columns, values, key_only?, acc)

  defp columns([%{key?: false} | columns], [_value | values], true, acc), do: columns(columns, values, true, acc)

  defp columns([column | columns], [value | values], key_only?, acc),
    do: columns(columns, values, key_only?, [{column, value(column, value)} | acc])

  defp value(_column, nil), do: nil
  defp value(%{typeoid: @bytea_oid}, "\\x" <> hex), do: hex
  defp value(_column, text), do: text

  defp relation!(state, relid) do
    case state.relations do
      %{^relid => relation} -> relation
      _ -> raise ArgumentError, "pgoutput change for relation #{relid} arrived before its relation message"
    end
  end
end
