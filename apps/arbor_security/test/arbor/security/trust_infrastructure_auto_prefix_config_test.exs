defmodule Arbor.Security.TrustInfrastructureAutoPrefixConfigTest do
  use ExUnit.Case, async: false

  test "product config preserves the sole infrastructure-auto prefix" do
    assert Application.fetch_env!(:arbor_trust, :infrastructure_auto_prefixes) == [
             "arbor://agent/discover_tools"
           ]
  end
end
