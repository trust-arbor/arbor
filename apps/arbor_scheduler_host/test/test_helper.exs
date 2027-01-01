ExUnit.start(exclude: [:isolated_repo])

# Host integration keeps the established package-owned fixture topology.
# Core own-tests use their separate standalone composition without Signals.
{:ok, _} = Application.ensure_all_started(:arbor_capabilities)
:ok = Arbor.Security.TestBootstrap.start!()
:ok = Arbor.Signals.TestSupport.Runtime.restore_runtime_fixture()
:ok = Arbor.Trust.TestSupport.Runtime.restore_runtime_fixture()
