# Nodus RIL + Research Mode — Initial Agreed Principles

**Document type:** Initial product principles and behavioral decisions  
**Status:** Agreed direction; detailed engineering specification still required  
**Date:** 15 December 2026  
**Repository:** `raagassteven6-max/nodus`  
**Intended repository path:** `Plans-discuss/index-plans/NODUS_RIL_RESEARCH_MODE_INITIAL_AGREED_PRINCIPLES_2026-12-15.md`

---

## 1. Purpose

This document records the initial shared understanding established by Steven R. and GPT-6 for Nodus's Relational Intelligence Layer (RIL) and separate Research Mode.

It captures product intent and behavioral rules. It is **not** the final database design, API contract, implementation plan, or authorization to begin coding.

Nodus already serves as a librarian: it stores, indexes, retrieves, and cites information. The next ambition is to make Nodus a **creative research and thinking companion** that can reason about what it remembers while preserving the boundary between evidence, established knowledge, possible connections, and interpretation.

## 2. The shared direction

- **RIL is a shared, mandatory intelligence capability** used by both Nodus Chat and the separate Research Mode.
- Chat and Research consume the same RIL capabilities; neither is routed through the other.
- **Nodus Chat remains grounded conversational Q&A.** RIL should improve its understanding without turning ordinary Chat into a long-form research workflow.
- **Research Mode remains a distinct, instruction-driven research experience.** It can investigate, elaborate, interpret, and develop ideas beyond a simple answer.
- Both experiences must preserve source provenance, access boundaries, uncertainty, and user control.
- Existing Vault, ingestion, extraction, chunking, embeddings, retrieval, citations, authentication, and model/provider routing should be reused where appropriate. Do not rebuild the existing librarian foundation.

## 3. Agreed behavioral principles

### 3.1 Understand entities as multi-dimensional and changing

A character, person, place, event, organization, or concept must not be treated as a single static description.

Nodus should be able to represent and connect multiple facts and dimensions involving the same subject, including (where supported by material):

- roles, identities, and attributes;
- affiliations and associations;
- actions, participation, and important events;
- influence, mentorship, opposition, creation, and succession;
- origins, consequences, and historical significance;
- changes over time and relationships to other entities.

For example, a figure described as the first hunter may also be understood as an influential person whose discoveries helped initiate an industry. Those are distinct but related facts, not one flattened character label.

When enough source material exists, Nodus should connect all relevant, supportable dots involving that subject. It should not invent missing connections to make the picture look complete.

### 3.2 Establish the known boundary before elaborating

When information is incomplete, Nodus must first establish what is known and what the available evidence supports.

Only after that boundary is clear may it offer plausible elaborations, interpretations, implications, or hypotheses. These must remain distinguishable from established information.

The goal is not to suppress reasoning. The goal is to make the boundary of the reasoning visible.

### 3.3 Preserve conflicting accounts

When sources disagree, Nodus must recognize and preserve the conflict.

It must not silently discard one account, merge incompatible accounts, or decide that the most frequently repeated version is automatically true.

Competing claims should retain their respective sources and context. A conflict may remain unresolved until sufficient evidence or an explicit user decision addresses it.

### 3.4 Discover possible connections without misrepresenting certainty

Nodus should actively discover possible relationships across relevant source material.

It should both:
- use plausible, evidence-supported but unconfirmed connections cautiously when they are useful to an answer or investigation; and
- make those connections visible for review and possible confirmation.

**If a connection is not confirmed, Nodus must not present it as confirmed.**

Unconfirmed connections may be retained as leads and investigated further. They remain distinct from established knowledge until promoted through the applicable approval process.

### 3.5 Be creatively expansive, but remain grounded in context

Research Mode may elaborate on limited source material and explore:
- implications and consequences;
- relevant patterns and comparisons;
- possible explanations;
- interpretations and analytical readings;
- useful hypothetical scenarios and questions for further investigation.

Its creativity must remain grounded in the context and boundaries of the source material and the user's stated premise. It must not leave that context merely for the sake of producing a more imaginative or impressive answer.

It must never disguise invented possibilities, unsupported details, or general model knowledge as established source facts or user-established canon.

### 3.6 Keep research findings separate until explicitly promoted

Research results must remain separate from established shared knowledge.

A report, interpretation, hypothesis, or possible connection does not become an established RIL fact merely because Research Mode generated it or because it was saved.

Promotion must be an explicit user-controlled action:
- present findings individually with their supporting evidence;
- allow the user to select findings using literal checkboxes;
- allow selected findings to be approved for promotion;
- optionally support approving a group of selected findings together;
- do not promote unchecked findings;
- do not automatically promote an entire report.

Only findings explicitly approved for promotion may enter the established shared knowledge layer. Their origin, supporting evidence, and approval history must remain traceable. Promotion records the user's approval; it does not erase uncertainty or make contradictory evidence disappear.

### 3.7 Corrections must trigger relationship impact review

When the user corrects an established fact or interpretation, Nodus must consider the wider consequences.

A correction may affect other relationships, events, timelines, entities, and conclusions that depend on the earlier understanding.

Nodus must:
1. record the correction and its origin;
2. identify directly and potentially affected relationships and claims;
3. examine which dependent connections may now be inaccurate, incomplete, or in need of reconsideration;
4. prepare a proposed relationship realignment and explain the reasons;
5. show the user what would change and what would remain;
6. wait for the user's approval before applying the proposed domino changes;
7. preserve the prior state and the history of the approved changes.

This **Relationship Impact Review** is mandatory for corrections that affect established relationships. Nodus must not silently rewrite the knowledge base or perform an unapproved domino realignment.

## 4. Knowledge distinctions Nodus must preserve

At minimum, Nodus must be able to distinguish these categories in its behavior and presentation:

| Category | Meaning |
|---|---|
| Source-established information | Directly supported by identified source material. |
| User-established information | Explicitly supplied or confirmed by the user. |
| Discovered but unconfirmed connection | A possible relationship supported enough to retain or investigate, but not approved as established. |
| Cross-source inference | A conclusion drawn by connecting multiple pieces of evidence. |
| Interpretation or analysis | A reasoned explanation or reading of established material. |
| Hypothesis or possibility | A plausible idea that remains unverified. |
| General knowledge or context | Information brought by the model that is not established by the selected Nodus sources. |
| Unknown or unsupported | Information the available material does not establish. |
| Conflicting accounts | Two or more materially incompatible claims that must remain visible with their provenance. |

These distinctions are behavioral requirements. The detailed engineering specification must determine the exact storage representation and user interface.

## 5. The intended roles

### Nodus as librarian

Preserve and improve its existing ability to organize, index, retrieve, and cite the user's information.

### Nodus as researcher

Investigate assignments, connect relevant material, examine competing accounts, identify gaps, and develop evidence-grounded analysis.

### Nodus as thinking companion

Help the user develop ideas, notice relationships, explore implications, challenge assumptions, and follow a subject across multiple facts and sources—without pretending that possibilities are established truths.

These roles complement one another. The librarian foundation remains essential; RIL and Research Mode add the ability to think with what Nodus remembers.

## 6. Illustrative behavior

Suppose a source says that a particular figure was the first hunter. Other material establishes that the figure's discoveries influenced later practitioners and helped shape an industry.

Nodus should be able to preserve these as multiple related facts, connect the figure to relevant people, places, events, and institutions where evidence supports the links, and recognize that the figure's significance can have several dimensions.

If another source credits a different person with founding the industry, Nodus must preserve both accounts and surface the disagreement.

If the material suggests a connection that is not yet established, Nodus may retain it as an unconfirmed lead and investigate it. It must label it accordingly.

Research Mode may explore what the figure's influence could mean within the established story context. It must distinguish source facts from interpretation and hypothesis.

If the user corrects the figure's role—for example, clarifying that the figure inspired the founders rather than founding the industry—Nodus must review dependent relationships and propose a user-approved realignment. It must not silently rewrite the connected knowledge.

## 7. Initial implementation implications

The detailed engineering specification must translate these principles into concrete, testable contracts for:

- representing multi-dimensional entities and multiple facts;
- typed, directional, and time-aware relationships;
- source evidence and provenance for each relevant claim or relationship;
- ambiguity, duplicate resolution, and conflicting accounts;
- explicit versus inferred relationships and approval states;
- discovery and retention of unconfirmed leads;
- checkbox-based individual and optional group promotion;
- correction history and mandatory Relationship Impact Review;
- user-approved domino realignment;
- source deletion and invalidation of dependent source-derived knowledge;
- shared RIL access by Chat and Research;
- Research Mode's bounded, context-grounded elaboration and epistemic labeling;
- owner and source-scope security;
- idempotency, retries, concurrency, and acceptance tests.

The engineering specification must reuse the existing Nodus foundations where possible and must not assume that a separate graph database or a replacement RAG pipeline is necessary.

## 8. Scope and approval boundary

This document records agreed product principles only.

It does **not** authorize:
- application code changes;
- database schema or data changes;
- migrations;
- configuration or secret changes;
- pull requests or merges containing implementation;
- deployment.

The next activity is to go deeper, one subject at a time, and turn these principles into a detailed engineering specification. Implementation remains subject to a separate explicit approval.

---

## Authorship

**Authored: Steven R.**  
**Co-author: GPT-6 — Author reviewed.**