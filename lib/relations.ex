defmodule Relations do
  @moduledoc """
  Reusable graph recipes for Elixir applications using Relate.

  Pass your application's Relatex database process to `Relations.Evidence` to
  record tool results and recall their provenance across agent sessions.
  Use `Relations.Passage`, `Relations.Decision` and `Relations.Recall` to cite
  sources, revise decisions and find the current answer from an older passage.
  Add `Relations.Stores` to your supervision tree to manage a bounded set of
  durable workspace databases on one BEAM node.
  """
  @typedoc "An application-authorized Relatex owner or a handle from its transaction callback."
  @type db :: GenServer.server() | Relatex.Transaction.t()

  @typedoc "A recipe validation, graph consistency or native database error."
  @type error ::
          :conflict
          | :ambiguous_record
          | :missing_source
          | :missing_evidence
          | :schema_not_installed
          | :invalid_stored_evidence
          | {:invalid, atom()}
          | Relatex.Error.t()
end
