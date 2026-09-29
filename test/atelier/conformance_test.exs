defmodule Atelier.Runtime.Sagents.ConformanceTest do
  @moduledoc """
  This adapter against the contract every adapter is held to.

  The same suite `atelier_langchain` runs, which is the point: what the library
  needs from a runtime is one thing, and two adapters asserting it separately is
  how they come to differ.

  The model comes from `atelier_langchain` because Sagents runs a LangChain chain
  underneath — a fake LangChain model is a fake Sagents model, and a second one
  would be a second thing to keep in step.
  """

  use Atelier.Test.RuntimeConformance,
    runtime: Atelier.Runtime.Sagents,
    model: Atelier.Runtime.LangChain.TestModel
end
