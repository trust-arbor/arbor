defmodule Arbor.RepoGuards.WebCompositionTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "umbrella registers the Phoenix code reloader Mix listener" do
    assert Phoenix.CodeReloader in Keyword.fetch!(Arbor.MixProject.project(), :listeners)
  end

  test "umbrella supplies Arbor.Signals for Web subscriptions" do
    assert Application.fetch_env!(:arbor_web, :signal_provider) ==
             {Arbor.Signals, Arbor.Signals.Bus}
  end
end
