defmodule Realtime.PostgresChanges.EmitterTest do
  use Realtime.DataCase, async: true

  import PostgresChangesHelpers

  alias Realtime.Adapters.Changes.DeletedRecord
  alias Realtime.PostgresChanges.Emitter
  alias Realtime.PostgresChanges.FastlaneSender
  alias Realtime.RateCounter

  setup do
    %{tenant: TestTenantDb.checkout_tenant(run_migrations: true)}
  end

  describe "emit_rows/5" do
    setup %{tenant: tenant} do
      %{
        payload_size: attach_telemetry([:realtime, :tenants, :payload, :size]),
        tenant_metadata: %{tenant: tenant.external_id, tenant_region: "us-east-1"},
        rate: Realtime.Tenants.db_events_per_second_rate(tenant)
      }
    end

    @result_columns ~w(type schema table columns record old_record commit_timestamp subscription_ids errors)

    defp emit_row(type, ids) do
      columns = ~s([{"name":"id","type":"int4"}])
      [type, "public", "test", columns, ~s({"id":1}), ~s({"id":0}), "2026-12-17T00:00:00Z", ids, nil]
    end

    test "delivers each change to the channels of its ids", ctx do
      %{tenant: tenant, tenant_metadata: tenant_metadata, rate: rate} = ctx
      [a, b] = for _ <- 1..2, do: UUID.string_to_binary!(UUID.uuid1())
      metadata = {:subscriber_fastlane, self(), Phoenix.Socket.V1.JSONSerializer, [{a, 1}], "realtime:a", true}
      :ok = FastlaneSender.subscribe(tenant.external_id, metadata)
      rows = [emit_row("INSERT", [a, b]), emit_row("UPDATE", [b])]
      nodes = %{a => node(), b => node()}

      assert Emitter.emit_rows(
               %Postgrex.Result{columns: @result_columns, rows: rows},
               nodes,
               tenant_metadata,
               rate,
               self()
             ) == 2

      assert_receive {:socket_push, :text, frame}

      assert %{
               "topic" => "realtime:a",
               "event" => "postgres_changes",
               "payload" => %{"ids" => [1], "data" => %{"type" => "INSERT", "record" => %{"id" => 1}}}
             } = frame |> IO.iodata_to_binary() |> Jason.decode!()

      refute_receive {:socket_push, _, _}

      assert {:ok, %RateCounter{sum: 3}} = RateCounterHelper.tick!(rate)
    end

    test "measures the payload once per node, with the ids that node delivers to", ctx do
      %{tenant_metadata: tenant_metadata, rate: rate, payload_size: payload_size} = ctx
      row = emit_row("DELETE", for(_ <- 1..100, do: UUID.string_to_binary!(UUID.uuid1())))
      ["DELETE", schema, table, columns, _record, old_record, commit_timestamp, ids, nil] = row
      nodes = Map.new(ids, &{&1, node()})

      payload =
        Jason.encode!(%DeletedRecord{
          columns: Jason.Fragment.new(columns),
          commit_timestamp: commit_timestamp,
          schema: schema,
          table: table,
          type: "DELETE",
          old_record: Jason.Fragment.new(old_record)
        })

      assert Emitter.emit_rows(
               %Postgrex.Result{columns: @result_columns, rows: [row]},
               nodes,
               tenant_metadata,
               rate,
               self()
             ) == 1

      assert_receive {^payload_size, %{size: size}, %{message_type: :postgres_changes}}
      assert size == :erlang.external_size({"DELETE", payload, ids})
      refute_receive {^payload_size, _, _}
    end
  end
end
