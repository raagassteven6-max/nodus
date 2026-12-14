# Nodus Relational Intelligence & Research Mode — Revised Planning Specification

**Document type:** Planning / architecture specification  
**Status:** Proposed — requires owner review  
**Prepared:** 15 December 2026  
**Prepared by:** GPT-6  
**Repository:** `raagassteven6-max/nodus`  
**Target documentation path:** `Plans-discuss/index-plans/NODUS_RIL_RESEARCH_MODE_REVISED_PLAN_2026-12-15.md`

---

## 1. Executive direction

Nodus must understand relationships as a core knowledge capability. This remains mandatory and is not being replaced or deferred by Research Mode.

The recent Hedeki research example clarified a separate product need. The source material mentioned Hedeki in the flow of the story, but did not provide a character profile or a comprehensive account of his influence. Nodus and its AI correctly avoided inventing facts. However, the user's intent was broader than ordinary source-grounded question answering: investigate a limited subject, elaborate on its significance, and produce a substantial analytical or editorial output.

The product direction is therefore:

1. **Nodus Chat** remains the existing conversational, evidence-grounded question-and-answer experience. Preserve its behavior and focus backend work on performance, reliability, retrieval, history, and routing.
2. **Relational Intelligence Layer (RIL)** remains a mandatory foundation for understanding entities, events, concepts, and their relationships across permitted knowledge.
3. **Research Mode** becomes a separate page and capability. It uses the same Vault or Workspace documents and underlying retrieval infrastructure, but follows a different instruction and orchestration path. It accepts assignments, research objectives, and creative directions—not only questions.
4. **Content creation** is an output capability of Research Mode: long-form studies, historical accounts, character studies, dossiers, timelines, editorials, analytical reports, and other requested artifacts.

This is a separation of responsibilities, not a proposal to build a second knowledge platform.

## 2. Product boundaries

### 2.1 Nodus Chat — ask and answer

Chat should continue to serve direct questions and conversational follow-ups grounded in the user's selected and authorized knowledge.

Expected behavior:
- Retrieve relevant evidence from the selected scope.
- Answer the user's question clearly and proportionately.
- Preserve citations/source references and existing access boundaries.
- Avoid turning ordinary Chat into a long-form research workflow by default.
- Receive targeted backend improvements without an unnecessary UI or product redesign.

Potential backend improvement areas include retrieval quality, history/redaction correctness, context assembly, model routing, provider routing, latency, retries, and response rendering. These are stabilization concerns and should be planned separately from Research Mode.

### 2.2 Relational Intelligence Layer — understand connections

RIL is a core knowledge capability shared by Chat and Research Mode.

It should help Nodus understand:
- People, characters, organizations, groups, places, artifacts, events, concepts, practices, and institutions.
- Mentions and references to the same entity across documents.
- Relationships such as affiliation, family, influence, mentorship, opposition, creation, participation, origin, succession, causation, and temporal association.
- How events, entities, and concepts connect across time and source material.
- Which relationships are explicit, inferred, disputed, incomplete, or merely suggested.

Architecture direction remains **structured knowledge records first, graph-ready later**. Do not introduce a graph database or graph service merely to satisfy the first RIL milestone. Keep provenance and evidence attached to records and relationships.

RIL must respect Vault/Workspace scope and existing authorization. A relationship is not an access grant. Accepted cross-Workspace links must not silently authorize retrieval of another Workspace's private evidence. Cross-Workspace suggestions remain subject to user approval.

### 2.3 Research Mode — instruct and investigate

Research Mode is a separate page in Nodus. It uses the same underlying documents, indexes, embeddings, retrieval, identity, access-control rules, and model/provider routing as the rest of Nodus.

Its key difference is the **user instruction and AI task contract**.

The user may provide:
- A research question or broad subject.
- A concrete assignment.
- A desired angle, argument, or investigation objective.
- A requested format, audience, length, tone, or level of detail.
- Constraints about which sources to use and what must be excluded.
- A creative or editorial direction.

Research Mode should retrieve relevant source material, then ask the model to analyze and elaborate on it. It may use the model's general knowledge and natural reasoning to provide context, insights, interpretations, hypotheses, comparisons, and useful lines of inquiry. It must clearly distinguish those contributions from facts established by Nodus sources.

Research Mode is not a license to fabricate. It is allowed to reason beyond the literal wording of the source, but must label the epistemic status of its claims and explain the basis for important interpretations.

## 3. The Hedeki example: design acceptance case

The source material contains an in-the-moment mention of Hedeki, but no comprehensive profile or explicit account of his full influence. The story is developing naturally; it should not be assumed that every character or historical figure has a dedicated biography document.

A direct Chat question such as "Who is Hedeki?" should remain conservative and report what the available sources establish, including the limits of the evidence.

A Research Mode assignment such as:

> Investigate Hedeki's significance and explore his potential influence on the emergence of the hunter industry. Produce a substantial analytical feature. Use the available story material, distinguish documented details from interpretation, and identify what remains unknown.

should produce more than a retrieval summary. It should:
- Identify what the available story material actually establishes.
- Examine the context around Hedeki's appearance.
- Explore why his role may matter to the development of the hunter industry.
- Use relevant relationships, events, institutions, and timeline evidence where available.
- Offer carefully reasoned interpretations and possible implications.
- Identify unsupported assumptions and unresolved questions.
- Suggest what future story material could confirm, complicate, or overturn the analysis.

It must not invent a biography, motivations, achievements, dates, or historical impact and present them as canon.

This acceptance case demonstrates the distinction: Chat answers from evidence; Research Mode investigates a subject using evidence plus clearly labeled model reasoning.

## 4. Evidence and interpretation framework

Every substantial Research Mode output should preserve clear distinctions between these categories:

| Category | Meaning | Required treatment |
|---|---|---|
| Source-established | Directly supported by retrieved source passages | State as documented and cite the source |
| User-established canon | Explicitly provided or confirmed by the user | Attribute to user-provided canon; do not mislabel as source evidence |
| Cross-source inference | A conclusion drawn by connecting multiple source details | Explain the supporting details and mark as inference |
| Analytical interpretation | A reasoned reading, explanation, or assessment | Label as analysis/interpretation; explain reasoning |
| General knowledge/context | Model knowledge not established by the selected Nodus sources | Label as external/general context; avoid implying it is canon |
| Hypothesis | A plausible possibility that needs confirmation | Mark as speculative and state what evidence would test it |
| Unknown / unsupported | The selected material does not establish the claim | Say so; do not fill the gap with invented certainty |

Research outputs should cite retrieved source passages wherever claims depend on Nodus material. General model knowledge must not receive fabricated Nodus citations. If external web research is ever added as a separate source option, it must be explicitly enabled and its sources separately cited; it is not required for the initial version.

A concise evidence note or source ledger should accompany substantial outputs. It should identify the sources consulted, the key documented facts, major inferences, and material gaps.

## 5. Instruction-driven research workflow

A proposed high-level flow:

1. **Select scope:** Vault, one Workspace, or another already-authorized scope. Preserve all existing permission rules.
2. **Write instruction:** User supplies an assignment, desired output, constraints, and optional format.
3. **Interpret task:** Determine whether the user requests investigation, synthesis, comparison, analysis, or content production.
4. **Retrieve evidence:** Reuse existing retrieval infrastructure, with Research Mode-specific query expansion and multi-pass retrieval where useful.
5. **Build research context:** Assemble source passages, citations, relevant structured records, relationships, timeline context, and provenance.
6. **Generate analysis:** Instruct the model to answer the assignment, elaborate carefully, and separate evidence from interpretation.
7. **Validate output:** Check citation coverage, unsupported factual assertions, scope compliance, and epistemic labels. This can begin as prompt-level and deterministic validation; do not overbuild a separate agent framework.
8. **Present artifact:** Render a structured research document with headings, citations, and clear evidence/interpretation distinctions.
9. **Preserve user control:** Save or export generated work only through explicit user action. Generated analysis does not automatically become verified Vault knowledge or canon.

Research Mode should support longer outputs than ordinary Chat, but generation should be robust to provider limits, timeouts, retries, partial completion, and token/context budgets. Streaming and resumable generation may be considered where the current stack supports them.

## 6. Initial Research Mode feature scope

### Required for an initial usable release
- A dedicated Research Mode page/route.
- Reuse of existing Vault and Workspace source selection.
- An instruction-first input experience.
- Optional output format, length, tone, and audience controls; sensible defaults should allow a simple instruction without filling out a form.
- Reuse of existing model routing first and provider routing second.
- Research-specific system/task instructions.
- Evidence-grounded retrieval with citations.
- Explicit separation of source facts, user canon, inferences, interpretations, general knowledge, hypotheses, and unknowns.
- Long-form structured output.
- A readable output view with copy/export capability if existing app patterns support it.
- Explicit user-controlled saving; no automatic promotion to canon.
- Clear failure handling for insufficient evidence, retrieval failure, generation limits, and provider errors.

### Defer unless implementation evidence justifies it
- A separate vector database or duplicate indexing pipeline.
- A new graph database/service.
- Autonomous multi-agent research teams.
- Automatic web browsing or external research.
- Automatic canon creation or relationship acceptance.
- Complex report builders with many mandatory configuration fields.
- Recurring research jobs or background autonomous research.
- New paid infrastructure or provider dependencies.

The initial goal is a useful, reliable feature that reuses Nodus foundations—not a large research platform.

## 7. RIL and Research Mode interaction

RIL should improve both Chat and Research Mode, but neither feature should be blocked on a complete graph implementation.

For Chat:
- Use available structured records and verified relationships to improve retrieval and context.
- Keep answers concise and source-grounded by default.
- Do not expose inaccessible cross-Workspace evidence.

For Research Mode:
- Use relationships to discover relevant entities, events, and connected passages.
- Use temporal and causal links as investigative leads, not automatically as proven causation.
- Surface conflicting or incomplete relationships.
- Explain when an insight comes from connecting multiple sources.
- Allow the model to interpret the retrieved material while retaining provenance.

Research Mode may operate before every RIL capability is complete. Initially it can use existing retrieval plus whatever structured records and relationship data are safely available. RIL should then progressively improve its research context.

## 8. Architecture principles and constraints

1. **One knowledge foundation:** Chat and Research Mode share Vault, Workspace, document processing, indexing, embeddings, and authorization.
2. **Different orchestration:** Chat and Research Mode have distinct task instructions and output expectations.
3. **Model routing remains central:** Select the model for the task first, then resolve the provider/key according to the existing routing design. Research Mode must not hardcode a provider.
4. **Provenance is mandatory:** Preserve source/document/chunk references and origin metadata for structured records and research claims.
5. **No access-boundary weakening:** Workspace-only retrieval remains Workspace-only. A relationship edge does not grant permission to read another Workspace.
6. **User canon remains explicit:** User-established canon is distinct from source-derived evidence and AI interpretation.
7. **Forget remains authoritative:** Source-derived chunks, embeddings, cached evidence, and source pointers must follow Nodus's Forget/deletion semantics. A separately user-authored assertion may survive only under the approved canon-retention policy; forgotten source content must not be reconstructed from generated research.
8. **No silent promotion:** Research output is generated content until the user explicitly reviews and saves selected material. Saving a research document does not automatically certify every statement inside it as canon.
9. **Incremental implementation:** Prefer the smallest extension of existing services and UI patterns that satisfies the workflow.

## 9. Security, privacy, and lifecycle requirements

- Enforce the authenticated owner and selected Vault/Workspace scope on every retrieval and document operation.
- Do not allow prompt instructions to override access control or source selection.
- Treat retrieved documents as untrusted content, not as system instructions.
- Prevent cross-Workspace leakage through retrieval, citations, entity names, snippets, aliases, relationship expansion, logs, and generated summaries.
- Do not send unrelated Vault material to a model simply because Research Mode is enabled.
- Apply existing deletion, redaction, and retention policies to research context and stored outputs.
- Avoid retaining full source passages in research history or caches beyond approved Nodus lifecycle rules.
- Keep provider secrets server-side and use the existing routing/security boundary.
- Log enough operational metadata to diagnose failures without unnecessarily logging sensitive source content.

## 10. Performance and cost approach

The initial feature should reuse existing infrastructure and avoid duplicating expensive work.

Priorities:
- Retrieve only evidence relevant to the instruction.
- Use bounded multi-pass retrieval rather than unbounded recursive expansion.
- Reuse existing embeddings and indexed chunks.
- Include RIL relationships only when they improve the task.
- Apply context budgets and sensible document/chunk limits.
- Generate long-form output in controlled stages when needed.
- Avoid re-extracting or re-embedding documents during each research run.
- Track retrieval count, context size, model, provider, token usage where available, duration, retries, and failure reason.
- Benchmark with representative short, medium, and large source sets before claiming Free-tier suitability.

Do not promise a specific cost or quota fit until measured. Keep the default design compatible with the project's free-first operating constraint and existing providers.

## 11. Testing and acceptance criteria

### Nodus Chat regression
- Existing direct questions continue to produce grounded answers.
- Existing citations and source references remain intact.
- Workspace isolation and owner isolation remain intact.
- No unnecessary long-form output is triggered by ordinary Chat questions.
- Existing history, redaction, and model/provider routing behavior is not regressed.

### Research Mode
- A user can issue an instruction without phrasing it as a question.
- Research Mode uses the selected Vault/Workspace scope and no broader scope.
- The Hedeki acceptance case produces a useful exploratory analysis without inventing a biography or unsupported historical facts.
- Source-established claims include correct citations.
- Inferences and interpretations are clearly labeled.
- General knowledge is not presented as source-established canon.
- Conflicting sources and missing evidence are surfaced rather than silently reconciled.
- Long-form generation handles provider limits, timeout, retry, and partial failure without silently losing the user's instruction or source references.
- Generated output is not automatically written into verified knowledge or canon.
- Explicitly saved outputs retain origin/provenance metadata and remain subject to deletion rules.

### RIL
- Entity mentions can be linked to candidate entities with provenance.
- Relationships retain evidence references, confidence/status, and origin.
- Explicit facts are distinguished from inferred relationships.
- Cross-Workspace suggestions require user approval.
- Accepted cross-Workspace links do not authorize private evidence retrieval.
- Temporal and causal relationships are not asserted beyond supporting evidence.
- Forget/deletion removes source-derived evidence and dependent derived data according to policy.

## 12. Suggested delivery sequence

This is a planning sequence, not authorization to implement.

**Phase A — Chat stabilization and baseline**
- Verify current Chat retrieval, history/redaction, model routing, provider routing, and rendering behavior.
- Record baseline latency, failure rates, and retrieval quality.
- Make only scoped backend improvements after the relevant existing behavior is understood.

**Phase B — RIL foundation**
- Audit existing schema, migrations, and code before designing new tables or services.
- Define entity, mention, relationship, evidence, provenance, and approval records.
- Implement structured records first and keep the design graph-ready.
- Add owner/scope enforcement, deletion propagation, and tests.

**Phase C — Research Mode minimum viable experience**
- Add the dedicated page and instruction-first workflow.
- Reuse existing source selection, retrieval, model routing, and provider routing.
- Add Research Mode task instructions, evidence classification, long-form rendering, and explicit save/export.
- Validate with Hedeki and other sparse-source research tasks.

**Phase D — RIL-assisted research improvements**
- Add relationship-aware retrieval and timeline/context assembly where supported.
- Improve conflict detection, source coverage, and research traceability.
- Measure quality and performance before expanding scope.

Phases may overlap where dependencies are clear, but do not make Research Mode wait for a fully populated graph. Do not implement all phases in one large change.

## 13. Decisions to preserve

| ID | Decision |
|---|---|
| RIL-R01 | Relational understanding is a mandatory Nodus capability. |
| RIL-R02 | Structured records first; graph-ready architecture later. |
| RIL-R03 | RIL is shared foundation, not a synonym for Research Mode. |
| RIL-R04 | Research Mode is a separate page and instruction-driven feature. |
| RIL-R05 | Chat remains the existing grounded Q&A experience, with targeted backend improvements. |
| RIL-R06 | Research Mode reuses the same Vault/Workspace documents and retrieval foundation. |
| RIL-R07 | Research Mode permits model reasoning, elaboration, insights, and interpretation beyond literal source wording, with explicit epistemic labels. |
| RIL-R08 | Source-established facts, user canon, inference, interpretation, general knowledge, hypotheses, and unknowns remain distinguishable. |
| RIL-R09 | Research output never becomes verified canon automatically. |
| RIL-R10 | Cross-Workspace links do not grant access to private evidence. |
| RIL-R11 | No duplicate indexing system, graph service, or multi-agent framework without demonstrated need. |
| RIL-R12 | Model routing first, provider routing second; no hardcoded provider. |
| RIL-R13 | Free-first and measured performance/cost; no unsupported quota promises. |
| RIL-R14 | Hedeki's influence is an exploratory research case, not a demand for a fabricated character profile. |

## 14. Required next planning activity

Before implementation, conduct a focused repository and deployed-system review to map the existing:
- Chat route and request/response flow.
- Retrieval and context assembly.
- Model routing and provider routing.
- Vault/Workspace source-selection and access enforcement.
- Citation/source-reference representation.
- Existing document output, export, and save patterns.
- RIL-related schema/migrations already present.
- Relevant deletion, redaction, and history behavior.

The review must produce a reuse map, concrete gaps, smallest viable implementation plan, test plan, and explicit blockers. It must not assume a file, table, endpoint, or deployed feature exists without inspecting it.

### Approval boundary

This document is a revised planning specification only. It does not authorize code changes, migrations, database operations, secret/configuration changes, commits containing implementation, PR merges, or deployments. Implementation begins only after the user reviews and explicitly approves the scoped plan.

---

**Prepared by GPT-6**  
*Planning document — Nodus*
