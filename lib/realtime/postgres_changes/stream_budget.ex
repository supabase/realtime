defmodule Realtime.PostgresChanges.StreamBudget do
  @moduledoc """
  Node-wide limits for Postgres Changes v2 streams: the bytes they hold in memory and how many
  create their slot at once. A stream's bytes, wait and start permit are released when it exits.
  """
  use GenServer

  defstruct [:server, :table, :total, :limit]

  @type t :: %__MODULE__{
          server: pid(),
          table: :ets.tid(),
          total: :counters.counters_ref(),
          limit: pos_integer()
        }

  @bytes 1
  @waiting 2

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec register(GenServer.server()) :: t()
  def register(server), do: GenServer.call(server, :register)

  @spec add(t(), integer()) :: :ok
  def add(%__MODULE__{table: table, total: total} = budget, bytes) do
    :ets.update_counter(table, self(), bytes)
    :counters.add(total, @bytes, bytes)

    if bytes < 0 and :counters.get(total, @waiting) > 0 and not over?(budget, :resume),
      do: GenServer.cast(budget.server, :wake)

    :ok
  end

  @spec over?(t(), :pause | :resume) :: boolean()
  def over?(%__MODULE__{total: total, limit: limit}, :pause), do: :counters.get(total, @bytes) >= limit
  def over?(%__MODULE__{total: total, limit: limit}, :resume), do: :counters.get(total, @bytes) >= div(limit * 3, 4)

  @spec total(t()) :: integer()
  def total(%__MODULE__{total: total}), do: :counters.get(total, @bytes)

  @doc "The calling stream gets `:budget_check` once the node is below three quarters of its limit."
  @spec wait(t()) :: :ok
  def wait(%__MODULE__{server: server}), do: GenServer.cast(server, {:wait, self()})

  @doc "The caller gets `:start_permit`, after up to `jitter_ms`, once one of the node's start permits is free."
  @spec request_start(GenServer.server(), non_neg_integer()) :: :ok
  def request_start(server, jitter_ms) do
    delay = if jitter_ms > 0, do: :rand.uniform(jitter_ms), else: 0
    Process.send_after(GenServer.whereis(server), {:request_start, self()}, delay)
    :ok
  end

  @spec release_start(GenServer.server(), pid()) :: :ok
  def release_start(server, holder), do: GenServer.cast(server, {:release_start, holder})

  @impl true
  def init(opts) do
    budget = %__MODULE__{
      server: self(),
      table: :ets.new(__MODULE__, [:public, :set, write_concurrency: true]),
      total: :counters.new(2, [:write_concurrency]),
      limit:
        Keyword.get_lazy(opts, :node_bytes, fn -> Application.fetch_env!(:realtime, :postgres_cdc_node_buffer_bytes) end)
    }

    starts = Keyword.get_lazy(opts, :starts, fn -> Application.fetch_env!(:realtime, :postgres_cdc_stream_starts) end)

    {:ok,
     %{
       budget: budget,
       starts: starts,
       starting: MapSet.new(),
       queued: :queue.new(),
       waiters: %{},
       monitored: MapSet.new()
     }}
  end

  @impl true
  def handle_call(:register, {pid, _}, state) do
    :ets.insert_new(state.budget.table, {pid, 0})
    {:reply, state.budget, monitor(state, pid)}
  end

  @impl true
  def handle_cast({:wait, pid}, state) do
    if over?(state.budget, :resume) do
      {:noreply, put_waiters(monitor(state, pid), Map.put(state.waiters, pid, true))}
    else
      send(pid, :budget_check)
      {:noreply, state}
    end
  end

  def handle_cast(:wake, state), do: {:noreply, wake(state)}
  def handle_cast({:release_start, pid}, state), do: {:noreply, release(state, pid)}

  @impl true
  def handle_info({:request_start, pid}, state) do
    state = monitor(state, pid)

    if MapSet.size(state.starting) < state.starts,
      do: {:noreply, permit(state, pid)},
      else: {:noreply, %{state | queued: :queue.in(pid, state.queued)}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    with [{^pid, bytes}] <- :ets.take(state.budget.table, pid), do: :counters.sub(state.budget.total, @bytes, bytes)

    state = %{
      state
      | queued: :queue.delete(pid, state.queued),
        monitored: MapSet.delete(state.monitored, pid)
    }

    {:noreply, state |> put_waiters(Map.delete(state.waiters, pid)) |> release(pid) |> wake()}
  end

  defp wake(state) do
    if map_size(state.waiters) > 0 and not over?(state.budget, :resume) do
      Enum.each(state.waiters, fn {pid, true} -> send(pid, :budget_check) end)
      put_waiters(state, %{})
    else
      state
    end
  end

  defp put_waiters(state, waiters) do
    :counters.put(state.budget.total, @waiting, map_size(waiters))
    %{state | waiters: waiters}
  end

  defp monitor(state, pid) do
    if MapSet.member?(state.monitored, pid) do
      state
    else
      Process.monitor(pid)
      %{state | monitored: MapSet.put(state.monitored, pid)}
    end
  end

  defp permit(state, pid) do
    send(pid, :start_permit)
    %{state | starting: MapSet.put(state.starting, pid)}
  end

  defp release(state, pid) do
    if MapSet.member?(state.starting, pid) do
      state = %{state | starting: MapSet.delete(state.starting, pid)}

      case :queue.out(state.queued) do
        {{:value, next}, queued} -> permit(%{state | queued: queued}, next)
        {:empty, _} -> state
      end
    else
      state
    end
  end
end
