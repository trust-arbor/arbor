# Candidate packages/arbor_scheduler/config/config.exs.
# No implicit host_spec/provider exists for standalone dev or prod.
import Config

if config_env() == :test do
  import_config "test.exs"
end
