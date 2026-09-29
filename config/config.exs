import Config

# A library ships no configuration: a host's config is what runs it. This file
# exists for this package's own `mix test`, which needs a database — and, in the
# packages that run agents, a framework — of its own to stand in for a host.
if config_env() == :test, do: import_config("test.exs")
