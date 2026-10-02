# Peep ships a shared conformance suite for `Peep.Storage` implementations.
#
# It is a plain script that reads `:test_storages` via `Application.compile_env/2` and is
# therefore compiled exactly once: `Code.require_file/2` is a no-op the second time around.
# Every custom storage must be listed here, in this one file — requiring the suite from more
# than one test file silently drops all but the first file's storages.
Application.put_env(:peep, :test_storages, [
  {Realtime.Monitoring.Peep.Partitioned, 3},
  {Realtime.Monitoring.Peep.Partitioned, 1},
  {Realtime.Monitoring.Peep.PartitionedTables, [tables: 4]},
  {Realtime.Monitoring.Peep.PartitionedTables, [tables: 4, routing_tag: :tenant_id]},
  {Realtime.Monitoring.Peep.PartitionedTables, [tables: 1]}
])

Code.require_file("../../../../deps/peep/test/shared/test_helpers.ex", __DIR__)
Code.require_file("../../../../deps/peep/test/shared/storage_test.exs", __DIR__)
