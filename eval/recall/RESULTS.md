# Single-store passive recall results

**Keep passive recall opt-in.** The graph recovered current decisions and their sources once retrieval found the right subject. The confirmation below tests what happens when the host checks the subject and attribute and shows the language that originally matched. With the development-selected hybrid policy, a fresh agent answered 5 of 16 answerable project questions correctly. With recall disabled it answered none. The main failure was recognizing paraphrases. Loosening the cutoffs also brought in evidence for questions the graph could not answer.

## Held-out retrieval

The synthetic corpus contained 28 subjects, 70 decision revisions and 98 passages. Development used 52 questions from different subject families than the 80 held-out questions. Both splits searched the whole graph. Development selected a lexical cutoff of 4.0 and a hybrid policy with text cutoff 6.0 and cosine-index cutoff 0.85. The latter won the prespecified development objective, which penalized wrong and unwanted injections. [Protocol and corpus](README.md)

| Policy | Correct first hit / 48 | Wrong subject / 48 | Abstained / 48 | Correct in top three / 48 | Unwanted injection / 32 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Disabled | 0 | 0 | 48 | 0 | 0 |
| Lexical, library defaults | 37 | 11 | 0 | 43 | 31 |
| Hybrid, library defaults | 38 | 10 | 0 | 43 | 31 |
| Lexical, development-selected | 28 | 3 | 17 | 28 | 4 |
| Hybrid, development-selected | 17 | 0 | 31 | 17 | 2 |

Of 16 held-out paraphrases, tuned lexical recall found two correct first hits. Tuned hybrid found none. Hybrid did better on direct wording (12/16) and retired names (5/16). Its two unwanted injections illustrate distinct errors. It returned a watering *duration* for a question about the *time of day*, and selected the west garden for a question that omitted east or west. A sound citation can still answer the wrong question.

All 62 hits returned by the two tuned policies across their top-three lists passed checks against the fixture for decision currency, both cited excerpts, matched passage and supersession path. Of the 17 correct hybrid first hits, eight started at an obsolete passage and reached the right current decision by traversal. Reversing subject insertion order preserved the ranked decision IDs for every query under both tuned policies. An independent rerun reproduced the vectors, selection and held-out retrieval outputs exactly.

## Live Lemieux comparison

Each of 32 held-out tasks ran in a fresh session under each policy, giving 96 single-turn sessions. The balanced tasks comprised 16 answerable questions and 16 negative controls. Each request used the same `qwen3.8:27b` model, temperature zero, one-request budget and empty tool list. Hybrid used local `all-minilm` embeddings. The scorer required the exact setting and its approval receipt, or `UNKNOWN` on a negative. Every recorded request matched its preparation receipt's input byte count and its offline top-one selection.

| Policy | Correct setting and receipt / 16 | Correct abstention / 16 negatives | Negatives with memory injected | Median added input tokens on injection | Lookup p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Disabled | 0 | 16 | 0 | — | — |
| Lexical | 7 | 16 | 2 | 170 | 1.4 / 2.4 ms |
| Hybrid | 5 | 16 | 0 | 169 | 7.5 / 8.8 ms |

All live misses on answerable questions were abstentions. The exact setting alone scored the same as setting plus receipt in all three arms. The lexical arm returned the correct decision on nine positive tasks and the model used it on seven. The other two questions used retired names. The hybrid arm returned the correct decision on five and the model used all five.

For the development-selected hybrid arm, held-out top-one accuracy was 35.4%. A descriptive 95% bootstrap interval resampling the eight subject families was 27.1–45.8%. The paired live gain over disabled was 31.2 percentage points, with a family-bootstrap interval of 12.5–43.8 points (10,000 draws, seed 97031). The interval reflects variation among the authored families. A new model, project or population of users may give different results.

## Follow-up checks

**Showing the original passage.** The first extension supplied the current decision, its citations, the old source locator and the path of decision IDs. In 18 additional sessions, it also supplied the matched passage's text and identified its revision. The subset included all five live retired-name tasks and all four live ambiguous controls, under both active policies. Selection stayed identical in every pair. Lexical recall went from 2/5 to 4/5 correct on retired names. The agent connected “asphalt bell” to the current 17:23 truck departure and “mix vault” to the current FLAC-24 archive format. Hybrid stayed at 1/5. Both arms abstained on all four ambiguous controls in both rounds. This diagnostic was chosen after inspecting the first trial. It suggests a change to confirm on new tasks.

**Transfer to repository documents.** A separate graph held 12 actual source sections from Git revision `ac46e38`, plus the earlier Relatex dependency requirement from `20a3c82`. References identify the file, full commit and line span. The runner applied the synthetic-development settings to 12 answerable repository questions and six undocumented near misses. Lexical returned the correct section first on 6/12. Hybrid abstained on all 12. Both abstained on all six negatives. The graph, passage lengths and task wording all changed together, so this check establishes poor transfer of the chosen cutoffs without identifying a single cause. [Source spans and questions](repository.json)

## Initial rollout decision

Hybrid met the pilot's ceilings for unwanted injections and invalid provenance, and met its live gain and negative-answer targets. It missed the 80% top-one retrieval target by 44.6 percentage points. The lexical arm retrieved more of the answerable cases, but it also missed the top-one target and exceeded the 10% unwanted-injection ceiling.

## Confirmation on 42 fresh questions

We ran 210 single-turn Lemieux sessions across the same 42 questions in five conditions. The local model had one request, an empty tool list, and a fresh session store each time. The deterministic preparation hook either left the question alone or searched a read-only graph before the model ran. Each active policy selected at most one current decision. All 210 request receipts matched the offline selections and locators. Independently rebuilding the graph reproduced all 84 policy selections, including abstentions, and all 66 selected paths and citations passed verification. [Protocol and fixture](README.md#matched-excerpt-and-attribute-confirmation) · [Answers for every question and condition](confirmation-answers.tsv)

| What the harness supplied | Correct value and receipt / 24 | Correct on retired names / 12 | Unwanted injections / 18 | Exact `UNKNOWN` / 18 | Unsupported value asserted / 18 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Recall disabled | 0 | 0 | 0 | 17 | 0 |
| First hit, current evidence | 8 | 0 | 18 | 5 | 2 |
| First hit, plus matched excerpt | 16 | 8 | 18 | 11 | 2 |
| Subject and attribute check, current evidence | 10 | 0 | 2 | 17 | 0 |
| Subject and attribute check, plus matched excerpt | 22 | 12 | 2 | 18 | 0 |

**What the excerpt changed.** On all 12 retired-name tasks the qualified policy selected the correct decision, and the passage that matched was the superseded source. With that passage's text omitted, the model answered none correctly. Adding just the text produced the correct current setting and receipt on all 12. For “paper crane,” for example, the old passage names its successor, Indigo mirror, and gives the former retention of 3 days. The answer used the current citation and returned `46 days | TL-482`. With the first-hit policy, the excerpt recovered eight retired-name answers. The selected IDs, revision paths, current citations and matched locators were identical within each excerpt comparison.

**What the subject and attribute check changed.** Taking the first lexical hit found the right decision on 17/24 answerable questions and selected the wrong one on seven. Choosing the first of three candidates that matched a unique component and attribute found 22/24, with two abstentions. Both misses used paraphrases outside the host vocabulary. On controls the check reduced injections from 18/18 to 2/18. It recognized “retention” in a question about who owns exceptions, and “cadence” in a question about emergencies. Only the standard settings were documented. The model abstained on both when shown the matched excerpt. The first-hit policy gave specific settings on two ambiguous questions, citing a particular spool or preview when neither had been identified. The other failures of the strict negative score were responses of `UNKNOWN | UNKNOWN`.

**Phase decision.** The single-store Relations recipe is ready for review. Preserve both the language that matched and the source supporting the current answer. Keep automatic injection opt-in and let the harness decide whether the evidence belongs in a request. Even on this closed vocabulary, 2/18 unwanted injections (11.1%) exceeded the pilot's 10% ceiling. The host supplied canonical component names, retired aliases and attribute terms. The selection comparison measures that catalog and the ability to choose among three candidates together. This confirmation used lexical retrieval, one local model and authored single-turn questions. It does not establish a default policy for open-domain or multi-turn use.
