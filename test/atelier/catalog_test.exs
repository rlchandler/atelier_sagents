defmodule Atelier.Sagents.CatalogTest do
  @moduledoc """
  The middleware this framework ships, under the short names a definition says.

  `Atelier.Middleware.Modules` merges a runtime's catalog with the host's own
  registry; this is the runtime half of that, and it is here because the modules
  it names are this framework's. The control plane asserts only that a name
  resolves to something.
  """

  use ExUnit.Case, async: false

  alias Atelier.Middleware.Modules

  setup do
    previous = Application.get_env(:atelier, :middleware)
    Application.delete_env(:atelier, :middleware)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:atelier, :middleware, previous),
        else: Application.delete_env(:atelier, :middleware)
    end)

    :ok
  end

  test "each short name resolves to this framework's module" do
    assert Modules.implementation("Summarization") == Sagents.Middleware.Summarization
    assert Modules.implementation("Observability") == Atelier.Runtime.Sagents.Observability
    assert Modules.implemented?("TodoList")

    # A full module name is not a middleware name. A definition that says one
    # names nothing, and the publish gate says so.
    refute Modules.implemented?("Sagents.Middleware.TodoList")
    assert "HumanInTheLoop" in Modules.implementations()
  end
end
