:logger.add_primary_filter(
  :drop_snabbkaffe_trace_points,
  {fn
     %{level: :debug, msg: {:report, %{:"$kind" => _}}}, _extra -> :stop
     _event, _extra -> :ignore
   end, []}
)

Mox.defmock(Rollcall.MockTransport, for: Rollcall.Transport)

# The replay scenarios write traces for the model. `mise run replay` runs them.
ExUnit.start(exclude: [:replay])
