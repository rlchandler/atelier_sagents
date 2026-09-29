defmodule Atelier.TestRepo do
  @moduledoc """
  The repo this package's suite runs against. A host brings its own.

  One per repository, and deliberately not shipped with the test kit: a repo is
  a concrete thing an application owns, and `Atelier.Test.DataCase` asks
  `config :atelier, repo:` for it rather than naming one.
  """

  use Ecto.Repo, otp_app: :atelier, adapter: Ecto.Adapters.Postgres
end
