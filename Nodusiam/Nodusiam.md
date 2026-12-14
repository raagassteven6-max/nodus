# Nodusiam
## Relational Intelligence Layer — Consolidated Architecture

**Document type:** Architecture direction and pre-implementation design  
**Project:** Nodus  
**Repository:** `raagassteven6-max/nodus`  
**Status:** Conceptually approved architecture; technical specification and implementation validation still required  
**Date:** 15 December 2026

**Authored: Steven R.**  
**Co-author: GPT-6 — Author reviewed.**

---

## 1. Executive summary

Nodusiam defines the consolidated architectural direction for Nodus's Relational Intelligence Layer (RIL).

The goal is to help Nodus understand not only what its sources contain, but how the knowledge fits together, how it changes, what remains uncertain, and what may be worth investigating. This includes identity, relationships, events, causality, time, systems, recurring patterns, progress, knowledge gaps, competing explanations, and cross-domain connections.

These capabilities are not to become a collection of independent intelligence engines. They are to emerge from a shared, layered architecture built on a small set of reusable knowledge structures, evidence lineage, controlled reasoning operations, and explicit governance.

Nodus is intended for many kinds of knowledge: technical project documentation, software architecture, personal projects, business records, research, historical material, creative writing, and other subjects. Story-world examples used during discussion are illustrative only; the architecture must remain domain-neutral.

**Core architectural proposition:** entities, claims, relationships, and evidence form the reusable knowledge foundation. More sophisticated capabilities—such as causality, patterns, systems, evolution, and synthesis—are produced by applying reusable reasoning operations to that foundation.

This is an AI-assisted intelligence architecture, not a new neural model. The database and deterministic code preserve structure, enforce boundaries, and maintain history. AI models interpret, compare, infer, and synthesize within those boundaries. RIL orchestrates the interaction and makes its results traceable and reviewable.

No application code, database schema, migrations, configuration, or deployment changes are authorized by this document.

## 2. Goals

RIL should:

1. Build structured, evidence-linked understanding from distributed Vault sources.
2. Recognize entities and their possible identity across changing names, descriptions, roles, and contexts.
3. Represent relationships as contextual, temporal, multi-perspective, and capable of changing.
4. Understand events, chronology, causes, contributing factors, and consequences.
5. Preserve historical context, changing terminology, source provenance, and the evolution of Nodus's own interpretations.
6. Discover indirect relationships, recurring patterns, and larger systems across multiple sources.
7. Recognize knowledge gaps, uncertainty, contradictions, outdated information, and dependencies.
8. Understand progress and maturity without confusing proposals, reports, implementation, tests, and verification.
9. Synthesize a coherent, revisable understanding of a project or subject from distributed documents.
10. Support local Workspace understanding and carefully governed cross-Workspace discovery.
11. Help Chat and Research Mode use the same intelligence capabilities directly while remaining separate experiences.
12. Operate progressively and economically, avoiding unnecessary continuous computation or enterprise-scale infrastructure.

## 3. Non-goals and explicit exclusions

The initial architecture does not require:

- A separate graph database.
- A new neural model or custom-trained reasoning model.
- An autonomous multi-agent network.
- A continuously running simulation of every possible consequence.
- A permanent database record for every hypothesis or speculative connection.
- A separate intelligence engine for every domain or capability.
- A replacement for the existing document ingestion, retrieval, embedding, or citation pipeline.
- Automatic merging of uncertain entities or relationships.
- Automatic promotion of research findings or inferred claims into established knowledge.
- Continuous investigation of every possible gap, pattern, or connection.

These exclusions are deliberate scope controls, not statements that such capabilities could never be considered later.

## 4. Architectural model

RIL is organized into five functional layers. Cross-layer governance applies to all five.

### Layer 1 — Evidence Foundation

The existing Nodus Vault and retrieval infrastructure remain the source foundation:

- Original documents and stored objects.
- Extracted text and document structure.
- Chunks and their source locations.
- Embeddings and keyword retrieval.
- Document and Workspace membership.
- Citation and source lineage.

RIL must reuse this foundation. It must not build a parallel RAG pipeline.

### Layer 2 — Structured Knowledge

This layer provides a small set of reusable knowledge primitives:

| Primitive | Purpose |
|---|---|
| Entity | An identifiable person, organization, place, object, concept, component, or other subject. |
| Claim | An assertion about an entity, event, relationship, state, or concept. |
| Relationship | A connection between entities, groups, events, concepts, or other relationships. |
| Evidence | A traceable reference to the source material supporting, qualifying, or challenging a claim or interpretation. |

These are conceptual primitives, not a finalized database schema. Their exact fields, cardinalities, normalization, indexing, and ownership rules must be established during technical specification.

The primitives should support source lineage, scope, temporal context, and lifecycle information where appropriate. Repeated information should not be copied into separate domain-specific structures without a demonstrated need.

### Layer 3 — Contextual and Temporal Intelligence

This layer interprets structured knowledge in context:

- Identity and attribute evolution.
- Relationship history and participant perspectives.
- Event chronology and temporal ordering.
- Multiple kinds of time: event time, recording time, observation or witness time, interpretation time, and revision time.
- Approximate, ranged, relative, unknown, and conflicting dates.
- Historical terminology and changing meanings.
- Source origin, authorship, purpose, proximity, limitations, transmission, translation, and revision.
- Historical validity versus current applicability.
- Relevance and significance to a current question or investigation.

It must not force exact dates, meanings, or certainty when the evidence does not support them.

### Layer 4 — Reasoning and Discovery

This layer applies reusable reasoning operations to the shared knowledge foundation:

- Candidate identity resolution.
- Relationship and multi-hop connection discovery.
- Event and causal-chain reconstruction.
- Direct causes, contributing factors, triggers, enabling conditions, influences, correlations, and consequences.
- Alternative and competing explanations.
- Knowledge-gap and contradiction analysis.
- Dependency and impact analysis.
- Evidence comparison and confidence reassessment.
- Cross-domain comparison and contextual concept recognition.

Reasoning results must preserve the chain from source evidence through intermediate steps to the proposed interpretation. Inferences must remain distinguishable from source-established claims.

### Layer 5 — Emergent Intelligence and Synthesis

This layer combines lower-layer capabilities to produce broader understanding:

- Reconstructing larger systems from distributed evidence.
- Identifying recurring patterns, cycles, tendencies, exceptions, and changes.
- Understanding system evolution and interactions.
- Tracking development, progress, decline, transformation, and historical consequences.
- Producing consolidated, evidence-linked understanding of a Workspace, project, or subject.
- Discovering potentially useful connections across domains and Workspaces.
- Prioritizing investigations and surfacing useful discoveries without overwhelming the user.

Patterns, systems, causal explanations, and broad syntheses should initially be derived interpretations, not separate permanent database subsystems. A result may be preserved as a reviewable knowledge record when there is a clear reason to retain it.

### Cross-layer governance

Governance is not a sixth reasoning layer. It is a set of rules and controls applied throughout RIL:

- Evidence provenance and citation lineage.
- User and Workspace access boundaries.
- Claim status and evidence classification.
- Approval and rejection history.
- Versioning and historical preservation.
- Conflict preservation.
- Dependency tracking and impact review.
- Forget and deletion behavior.
- Resource limits and investigation prioritization.

No higher layer may bypass these controls.

## 5. Consolidated intelligence capabilities

The following capability groups consolidate the agreed discussions. They are not separate engines or necessarily separate database tables.

### 5.1 Identity and entity evolution

An entity represents an identifiable subject whose names, titles, descriptions, attributes, roles, influence, and relationships may change.

RIL should:

- Recognize that multiple names or descriptions may refer to the same underlying subject.
- Preserve uncertain identity matches as candidates until approved.
- Track changes and earlier states rather than overwriting history.
- Distinguish documented identity from inferred identity.
- Support correction-impact review when an identity interpretation changes.

An entity can evolve, decline, transform, change role or allegiance, or cease to be relevant. Evolution is not assumed to be positive.

### 5.2 Relationship intelligence

Relationships are contextual knowledge in their own right. They can change, develop, weaken, end, or be reinterpreted.

RIL should:

- Represent connections between individuals, groups, organizations, places, events, concepts, and other relationships.
- Preserve relationship timelines, relevant events, and history.
- Preserve different participant and observer perspectives separately.
- Represent group and multi-entity relationships where useful.
- Discover indirect and multi-hop connections across sources.
- Show intermediate steps and evidence behind a proposed connection.
- Keep uncertain relationships as suggestions until approved.

A relationship's existence, meaning, and history must not be reduced to a single permanent label when the sources show change or disagreement.

### 5.3 Events, causality, and consequences

RIL should distinguish chronology from causality.

It should recognize and distinguish:

- Direct cause.
- Contributing factor.
- Trigger.
- Enabling condition.
- Influence.
- Correlation or association.
- Consequence.
- Counterfactual possibility.

A single outcome may have multiple contributing factors. Causes and consequences may be distributed across several sources. Consequences may be unintended, delayed, generational, or different for different affected entities.

Causal conclusions must show their evidence chain and uncertainty. Counterfactual explanations must remain explicitly speculative. Competing explanations must be preserved when evidence does not justify selecting one.

### 5.4 Temporal and historical intelligence

RIL should preserve multiple time dimensions rather than forcing every fact into one date.

It should:

- Distinguish when something happened from when it was recorded, witnessed, interpreted, or revised.
- Support exact dates only when justified, as well as ranges, approximate dates, relative chronology, unknown dates, and conflicts.
- Interpret terms, titles, roles, and institutions in their historical context.
- Distinguish contemporaneous descriptions from retrospective labels.
- Evaluate source reliability in relation to the particular claim and context.
- Preserve previous interpretations and the evidence on which they were based.

A source may be weak evidence for one question but valuable evidence for another. Source reliability must not be reduced to age, popularity, or source count alone.

### 5.5 Systems, patterns, and emergence

RIL should be able to reconstruct a larger system even when no single document describes it completely.

It should:

- Combine distributed knowledge about components, participants, institutions, processes, incentives, events, and interactions.
- Recognize recurring patterns, cycles, tendencies, and structural similarities across different entities or periods.
- Discover similarities even when sources do not explicitly compare the subjects.
- Identify exceptions, contradictions, disappearance, and changes in a pattern.
- Explain why a proposed pattern or system interpretation is supported.
- Distinguish structural similarity from proof of a shared cause or direct connection.

Repeated examples do not establish a universal law. Proposed system and pattern interpretations remain suggestions until approved.

### 5.6 Knowledge gaps, uncertainty, and progress

RIL should understand not only what is known, but what is missing, incomplete, unresolved, outdated, or insufficiently supported.

It should distinguish:

- Information absent from the available sources.
- Information that exists but has not yet been retrieved.
- Ambiguous information.
- Conflicting information.
- Outdated or potentially superseded information.
- An unanswered question.
- A missing link in a proposed explanation or documented process.

Absence of evidence is not automatically evidence that something never happened.

RIL should understand maturity and progress. Examples of useful states include proposed, approved, in progress, implemented, tested, verified, superseded, and abandoned. These are illustrative states, not a universal fixed lifecycle. Different domains may need different state vocabularies.

It must distinguish a report that work is complete from evidence that the work was completed, and from verification that it works as intended.

### 5.7 Contradiction interpretation and reconciliation

RIL should not treat every apparent contradiction as an error.

It should consider whether differences arise from:

- Actual incompatible claims.
- Different time periods or lifecycle stages.
- Different meanings or terminology.
- Different perspectives.
- Different scopes or definitions.
- Incomplete evidence.

Original claims must be preserved. RIL may suggest possible reconciliation and explain the supporting evidence, but must not silently rewrite source claims.

### 5.8 Knowledge validity, dependencies, and reassessment

RIL should distinguish current, historical, superseded, outdated, and uncertain knowledge.

A newer document does not automatically supersede an older one. RIL must establish what changed and which parts remain valid.

Knowledge dependencies should allow RIL to identify claims, interpretations, relationships, recommendations, and records that may be affected by a correction or new evidence.

A dependency flag means review may be needed; it does not prove that every dependent record is wrong.

New evidence may trigger reassessment of an existing interpretation, including one previously approved. The original approval and historical interpretation remain preserved. RIL may propose a review but cannot silently revoke approval or replace the conclusion.

### 5.9 Evidence strength and confidence

RIL should use explainable evidence classifications rather than arbitrary confidence percentages as its initial approach.

Illustrative classifications:

- Directly documented.
- Corroborated.
- Strongly inferred.
- Tentative.
- Unresolved.

These labels require precise technical definitions and should not be treated as a finalized scoring system yet.

Evidence strength must consider relevance, source quality, independence, provenance, contradictions, and the reasoning chain. More sources do not automatically mean stronger evidence.

Approval authorizes the user's chosen knowledge-management action; it does not transform an unsupported inference into independently verified fact.

### 5.10 Continuous knowledge synthesis

RIL should construct a coherent, revisable understanding of a project or subject from distributed documents.

For a technical project, synthesis might include:

- Original objectives and requirements.
- Architecture and decision history.
- Implementation progress.
- Problems and attempted solutions.
- Verified changes and unresolved defects.
- Dependencies and affected components.
- Current state and outstanding questions.

Synthesis must be evidence-linked, historically aware, uncertainty-aware, dependency-aware, and subject to approval controls.

It should use targeted updates and on-demand synthesis rather than regenerating an entire large knowledge picture after every upload.

### 5.11 Scope, semantics, and contextual learning

RIL should support:

- Vault-wide knowledge.
- Workspace-specific knowledge.
- Document-level source context.
- Suggested cross-Workspace connections.

A connection does not transfer ownership, merge records, or grant access to another Workspace. Workspace boundaries remain access-control boundaries.

RIL should interpret terms contextually, recognize possible equivalent concepts expressed using different terminology, and preserve ambiguity where equivalence is uncertain.

User corrections and definitions may apply at document, Workspace, or Vault scope. Their scope must be explicit. A project-specific definition must not silently become a global definition. Corrections should trigger targeted impact review rather than automatic rewriting of all existing knowledge.

### 5.12 Intent, relevance, and competing explanations

RIL should help interpret references such as "How far have we progressed?" or "What changed since last time?" using relevant conversation, Workspace, Vault, and historical context.

If the intended subject is ambiguous and cannot be resolved safely from context, the experience should ask for clarification.

For a given question or investigation, RIL should distinguish direct evidence, supporting context, indirect connections, historical context, and potentially interesting but currently irrelevant discoveries.

It should also construct and compare multiple plausible explanations, including evidence that supports or weakens each. Explanations may coexist rather than compete.

### 5.13 Investigation prioritization and resource awareness

RIL must not investigate every possible connection or unanswered question.

Prioritization should consider:

- Relevance to the user's current question or objective.
- Importance and potential impact.
- Evidence strength and uncertainty.
- Whether resolving the issue would materially improve existing understanding.
- Expected usefulness relative to computational cost.

Potential investigations can be treated as important, useful, interesting, or low-value speculation. The exact labels are interaction choices, not required database states.

Use bounded reasoning depth, targeted retrieval, and on-demand investigation. Do not run an endless hypothesis generator.

## 6. Domain neutrality

RIL must not be designed around creative writing or fictional worlds alone.

The same foundations should support different domains while allowing domain-aware interpretation.

Examples:

| Domain | Example of RIL understanding |
|---|---|
| Software and technical projects | Components, dependencies, design decisions, migrations, implementation, tests, releases, defects, and progress. |
| Business | Organizations, customers, products, operations, decisions, market changes, and outcomes. |
| Historical research | People, institutions, events, sources, perspectives, chronology, and historical interpretations. |
| Creative worldbuilding | Characters, places, organizations, events, lore, influence, and evolving fictional history. |
| Personal knowledge | Goals, decisions, plans, recurring themes, and changes over time. |

These domains share the same foundational primitives. Domain-specific vocabularies and interpretation rules should be introduced only where they materially improve understanding.

## 7. Separation of deterministic code and AI reasoning

RIL is not itself a neural network. Its intelligence is produced by the controlled interaction of data structures, deterministic software, retrieval, and AI models.

### Deterministic code and database responsibilities

- Preserve original sources and evidence references.
- Store structured records and their lifecycle.
- Enforce user ownership and Workspace permissions.
- Validate references and permitted state transitions.
- Preserve versions, approvals, rejections, and audit history.
- Track dependencies and identify affected records.
- Enforce Forget and deletion behavior.
- Bound operations and reject unauthorized writes.

### AI model responsibilities

- Interpret context and terminology.
- Propose entities, claims, and relationships.
- Compare sources and possible explanations.
- Discover candidate patterns and causal chains.
- Identify possible gaps and questions.
- Synthesize distributed evidence.
- Explain reasoning and uncertainty in human-readable form.

### RIL orchestration responsibilities

- Select the relevant retrieval scope.
- Retrieve evidence using existing Nodus infrastructure.
- Choose the appropriate reasoning operation and bounded depth.
- Provide structured evidence and context to the model.
- Validate model outputs against expected structure and permissions.
- Separate findings, hypotheses, and established knowledge.
- Present proposed changes for review.
- Persist only through authorized, auditable operations.

The model must not be treated as the authority for permissions, approval state, or database integrity.

## 8. Approval and evidence boundaries

The following boundaries apply throughout RIL:

1. Source-established claims, model interpretations, and hypotheses remain distinguishable.
2. Uncertain identity matches and connections are suggestions until approved.
3. Research findings remain separate from established knowledge until explicit promotion.
4. Users may approve individual findings or selected groups; a whole report must not be indiscriminately promoted.
5. Conflicting accounts remain preserved.
6. Corrections trigger dependency review and proposed realignment, not silent cascading edits.
7. A user's approval does not increase the independent evidentiary strength of a claim.
8. New evidence may trigger review of previously approved knowledge, but cannot silently revoke its approval.
9. Every retained interpretation should be traceable to its origin, evidence, and relevant approval history.

## 9. Chat and Research Mode integration

Chat and Research Mode are separate user experiences. Neither should be implemented as a mode that routes through the other.

Both should consume the shared RIL capabilities directly.

RIL provides common knowledge and reasoning services; each experience decides how to use and present them.

- Chat may use RIL to understand context, answer questions, explain progress, and surface relevant connections.
- Research Mode may use RIL to conduct bounded investigations, compare explanations, synthesize findings, and produce reviewable research artifacts.

The exact API contracts, orchestration sequence, persistence model, and UI behavior remain for the technical specification.

## 10. Reuse and implementation constraints

The current repository includes an existing Vault, document extraction and chunking pipeline, embeddings, keyword and vector retrieval, citation/source lineage, Workspace concepts, a Cloudflare AI/API Worker, and provider routing.

RIL should build on these capabilities rather than duplicate them.

Before implementation, the team must revalidate the current repository and deployed environment. In particular:

- Confirm the actual schema and migration state.
- Confirm the current RLS and ownership boundaries.
- Confirm Worker routes, deployment parity, and operational limits.
- Confirm current extraction, retrieval, citation, and deletion behavior.
- Resolve any known conversation-history/redaction integration issues before using conversation-derived knowledge as durable evidence.
- Validate that existing retrieval can supply the source context needed by RIL without weakening isolation.

Repository inspection alone does not establish live database or deployment state.

## 11. Progressive implementation strategy

The architecture is intentionally broader than the first implementation. Capabilities should be introduced progressively and validated against actual use.

A proposed implementation sequence is:

### Stage A — Foundation and contracts

- Revalidate the existing repository and live prerequisites.
- Define knowledge primitives and their source/scope references.
- Define provenance, lifecycle, approval, and deletion contracts.
- Define the shared RIL service boundary.
- Define testable invariants and security boundaries.

### Stage B — Basic structured knowledge

- Extract candidate entities, claims, and relationships from selected evidence.
- Preserve citations and source locations.
- Support review and approval.
- Implement scope isolation and Forget behavior.
- Avoid broad autonomous discovery at this stage.

### Stage C — Context and history

- Add temporal context, perspectives, terminology, validity, and version-aware interpretation.
- Support corrections, conflict preservation, and dependency review.
- Establish explainable evidence classifications.

### Stage D — Reusable reasoning operations

- Add candidate identity resolution, relationship discovery, gap analysis, causal reasoning, and competing explanations.
- Require evidence chains and bounded reasoning.
- Keep unapproved findings separate.

### Stage E — Synthesis and emergent capabilities

- Add project-level synthesis, progress understanding, pattern discovery, system reconstruction, and cross-Workspace suggestions.
- Introduce prioritization and on-demand deeper investigation.
- Integrate the shared RIL with Chat and Research Mode.

This sequence is a proposed delivery strategy, not authorization to begin implementation. Stage boundaries and exact acceptance tests must be finalized in the technical specification.

## 12. Required validation and acceptance criteria

The architecture should not be considered implementation-ready until the technical specification demonstrates how it will satisfy the following:

### Evidence and governance
- Every retained claim and interpretation has traceable provenance.
- Model-generated hypotheses cannot silently become established knowledge.
- Approval and rejection history is preserved.
- Workspace boundaries cannot be bypassed through discovered relationships.
- Forget and deletion behavior propagates correctly through derived knowledge and references.

### Temporal and historical integrity
- Earlier states and interpretations remain recoverable where retention policy permits.
- Unknown and approximate dates are representable.
- A newer source does not automatically supersede all older information.
- Conflicting claims and perspectives remain distinguishable.

### Reasoning integrity
- Multi-hop conclusions expose intermediate evidence and reasoning.
- Causal interpretations distinguish chronology, correlation, and causality.
- Competing explanations can coexist.
- Confidence classifications are explainable and revisable.
- New evidence can trigger targeted reassessment without silent modification.

### Practicality and resource control
- Routine ingestion does not trigger unbounded global reasoning.
- Expensive analysis is bounded and invoked when useful.
- Large syntheses can be updated incrementally or generated on demand.
- The initial system does not require a graph database or duplicated RAG infrastructure.

### Product integration
- Chat and Research Mode call shared RIL capabilities directly.
- Each experience retains its own interaction and workflow.
- The same knowledge and governance rules apply to both.

## 13. Open technical decisions

This document locks the conceptual architecture, not the implementation details. The technical specification must still settle:

- Exact primitive schemas and relationships.
- Whether and how to represent claims as first-class records.
- Source-span and citation reference strategy.
- Temporal and perspective representation.
- Lifecycle and approval state machines.
- Candidate deduplication and identity resolution rules.
- Dependency representation and impact traversal limits.
- Evidence classification definitions and reassessment triggers.
- Incremental synthesis and cache invalidation strategy.
- RIL service/API contracts and model output validation.
- Workspace and Vault access enforcement.
- Forget propagation and derived-record retention.
- Testing strategy, migration order, and rollback plan.

These decisions must be made against the actual repository and deployed environment, not assumed from this conceptual document.

## 14. Approval status

The consolidated RIL architecture described here has been conceptually approved in discussion on 15 December 2026.

That approval covers the architectural direction, shared primitives, five functional layers, cross-layer governance, domain neutrality, reuse of existing Nodus infrastructure, and the boundaries between deterministic code and AI-assisted reasoning.

It does **not** authorize schema changes, migrations, code changes, configuration changes, deployments, or automatic promotion of knowledge.

The next authorized planning activity is to produce and review a detailed technical specification, validate it against the repository and live prerequisites, and obtain explicit approval before implementation.

---

**End of document.**
