defmodule Realtime.Tenants.Connect.EnsureTodaysPartitionExists do
  @moduledoc """
  Ensures today's `realtime.messages` partition exists before the connection is available to callers.

  Private joins and persisted broadcasts insert into that partition as soon as they get the
  connection, which is before `Realtime.Tenants.Connect` runs migrations and creates the partitions
  for the days around today.
  """

  alias Realtime.Tenants

  @behaviour Realtime.Tenants.Connect.Piper

  @impl true
  def run(%{db_conn_pid: db_conn_pid} = acc) do
    :ok = Tenants.ensure_todays_messages_partition_exists(db_conn_pid)
    {:ok, acc}
  end
end
