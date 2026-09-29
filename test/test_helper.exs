# Which framework this suite's host has. Set here rather than in `config/`
# because a runtime is a host's choice, and this file is where this package
# says which host it is standing in for.
# This package *is* the adapter, so its suite runs the real one.
Application.put_env(:atelier, :runtime, Atelier.Runtime.Sagents)

# The adapter's suite runs real definitions through a real runtime, so it needs
# the same repo and seed the control plane's suite uses.
:ok = Atelier.Test.Tree.start()

Ecto.Adapters.SQL.Sandbox.mode(Atelier.TestRepo, :manual)

ExUnit.start()
