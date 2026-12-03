defmodule RealtimeWeb.Plugs.Parsers.JSON do
  @moduledoc """
  `Plug.Parsers.JSON` that also keeps the decoded body as it was sent.

  `Plug.Parsers.JSON` puts a body that is not a JSON object under a `"_json"` key. After that, the array
  `[1]` and the object `{"_json": [1]}` give the same params. This parser puts the decoded value in
  `conn.private[:realtime_json_body]` so that a controller can tell them apart. The params are the same
  as the params from `Plug.Parsers.JSON`.

  An empty body gives `%{}`, both as params and as `:realtime_json_body`.

  Supports the same options as `Plug.Parsers.JSON`, except `:nest_all_json`.
  """

  @behaviour Plug.Parsers

  @impl true
  def init(opts), do: opts |> Keyword.put(:nest_all_json, true) |> Plug.Parsers.JSON.init()

  @impl true
  def parse(conn, type, subtype, headers, opts) do
    case Plug.Parsers.JSON.parse(conn, type, subtype, headers, opts) do
      # With :nest_all_json, a body is always under "_json". Only an empty body gives %{}.
      {:ok, params, conn} ->
        value = Map.get(params, "_json", %{})
        conn = Plug.Conn.put_private(conn, :realtime_json_body, value)
        params = if is_map(value), do: value, else: %{"_json" => value}
        {:ok, params, conn}

      other ->
        other
    end
  end
end
