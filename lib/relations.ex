defmodule Relations do
  @moduledoc """
  Reusable graph recipes for Elixir applications using Relate.

  Pass your application's Relatex database process to `Relations.Evidence` to
  record tool results and recall their provenance across agent sessions.
  Add `Relations.Stores` to your supervision tree to manage a bounded set of
  durable workspace databases on one BEAM node.
  """
end
