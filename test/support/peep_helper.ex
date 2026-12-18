defmodule PeepHelper do
  @moduledoc """
  Writes one sample straight into a running Peep's storage.
  """

  require Peep.Persistent

  @spec insert_metric(atom(), Telemetry.Metrics.t(), number(), map()) :: any()
  def insert_metric(name, metric, value, tags) when is_number(value) do
    Peep.Persistent.persistent(storage: {storage_mod, storage}, ids_to_metrics: ids_to_metrics) =
      Peep.Persistent.fetch(name)

    id = Enum.find_index(Tuple.to_list(ids_to_metrics), &(&1 == metric))
    resolved = storage_mod.resolve(storage)

    case Peep.Storage.insert_shape(storage_mod) do
      :batched -> storage_mod.insert_metrics(resolved, {tags}, [{id, metric, value, 0}])
      :per_metric -> storage_mod.insert_metric(resolved, id, metric, value, tags)
    end
  end
end
