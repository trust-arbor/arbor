ExUnit.start()

# Test transport is explicit. The production library does not start a host bus.
{:ok, _started} = Application.ensure_all_started(:arbor_signals)
