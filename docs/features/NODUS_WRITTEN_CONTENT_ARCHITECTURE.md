# Nodus Written Content — Architecture and Implementation Direction

**Status:** Consolidated product and architecture direction for review  
**Date:** 2026-12-17  
**Repository:** `raagassteven6-max/nodus`  
**Owner signature:** Steven R.  
**Purpose:** Finalize the agreed Written Content feature direction before implementation. This is a design specification, not a claim that the feature is implemented, tested, or deployed.

---

## 1. Product Goal

Written Content is a Lab experience that turns knowledge in a selected Nodus Workspace into useful written output across multiple formats.

It should combine:
- The creativity and exploratory strength of generative models.
- The user's actual instructions and chosen writing format.
- Relevant evidence retrieved from the selected Workspace.
- Honest handling of factual claims, source limitations, and conflicting evidence.
- Source traceability so the user can inspect what informed the draft.

**Guiding principle: Creative freedom in expression. Intellectual honesty in factual claims.**

Unlike Chat and Research, which are source-strict and evidence-led, content creation can use sources as a foundation and inspiration without unnecessarily constraining style, framing, or creative development. It must not fabricate facts, statistics, quotations, events, citations, or source attribution. Formats requiring stricter factual rigor—such as academic writing and journalism—must retain that rigor.

## 2. Initial Content Types

The initial feature should support:
- Article
- Blog Post
- Academic Writing
- Report
- News / Journalism
- Custom Content

Each selected type receives only its own compact type-specific instructions, layered with the shared writing contract and the user's prompt. Do not inject every format's instruction set into every generation request.

Custom Content should adapt to the user's requested output rather than forcing it into a predefined template.

## 3. Workspace and Source Scope

- A Workspace must be selected before generation.
- Written Content retrieves knowledge from that Workspace only.
- Do not silently search the entire Vault or other Workspaces.
- Use existing Workspace-to-Vault document links and the current indexed source content.
- Workspaces are collections of source references, not duplicate file stores.
- Removing a source from a Workspace must not delete the Vault original.
- Clearly show the selected Workspace and source context in the generation experience.
- If the Workspace has little or no relevant evidence, explain the limitation instead of implying that the requested topic is well supported.

## 4. Zero-Additional-Cost Requirement

The architecture must be designed for **zero additional service or API cost**.

- Reuse Nodus's existing ingestion, extraction, chunking, embeddings, database, and retrieval infrastructure.
- Do not add a paid vector database, search service, reranking API, or required subscription.
- Prioritize existing free-tier provider/model options.
- Do not make paid models or paid services mandatory dependencies.
- Avoid unnecessary extra model calls; retrieval planning, rank fusion, deduplication, evidence selection, metadata handling, and basic sufficiency checks should be implemented in application/SQL logic where practical.
- Any optional model-based enhancement must use the existing manually selectable provider/model infrastructure and remain nonessential to the core workflow.
- Free-tier quotas and rate limits still apply. Zero additional cost does not mean unlimited generation or guaranteed provider availability.

## 5. Provider and Model Selection

Written Content must reuse the same provider and model selection system as Nodus Chat and Research.

- Manual provider selection.
- Manual model selection from the existing supported model lists, including free-tier models.
- Reuse existing provider integrations, server-side secret handling, account/key selection, routing, and error handling.
- Do not introduce a separate AI router or independent provider registry for Written Content.
- Do not silently auto-switch the user's chosen provider or model.
- Retrieval planning and evidence selection must be model-independent.
- The selected model receives the writing-specific generation contract, the original user prompt, and the assembled evidence context.

Provider/model controls should be consistent with Chat and Research, while the prompt and output options remain specific to the writing task.

## 6. Reuse Existing RAG; Add a Writing-Specific Pipeline

**Preferred architecture: Shared RAG infrastructure + Written Content Retrieval Planner + Evidence Context Builder + Writing Generator.**

Do not create a second ingestion/indexing pipeline, duplicate embeddings, separate vector store, or load every Workspace document wholesale into the prompt.

Reuse existing capabilities:
- Vault source records and Workspace membership
- Existing extraction and chunking
- Existing embeddings
- Existing Workspace-scoped semantic retrieval
- Existing keyword retrieval/fallback
- Existing document, chunk, page, heading, and source lineage metadata where available

Chat's retrieval and prompt behavior should remain unchanged. Written Content gets its own orchestration and context-building logic that calls shared retrieval primitives.

### 6.1 Writing Request Analyzer

Interpret:
- Selected Workspace
- Content type
- Original user prompt
- Desired length / output options
- Main subject and requested angles
- Evidence needs appropriate to the content type

Preserve the original user prompt verbatim as a generation input. Analysis may derive retrieval queries and coverage targets, but must not replace or rewrite the user's instruction.

### 6.2 Task-Aware Retrieval Planner

Generate a small, adaptive set of retrieval queries or evidence intents based on the prompt and selected content type.

Example for an article on remote-work productivity:
- Productivity outcomes and measurements
- Benefits and positive findings
- Challenges and limitations
- Employee and employer perspectives
- Relevant examples and background

Avoid fixed excessive query expansion. Use a bounded query count and stop expanding when the request is simple or the evidence pool is sufficient. Query decomposition should improve coverage without flooding retrieval with loosely related results.

### 6.3 Shared Hybrid Retrieval

Use existing Workspace-scoped vector and keyword retrieval.

- Semantic retrieval helps surface conceptually relevant passages.
- Keyword retrieval helps capture exact terms, names, phrases, and domain-specific vocabulary.
- Merge ranked results using Reciprocal Rank Fusion (RRF) or another lightweight, explainable rank-fusion method rather than blindly concatenating result lists.
- Keep retrieval implementation compatible with current SQL RPCs and Worker/backend boundaries.
- Do not assume live production behavior or deployed database state without verification.

### 6.4 Candidate Pool, Selection, and Reranking

Retrieve a broader candidate pool, then select a smaller evidence set for generation.

Selection should consider:
- Relevance to the user request and derived evidence intents
- Coverage across requested aspects
- Duplicate or overlapping passages
- Source and section diversity where it adds useful evidence
- Existing retrieval rank/score and available metadata
- Context/token budget
- Evidence usefulness and source traceability

Do not force diversity at the expense of relevance. A source may dominate when it contains the strongest or most complete evidence.

Initial implementation should use lightweight application logic, existing scores, metadata, and deduplication. Keep the design modular so a stronger reranker can be added only if evaluation demonstrates a meaningful gain. No paid or additional model-based reranker is required.

### 6.5 Adaptive Evidence Budget

Evidence quantity should adapt to complexity, content type, desired length, model context limits, and source availability—not use a single fixed quota for every request.

Initial engineering ranges may be used as tuning starting points, not hard requirements:
- Short/simple content: approximately 4–8 final passages
- Longer articles/reports: approximately 8–14 final passages
- Complex academic or multi-angle tasks: approximately 10–18 final passages

Estimate actual token use where possible. Reduce or summarize evidence when necessary without losing source IDs or key metadata. Avoid presenting these initial ranges as proven optimal until measured against real Workspace content.

### 6.6 Evidence Sufficiency and Coverage

Before generation, assess whether the selected evidence reasonably supports the requested task.

Possible outcomes:
- **Strong coverage:** proceed with a well-supported draft.
- **Partial coverage:** proceed while communicating meaningful limitations and avoiding unsupported certainty.
- **Weak coverage:** narrow the draft to what the Workspace supports or explain the evidence gap.
- **Conflicting evidence:** preserve and accurately represent the conflict; do not invent a resolution.
- **No relevant evidence:** clearly state that the selected Workspace does not provide adequate support.

Start with inexpensive rule-based checks using query coverage, retrieval relevance, and evidence diversity. An additional model call is not required for every request.

This check should not unnecessarily block creative writing. It should distinguish source-supported facts from creative interpretation, general framing, and unsupported claims.

## 7. Evidence-First Synthesis for Complex Tasks

Use adaptive generation depth:

- Short blog posts and straightforward articles may go directly from selected evidence to generation.
- Longer articles and reports may benefit from an intermediate evidence synthesis.
- Academic writing and complex journalism should use more structured evidence organization and stronger attribution checks.

When enabled, synthesis organizes retrieved evidence into:
- Main findings and facts
- Definitions and concepts
- Supporting examples
- Different perspectives
- Contradictions and limitations
- Relevant gaps

Then the writing generator produces the requested draft from the synthesis and traceable evidence.

Avoid mandatory extra model calls for simple requests. If synthesis requires a model call, use the user's manually selected provider/model and existing free-tier options; handle quota/rate-limit failures gracefully.

## 8. Generation Contract

Build the final generation context from clearly separated components:

1. Shared Written Content core instructions
2. Selected content-type instructions only
3. Original user prompt, preserved intact
4. Selected Workspace context and evidence
5. Output length/style/options
6. Grounding, uncertainty, and attribution rules appropriate to the selected format

The generator should:
- Use retrieved material as factual support and creative context.
- Never claim a fact is present in a source when it is not.
- Never fabricate source titles, citations, quotations, statistics, or events.
- Clearly qualify unsupported or uncertain factual claims.
- Preserve meaningful contradictions between sources.
- Follow the requested content format and style.
- Avoid needless repetition and generic filler.
- Keep factual rigor proportional to the content type and task.

Keep prompts compact for free-tier context limits. Do not send irrelevant format instructions or the entire Workspace corpus.

## 9. Source Traceability and Draft Record

Preserve the relationship between each generated draft and the evidence used to create it.

Each selected evidence passage should retain available metadata:
- Source/document ID and title
- Chunk ID
- Page, heading, or section where available
- Passage text or stable reference to it
- Retrieval intent/query that surfaced it
- Retrieval rank/score as useful diagnostic metadata

The draft record should retain:
- Selected Workspace ID
- Content type
- Original user prompt
- Provider/model selected
- Generated content
- Creation/update timestamps
- Source/chunk references used
- Relevant generation options and status

Use existing persistence patterns where appropriate, but do not assume an existing Chat-specific source table is automatically the correct draft schema. Inspect current schema and data lifecycle before implementation.

For Academic Writing and Reports, provide suitable citation/source markers where supported. For Articles and Blogs, a separate Sources Used panel may be more readable. Citation presence must not be treated as proof of claim support; citation verification should be evaluated separately.

## 10. Evaluation and Quality Gate

Before tuning advanced techniques, create a small evaluation set from real or representative Workspace documents and writing prompts.

Evaluate:
- Evidence recall: important source material was found
- Evidence precision: retrieved passages are relevant
- Coverage: requested aspects are addressed
- Faithfulness: factual claims are supported by evidence
- Citation support: references substantiate the claims they accompany
- Redundancy: selected evidence and output avoid unnecessary repetition
- Source diversity when useful
- Latency, token use, provider quota impact, and cost

Compare a baseline retrieval flow against query decomposition, rank fusion, and evidence selection. Keep techniques that demonstrate meaningful improvement without unacceptable cost, latency, or complexity.

Do not claim the pipeline is validated on live user Workspace data until such tests have actually been run.

## 11. Explicitly Deferred / Out of Scope for Initial Version

Do not add these without evidence and separate approval:
- New vector database or search subscription
- Duplicate ingestion/indexing/embedding pipeline
- Full Workspace document injection into every prompt
- GraphRAG or a new knowledge graph requirement
- Mandatory paid reranker or external ranking API
- Heavy LLM reranking on every generation
- Unbounded agentic retrieval loops
- Fixed large query expansion or passage quotas
- Mandatory extra model call for every evidence sufficiency check
- Silent provider/model switching
- Entire-Vault retrieval for Written Content
- Claims of guaranteed factual correctness based solely on citations

## 12. User Experience Direction

Written Content belongs in **Lab** and should retain the existing generation modal rather than replace it with a wizard.

The experience should include:
- Workspace selection/context
- Content type selection
- Provider and model selection, consistent with Chat and Research
- User prompt/instructions
- Desired length or supported output options
- Generate action
- Generated draft view with Copy, Export, and Regenerate where supported
- Sources Used / evidence lineage view
- Clear handling of loading, quota/rate-limit, weak-evidence, and generation-error states
- Draft/recent creation persistence when supported by the inspected schema and implementation plan

Do not invent UI controls or backend endpoints that have not been verified. Preserve working functionality and align the design with the current Nodus UI direction.

## 13. Implementation Sequence

1. Re-inspect current repository branch, UI, Worker routing, provider/model selector, Workspace retrieval RPCs, and persistence schema.
2. Define request, evidence, context, and draft/source-lineage data contracts.
3. Implement a separate Written Content orchestration path that reuses shared retrieval and provider infrastructure.
4. Add bounded task-aware query planning, hybrid rank fusion, deduplication, evidence selection, and basic sufficiency checks.
5. Implement compact core/type-specific generation instructions and adaptive direct-vs-synthesis behavior.
6. Add source lineage and draft persistence using verified schema and safe ownership/access controls.
7. Test retrieval, generation, scope isolation, source traceability, free-tier quota/error behavior, and mobile UI flow.
8. Evaluate against representative Workspace material, fix defects, and only then report readiness or deploy.

**Approval boundary:** This document consolidates the agreed direction. Implementation, schema changes, deployment, and release remain separate execution steps and must be verified against the current repository and live environment.

---

*Steven R.*
