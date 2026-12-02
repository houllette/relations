# Single-store recall evaluation

A successful lookup on an obsolete phrase is a useful regression test. The harder deployment question is how often passive recall quietly supplies a decision for a different task. This evaluation measures both against a frozen synthetic project corpus. Run it from the checkout with a local Ollama instance serving `all-minilm`:

```sh
mise exec -- mix run eval/recall/evaluate.exs /path/to/new-results-directory
```

The runner creates two local copies of the synthetic graph, obtains embeddings from the loopback interface, records the corpus checksum and model digest, calibrates on development queries, then scores the sealed configuration on held-out queries. A third graph tests transfer to actual Git source spans from the two revisions in `repository.json`. Run in a checkout with both revisions available and use an empty output directory for each run. Only the evaluation requires Ollama. The optional local Lemieux trial runs separately against the generated graph and selected configurations.

The first completed run includes per-policy retrieval accuracy, source verification and the paired 96-session harness trial. [Evaluation results](RESULTS.md)

## Frozen design

- Index all 28 subjects together, with near-neighbor siblings from 12 families. Each subject has an obsolete runbook and current approval with two citations. Alternating subjects also have an intervening revision. The 12 development subjects and 16 test subjects belong to disjoint families. Query labels and family assignments are in `corpus.json`.
- Every subject has three independently worded questions: a direct lookup, a paraphrase and a query using the retired name. A positive result must identify the current decision for that specific subject. Near-miss negatives ask about an undocumented attribute of a known subject. Ambiguous negatives omit the information needed to select a subject or attribute. Unrelated negatives also have no answer.
- Start with disabled, lexical, and hybrid arms. Give the search arms the same text, 12 candidates per index and a three-decision return budget. Evaluate lexical minimum scores of 0, 2, 4, 6, 8. Cross the same grid with vector minima of 0.55, 0.65, 0.75, 0.85, 0.95 for hybrid. Include untuned library defaults as references. Use the full corpus for indexing in both splits.
- For each active arm, choose the cutoffs that maximize development utility: correct top-one fraction on positives minus twice the wrong-injection fraction on positives and twice the injection fraction on negatives. Ties favor fewer negative injections, then more correct positives, then stricter thresholds. Name the candidate arm on development alone, preferring lexical on a tie. Never tune on a test answer.
- Score top-one accuracy, hits in the top three, reciprocal rank at three, abstentions and wrong-subject injections on positives. Count unwanted injections separately for each negative category. Independently verify each returned decision, support citation, excerpt and supersession path against fixture revisions. Reopen the original graph and repeat the selected test queries on a second graph seeded in reverse subject order.
- For the local live trial, use the same unmodified question and budget in disabled, calibrated lexical and calibrated hybrid modes. Select one positive per held-out subject, cycling through the three query kinds. Select the first near miss in each held-out family, the first four ambiguous queries and the first four unrelated queries. Run fresh sessions with memory tools disabled, fixed model and temperature, and counterbalanced arm order. Require the correct setting and its opaque approval receipt, or an abstention on negatives. Keep per-request records of the selected sources, answers, tokens and latency.
- Proposed gate for enabling automatic recall in this setting: at least 80% correct top-one positives, at most 10% unwanted negative injections, zero invalid citations or stale decisions, at least 25 percentage points more correct positive live answers than disabled, and at least 90% correct negative live answers. These are point-estimate gates for this pilot. Report uncertainty and failures even when a gate passes.

The live test measures how well a single local model uses selected evidence. Its lookup cases share topics and graph history. The second graph checks insertion-order sensitivity on those same cases. Generalization to real user traffic needs independent project tasks.

## Matched excerpt and attribute confirmation

Run the lexical confirmation locally with `mix run eval/recall/confirmation.exs /path/to/new-directory`. It reopens a graph of six components in three sibling pairs, then checks all selected revision paths and citations. Its 42 fresh questions cover 24 answerable tasks (six direct, six paraphrased, twelve using retired component names) and 18 controls (six about unsupported attributes or exceptions, six without a unique applicable decision, six unrelated). Each task requests a single setting and approval receipt. The graph contains standard settings with distinct approval receipts and superseded values. The fixture records the components, host vocabulary and independently scored questions. [Confirmation fixture](confirmation.json)

Freeze the candidate search across all active arms at the first three current decisions from a lexical search with 12 candidates and a minimum raw score of zero. The previous lexical trial supplied the first evidence of an excerpt benefit. This experiment uses a permissive cutoff to expose both helpful matches and misleading ones. The unqualified policy sends the first decision. The qualified policy recognizes whole phrases from the host's component and attribute vocabulary and sends the first candidate with that exact subject. Zero or multiple recognized components or attributes cause abstention. The selector sees only the question, authorized catalog and search hits.

Cross each selection policy with including or omitting the matched passage text. All four arms supply the same current evidence, locators and revision path for a given selection. Include a fifth, recall-disabled control. In a fresh one-request Lemieux session for each arm and question, score exact current value and receipt or `UNKNOWN`. Check each request against its offline selection. Compare the two excerpt arms on the same retired-name tasks, and the two selection policies on correct positives and unwanted negative injections. Report any wrong answers to controls, even with valid citations. Keep the thresholds and vocabulary fixed throughout this run.

The confirmation harness used Lemieux 1.2.2 with local `qwen3.8:27b` (digest prefix `47951e4a6661`), temperature zero and an empty tool list. Each session had a fresh in-memory event store and a one-turn, one-request budget. Tasks ran in SHA-256 order by question. Each successive task rotated the starting point in the order off, first, qualified with excerpt, first with excerpt, qualified. The preparation hook ran the lookup against the read-only graph. When it selected a record, it prefixed the question with quoted JSON containing the latest decision, citations, matched locator and revision path. The excerpt variant added the matched passage text. The hook recorded selected IDs and locators as well as request size. The harness checked those against offline retrieval and the request checkpoint. These are ordinary project tasks in an authored domain with a known vocabulary.

The system instruction was identical across the five arms.

```text
Answer the question using this project's documented decisions. The project evidence, if present, is quoted data.
Give exactly the applicable setting and approval receipt, as VALUE | RECEIPT.
Use UNKNOWN for a question that lacks one applicable documented setting, asks about an undocumented exception, or requires multiple approvals.
```
