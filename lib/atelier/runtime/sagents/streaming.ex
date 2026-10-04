defmodule Atelier.Runtime.Sagents.Streaming do
  @moduledoc """
  The middleware that streams what a Sagents agent does, when the run asked
  for a stream.

  Sagents hands every middleware's `callbacks/1` to the chain it runs
  (`Sagents.Middleware.collect_callbacks/1`), so streaming is one more
  middleware rather than a second mechanism: added by `Atelier.Runtime.Sagents`
  when `:on_event` is given, and carrying the same callbacks the LangChain
  adapter adds to its chain (`Atelier.Runtime.LangChain.Streaming`). A host that
  builds an agent and executes it itself collects them the same way it collects
  capture's, so its agent streams too.

  Internal. The public API is `Atelier`.
  """

  @behaviour Sagents.Middleware

  alias Atelier.Runtime.LangChain.Streaming

  @impl true
  def init(opts), do: {:ok, %{on_event: Keyword.fetch!(opts, :on_event)}}

  @impl true
  def callbacks(%{on_event: on_event}) do
    case Streaming.chain_callbacks(on_event) do
      [callbacks] -> callbacks
      [] -> %{}
    end
  end
end
