defmodule Realtime.Telemetry do
  @moduledoc """
  Telemetry integration.

  ## Tenant events

  Every metric with a `tenant` tag also has a `tenant_region` tag: the region of the tenant
  database. So every event that feeds such a metric must have both `tenant` and `tenant_region`
  in its metadata. The metric store does not report a missing tag. It exports the series
  without the label.

  Build the metadata of a tenant event with `tenant_metadata/1` or `tenant_metadata/2`, so the
  two keys always travel together. A function that emits a tenant event takes that map in place
  of the tenant id, in an argument with the name `tenant_metadata`. The name `tenant` stays for
  the `Realtime.Api.Tenant` struct. A process that has no tenant at hand keeps the map, or the
  value of `tenant_region/1`, from the moment it loaded the tenant.
  """

  alias Realtime.Api.Tenant

  @unknown_region "unknown"

  @typedoc "The metadata that every tenant event carries."
  @type tenant_metadata :: %{tenant: String.t(), tenant_region: String.t()}

  @doc """
  The metadata of a tenant event: the tenant and the region of its database.

  Takes the tenant, or the assigns of a socket, or the tenant id with the value of `tenant_region/1`.

  ## Examples

      iex> Realtime.Telemetry.tenant_metadata("tenant_id", "us-east-1")
      %{tenant: "tenant_id", tenant_region: "us-east-1"}
      iex> Realtime.Telemetry.tenant_metadata("tenant_id", nil)
      %{tenant: "tenant_id", tenant_region: "unknown"}
  """
  @spec tenant_metadata(Tenant.t() | map()) :: tenant_metadata()
  def tenant_metadata(%Tenant{external_id: tenant_id} = tenant),
    do: %{tenant: tenant_id, tenant_region: tenant_region(tenant)}

  # The assigns of a socket or a channel. `RealtimeWeb.UserSocket.connect/3` stores both values.
  def tenant_metadata(%{tenant: tenant_id} = assigns) when not is_struct(assigns),
    do: tenant_metadata(tenant_id, Map.get(assigns, :tenant_region))

  @spec tenant_metadata(String.t(), String.t() | nil) :: tenant_metadata()
  def tenant_metadata(tenant_id, tenant_region) when is_binary(tenant_region) and tenant_region != "",
    do: %{tenant: tenant_id, tenant_region: tenant_region}

  def tenant_metadata(tenant_id, _tenant_region), do: %{tenant: tenant_id, tenant_region: @unknown_region}

  @doc """
  The value of the `tenant_region` label of a tenant: the region of its database, or `"unknown"`
  if the tenant has no region. It reads the same setting as `Realtime.Tenants.region/1`.
  """
  @spec tenant_region(Tenant.t()) :: String.t()
  def tenant_region(%Tenant{extensions: [%{settings: %{"region" => region}}]}) when is_binary(region) and region != "",
    do: region

  def tenant_region(%Tenant{}), do: @unknown_region

  @doc """
  Dispatches Telemetry events.
  """
  @spec execute([atom, ...], map, map) :: :ok
  def execute(event, measurements, metadata \\ %{}) do
    :telemetry.execute(event, measurements, metadata)
  end

  @spec start([atom, ...], map, map) :: integer()
  def start(event, metadata \\ %{}, measurements \\ %{}) do
    start_time = System.monotonic_time()
    measurements = Map.merge(measurements, %{system_time: System.system_time()})

    execute(event ++ [:start], measurements, metadata)

    start_time
  end

  @spec stop([atom, ...], integer(), map, map) :: :ok
  def stop(event, start_time, metadata \\ %{}, measurements \\ %{}) do
    end_time = System.monotonic_time()
    measurements = Map.merge(measurements, %{duration: end_time - start_time})
    execute(event ++ [:stop], measurements, metadata)
  end

  @spec exception([atom, ...], integer(), atom(), any(), list(), map, map) :: :ok
  def exception(event, start_time, kind, reason, stacktrace, metadata \\ %{}, measurements \\ %{}) do
    end_time = System.monotonic_time()
    measurements = Map.merge(measurements, %{duration: end_time - start_time})
    metadata = Map.merge(metadata, %{kind: kind, reason: reason, stacktrace: stacktrace})
    execute(event ++ [:exception], measurements, metadata)
  end
end
