defmodule Rollcall.Tracker.Messages do
  @moduledoc """
  The messages that the trackers of one scope send to each other.

  A message is a tuple. The first element is the kind. The second element is
  the origin: the pid of the tracker that sent the message. The receiver finds
  the peer record with `node(origin)`.

  A snapshot and a diff carry the stamp of the sender. A request carries no
  stamp.

  An entry on the wire is a tuple of the partition, the ref, the key and the
  meta. The wire entry has no pid. The receiver sets the pid of the entry to the
  origin of the message. A diff lists its leaves as refs, because the receiver
  holds the entries already.

  See DESIGN.md: Messages.
  """

  @typedoc "The pid of the tracker that sent the message."
  @type origin :: pid()

  @typedoc """
  The incarnation and the version of the sender.

  The incarnation is the monotonic time at which the tracker started. It orders
  the runs of one tracker on one node, and only that. The version counts the
  local changes since then.
  """
  @type stamp :: {:stamp, integer(), non_neg_integer()}

  @typedoc "An entry on the wire: the partition, the ref, the key and the meta."
  @type wire_entry :: Rollcall.partitioned_entry()

  @typedoc "The full `local` set of the sender."
  @type snapshot :: {:snapshot, origin(), stamp(), [wire_entry()]}

  @typedoc """
  The change from the last heartbeat of the sender to its current state.

  `from` is the version of the last heartbeat.
  """
  @type diff ::
          {:diff, origin(), stamp(), from :: non_neg_integer(), joins :: [wire_entry()], leaves :: [Rollcall.ref()]}

  @typedoc "A request for a snapshot."
  @type request :: {:request, origin()}

  @typedoc "A snapshot, a diff or a request."
  @type t :: snapshot() | diff() | request()

  @spec kind(t()) :: :diff | :request | :snapshot
  def kind({:snapshot, _origin, _stamp, _entries}), do: :snapshot
  def kind({:diff, _origin, _stamp, _from, _joins, _leaves}), do: :diff
  def kind({:request, _origin}), do: :request

  @doc "Checks if a parameter is a valid message"
  @spec message?(term()) :: boolean()
  def message?({:snapshot, origin, {:stamp, incarnation, version}, entries})
      when is_pid(origin) and is_list(entries) and is_integer(incarnation) and is_integer(version),
      do: true

  def message?({:diff, origin, {:stamp, incarnation, version}, _from, joins, leaves})
      when is_pid(origin) and is_integer(incarnation) and is_integer(version) and is_list(joins) and is_list(leaves),
      do: true

  def message?({:request, origin}) when is_pid(origin), do: true
  def message?(_msg), do: false

  @doc "Returns the stamp for `incarnation` and `version`."
  @spec stamp(integer(), non_neg_integer()) :: stamp()
  def stamp(incarnation, version), do: {:stamp, incarnation, version}

  @doc "Returns the entry on the wire."
  @spec wire_entry(Rollcall.partition(), Rollcall.ref(), Rollcall.key(), Rollcall.meta()) :: wire_entry()
  def wire_entry(partition, ref, key, meta), do: {partition, ref, key, meta}

  @doc "Returns a snapshot with `entries`."
  @spec snapshot(origin(), stamp(), [wire_entry()]) :: snapshot()
  def snapshot(origin, stamp, entries), do: {:snapshot, origin, stamp, entries}

  @doc "Returns a diff that applies to the version `from`."
  @spec diff(origin(), stamp(), non_neg_integer(), [wire_entry()], [Rollcall.ref()]) :: diff()
  def diff(origin, stamp, from, joins, leaves), do: {:diff, origin, stamp, from, joins, leaves}

  @doc "Returns a request for a snapshot."
  @spec request(origin()) :: request()
  def request(origin), do: {:request, origin}

  @doc "Returns the origin of `message`."
  @spec origin(t()) :: origin()
  def origin({:snapshot, origin, _stamp, _entries}), do: origin
  def origin({:diff, origin, _stamp, _from, _joins, _leaves}), do: origin
  def origin({:request, origin}), do: origin

  @doc "Returns the incarnation of `message`, or `nil` for a request."
  @spec incarnation(t()) :: integer() | nil
  def incarnation({:snapshot, _origin, {:stamp, incarnation, _version}, _entries}), do: incarnation
  def incarnation({:diff, _origin, {:stamp, incarnation, _version}, _from, _joins, _leaves}), do: incarnation
  def incarnation({:request, _origin}), do: nil

  @doc "Returns the version of `message`, or `nil` for a request."
  @spec version(t()) :: non_neg_integer() | nil
  def version({:snapshot, _origin, {:stamp, _incarnation, version}, _entries}), do: version
  def version({:diff, _origin, {:stamp, _incarnation, version}, _from, _joins, _leaves}), do: version
  def version({:request, _origin}), do: nil

  @doc "Gets the node a message came from"
  @spec origin_node(t()) :: node()
  def origin_node(msg) do
    msg |> origin() |> node()
  end
end
