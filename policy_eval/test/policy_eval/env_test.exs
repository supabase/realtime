defmodule PolicyEval.EnvTest do
  use ExUnit.Case, async: true

  alias PolicyEval.Env

  describe "new/2" do
    test "stores the settings and the row" do
      env = Env.new(%{"role" => "guest"}, %{"team" => {:text, "t"}})

      assert %Env{settings: %{"role" => "guest"}, row: %{"team" => {:text, "t"}}} = env
    end

    test "lowercases setting names, ASCII only" do
      env = Env.new(%{"App.Claims" => "{}", "APP.TEAM" => "t", "café.X" => "v", "CAFÉ.x" => "w"}, %{})

      assert env.settings == %{"app.claims" => "{}", "app.team" => "t", "café.x" => "v", "cafÉ.x" => "w"}
    end

    test "keeps nil, which stands for a reset setting" do
      assert Env.new(%{"app.user_id" => nil}, %{}).settings == %{"app.user_id" => nil}
    end

    test "the settings and the row are required maps" do
      # The wrong types are on purpose. A direct call with them is a compile warning, so this goes through
      # apply/3, which Elixir's type checker doesn't look into.
      assert_raise FunctionClauseError, fn -> apply(Env, :new, [[], %{}]) end
      assert_raise FunctionClauseError, fn -> apply(Env, :new, [%{}, nil]) end
    end
  end
end
