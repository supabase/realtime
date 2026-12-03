defmodule RealtimeWeb.Plugs.Parsers.JSONTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias RealtimeWeb.Plugs.Parsers.JSON

  defp parse(body) do
    opts = JSON.init(json_decoder: Jason)
    JSON.parse(conn(:post, "/", body), "application", "json", %{}, opts)
  end

  test "keeps an object as params and as the decoded body" do
    assert {:ok, %{"a" => 1}, conn} = parse(~s({"a":1}))
    assert conn.private.realtime_json_body == %{"a" => 1}
  end

  test "nests a value that is not an object under _json, like Plug.Parsers.JSON" do
    for {body, value} <- [{"[1,2]", [1, 2]}, {~s("x"), "x"}, {"1", 1}, {"false", false}, {"null", nil}] do
      assert {:ok, %{"_json" => ^value}, conn} = parse(body)
      assert Map.fetch!(conn.private, :realtime_json_body) == value
    end
  end

  test "tells an object with a _json key apart from a value that is not an object" do
    assert {:ok, %{"_json" => [1]}, object} = parse(~s({"_json":[1]}))
    assert {:ok, %{"_json" => [1]}, array} = parse("[1]")

    assert object.private.realtime_json_body == %{"_json" => [1]}
    assert array.private.realtime_json_body == [1]
  end

  test "an empty body gives an empty object" do
    assert {:ok, params, conn} = parse("")
    assert params == %{}
    assert conn.private.realtime_json_body == %{}
  end

  test "raises Plug.Parsers.ParseError on invalid JSON" do
    assert_raise Plug.Parsers.ParseError, fn -> parse("{not json") end
  end

  test "passes on other content types" do
    conn = conn(:post, "/", "x")
    assert {:next, ^conn} = JSON.parse(conn, "text", "plain", %{}, JSON.init(json_decoder: Jason))
  end
end
