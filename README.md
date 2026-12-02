# Relations

Relations gives Elixir applications reusable graph recipes for [Relate](https://relatedb.ai/). Record a tool result with `Relations.Evidence`, or use `Relations.Recall` to trace an older passage to a current decision and its sources. Use `Relations.Stores` when one application needs a local graph per workspace. The recipes run through the embedded [Relatex client](https://hex.pm/packages/relatex).

## Record a tool result

Add `{:relations, github: "houllette/relations"}` to your Mix dependencies. The native client comes from Hex. Its first build needs the tools and release archive described in the [Relatex installation instructions](https://github.com/houllette/relatex#install).

Start a directory-backed Relatex process under your application's supervisor. Give the directory a persistent location on the host.

```elixir
children = [{Relatex, database: "./agent-graph", name: MyApp.Graph}]
Supervisor.start_link(children, strategy: :one_for_one)
```

At the point where your tool returns, choose the arguments, output and metadata to persist. For example, a file reader might record this result.

```elixir
alias Relations.Evidence

entry = %Evidence{
  session_id: "run-17",
  call_id: "call-001",
  tool: "read",
  arguments: %{"path" => "sample.txt"},
  output: "specimen=4cf2",
  metadata: %{"trace_id" => "trace-8"}
}

{:ok, ^entry} = Evidence.record(MyApp.Graph, entry)
```

The tool name and IDs are nonempty UTF-8 strings. Output is UTF-8 text and may be empty. Arguments and metadata default to empty maps and accept nested JSON values with string keys. Set `status: :error` to keep the output from a failed call. Replaying the same entry is safe, including from concurrent processes sharing this database owner. If a session reuses a call ID with different content, recording returns `{:error, :conflict}` and preserves the original evidence.

## Recall it in a later session

A new process can use the same supervised name after the database reopens. Give an agent access to the session its host has selected. A session ID scopes a lookup within the graph; the calling application controls access.

```elixir
{:ok, entry} = Evidence.fetch(MyApp.Graph, "run-17", "call-001")
IO.puts(entry.output)

{:ok, [first]} = Evidence.recall(MyApp.Graph, "run-17", limit: 1)
{:ok, next_page} = Evidence.recall(MyApp.Graph, "run-17", after: first.call_id, limit: 1)
```

An exact lookup returns `:not_found` for an unknown call. Session recall returns an empty list when the page is exhausted. Pages sort by call ID in ascending string order, with an exclusive cursor, a default size of 50 and a maximum of 100. Each page reads the current graph. See the `Relations.Evidence` module documentation for the graph labels and properties you can query from your own application.

## Find the current decision from an older source

Install the recall schema in an authorized graph with `Relations.Recall.install(db)`. For hybrid search, pass `dimensions: 384` (or your embedder's output dimension) and use the same model for passage and query vectors. A graph is the authorization boundary for these operations. The caller chooses the store, immutable source revisions, locators and excerpts to retain.

```elixir
alias Relations.{Decision, Passage, Recall}

:ok = Recall.install(db)
ref = {"worker-guide", "rev-1", "lines 12–13"}
{:ok, _} = Passage.put(db, ref, {:text, "Exponential backoff uses profile amber."})
{:ok, _} = Decision.record(db, %Decision{id: "queue-v1", subject: "queue worker",
  text: "Use amber.", sources: [ref]})

review = {"release-review", "message-8", "body"}
{:ok, _} = Passage.put(db, review, {:uri, "urn:review:message-8", "Approved quartz."})
{:ok, _} = Decision.record(db, %Decision{id: "queue-v2", subject: "queue worker",
  text: "Use quartz.", sources: [review], supersedes: "queue-v1"})

{:ok, [hit]} = Recall.search(db, "backoff")
["queue-v1", "queue-v2"] = hit.path
"Use quartz." = hit.decision.text
```

`hit.match.text` preserves the wording that matched the query, including a retired term. `hd(hit.path)` identifies the decision revision it supported. Use `hit.citations` when citing the current decision. The per-method ranks and native scores explain the match. Use `Recall.subject/3` for exact lookup, `Decision.fetch/2` for an earlier decision, `Decision.dependents/3` to find decisions that directly cite a passage, and `Passage.fetch/2` to resolve its full retained text. Search options bound candidate counts, successor hops and excerpt lengths. Tune relevance thresholds with representative questions, including questions that should produce an empty result.

To cite existing tool output, pass `{:evidence, session_id, call_id}` to `Passage.put/4`. Pass a Relatex callback transaction handle to atomically record evidence, passages and a decision. A conflict aborts the callback. Run `mix run examples/source_backed_recall.exs` for a complete example with two sources, a correction and supplied vectors.

## Manage multiple workspaces

Mount one store manager in your application's supervision tree. Use a persistent
root directory dedicated to that manager. Workspace keys are nonempty UTF-8
strings of at most 127 bytes. The key is encoded as a directory name, so
separators in keys stay inside the root.

```elixir
children = [
  {Relations.Stores,
   name: MyApp.Workspaces,
   root: "/var/lib/my_app/graphs",
   max_open: 16,
   relatex_options: [statement_timeout: 5_000]}
]
```

After the application authorizes access to the workspace, pass its stable key
to `open/2`. Concurrent opens for that workspace share a Relatex owner.
Queries go directly to the returned owner. Workspaces use separate databases,
so two workspaces can use identical session and call IDs independently.

```elixir
{:ok, db} = Relations.Stores.open(MyApp.Workspaces, "project-42")
{:ok, entries} = Relations.Evidence.recall(db, "run-17", limit: 10)
```

At capacity, opening an additional workspace returns `{:error, :capacity}`.
Existing workspaces remain available. Once its users have finished,
`Relations.Stores.close(MyApp.Workspaces, "project-42")` frees a slot and
leaves the graph on disk. A later open recovers it. Reacquire the PID after an
owner restarts. The limit counts open stores; size the graphs and the host's
aggregate memory separately. The workspace capacity error comes from Relations.
For contention within one open store, set `relatex_options: [max_in_flight: 16]`
to bound outstanding operations on its default connection. Relatex returns a
retryable `Relatex.Overloaded` error when that connection reaches its limit.
Additional sessions opened with `Relatex.connect/2` have their own admission
limits. A statement timeout applies to engine execution.

## Who owns what?

| Component | Responsibility |
| --- | --- |
| Host application | Chooses the workspace boundary and persistent root, authenticates the caller, authorizes access before handing out a PID, and decides which tool data to retain. It runs the supervision tree and sets backup, restore, host recovery and overload policies. |
| Relations | Routes a workspace key to one supervised local owner and limits active workspaces. Its recipes define graph labels and relationships, validate inputs and specify behaviors such as evidence idempotence and conflict handling. |
| Relatex, the Elixir client | Opens the native database and owns its default connection and additional live sessions. It converts values and engine errors, controls per-connection admission, and runs batch and callback transactions. `relatex_options` configures the installed client for each workspace. |
| Relate, the embedded database engine | Executes Cypher and enforces constraints, isolation, commit and rollback. It owns the on-disk format, store locking, write-ahead log, checkpoints and crash recovery on the available storage. |

Persist facts a later process should recover and traverse, such as a session,
a tool call, its observation, and the relationship to a domain fact it supports.
Put related records in the same workspace when they need a shared transaction
or traversal. Keep owner PIDs, admission tickets, waiting callers and supervision
state in OTP, where they are rebuilt with each process lifetime. Keep credentials
and access decisions in the host application's authorization system.

Combining results across workspaces takes application code. Each open graph
must fit in RAM. The manager operates on one BEAM node; backups or replication
and failover across hosts require a separate deployment design. [Relate deployment limits](https://relatedb.ai/docs/concepts/where-relate-fits/)

### When to use Broadway

A direct tool call needs its query result or commit outcome. Relatex can bound
outstanding calls per open store. An event consumer receives a message from a source, records it, then
acknowledges delivery.
A host that ingests tool results from RabbitMQ, SQS or another supported source
can use Broadway for producer demand, batching and acknowledgements. Mount the
pipeline in the host's supervision tree and route authorized workspace keys
through `Relations.Stores`. [Broadway pipeline documentation](https://hexdocs.pm/broadway/Broadway.html)

Use stable session and call IDs from the source message. Treat a successful
`Evidence.record/2` as ready for acknowledgement. If the consumer dies after
the commit and the source redelivers, recording the same evidence succeeds
again. Send capacity and admission refusals through the source's bounded
retry policy. Conflicting content for an existing ID needs the host's failure
policy. Redelivery and durable buffering depend on the source and acknowledger.
Relations and Relatex can both be used directly without a Broadway dependency.

## Run the live Lemieux example

From this checkout, start Ollama with a tool-capable model installed, then run the example. It defaults to `qwen3.8:27b`. Set `RELATIONS_OLLAMA_MODEL` to select another installed tag.

```sh
elixir examples/lemieux_evidence.exs
```

The first agent reads a random specimen from a temporary file. The example records the tool result in one workspace, checks a second workspace for isolation, closes the first store and removes the source file. A second agent with a fresh transcript can only call the session-scoped recall tool. The script checks the reported specimen and its provenance against the original tool result. Lemieux is installed by the example and adds no runtime dependency to a consuming application.

## Development

Install the versions in `.tool-versions`, then run `mix deps.get` and `mix test`. The tests run against embedded Relate and work without a model. Run `mix precommit` for dependency audits, compilation, formatting, linting, documentation and tests. Run `MIX_ENV=test mix dialyzer` for type checking.

For local agent tooling, run `mix tidewave` to start the development MCP endpoint on loopback port 4028. Approve the project's `.mcp.json` in an interactive Claude Code session and use `/mcp` to check the connection.
