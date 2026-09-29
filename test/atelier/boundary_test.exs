defmodule Atelier.Runtime.Sagents.BoundaryTest do
  @moduledoc """
  The Sagents adapter against its own boundary.

  It depends on `atelier`, on `atelier_langchain` — Sagents is a layer on
  LangChain, so its messages are LangChain messages — and on Sagents itself.
  Not on the builder.
  """

  use Atelier.Test.Boundary,
    forbidden: [
      {~r/(?:alias|import|use)\s+Atelier\.Web\b/, "the builder's screens"},
      {~r/(?:alias|import|use)\s+Phoenix\.Component\b/, "Phoenix — an adapter has no screens"}
    ]
end
