# Relations

Relations is an Elixir library for reusable graph recipes. The first backend is Relate, embedded through [Relatex](https://hex.pm/packages/relatex). An application owns the database through its supervision tree and will be able to use recipes against that database. The first planned recipe is recording and recalling tool-call evidence.

## Getting started

This checkout provides the Mix library, its Relatex dependency and an integration test. The test opens an in-memory graph, binds Cypher parameters, creates an edge and reads it back through a traversal.

Install the Elixir and Erlang versions pinned in `.tool-versions`. The first compile uses Relatex's native build and needs a C compiler, make, OTP headers and the Relate release archive for your platform. [Relatex installation](https://github.com/houllette/relatex#install)

```sh
git clone https://github.com/houllette/relations.git
cd relations
mix deps.get
mix test
```

## Development

Run `mix precommit` for dependency audits, compilation, formatting, linting, API documentation and tests. Run `MIX_ENV=test mix dialyzer` for type checking.

For local agent tooling, run `mix tidewave` to start the development MCP endpoint on loopback port 4028. Approve the project's `.mcp.json` in an interactive Claude Code session and use `/mcp` to check the connection while the server is running.
