# Nodus Frontend UI Direction

**Status:** Product direction for review  
**Date:** 2026-12-17  
**Scope:** Frontend navigation, Vault and Workspace organization, Chat scope, and Lab/content-creation experience  
**Purpose:** Consolidate the UI decisions discussed so far into one reviewable document. This is a direction/specification, not a claim that the features are implemented.

---

## 1. Product Experience

Nodus should feel like a simple, capable, phone-first personal knowledge system—not a generic dashboard or a collection of disconnected tools.

The interface should:
- Prioritize a clear mobile experience while remaining comfortable on desktop.
- Keep the main destinations easy to reach and understandable.
- Reveal detail when needed instead of overwhelming the user with diagnostics and controls.
- Preserve the distinction between original Vault sources, Workspace context, conversations, grounded research, and creative output.
- Reuse existing working functionality and contracts wherever possible; redesign the experience without inventing backend capabilities.

### Product modes

- **Chat — Ask your knowledge.** Source-strict, grounded conversation and follow-up.
- **Research — Investigate your knowledge.** Source-strict, evidence-led analysis.
- **Lab — Create something from your knowledge.** Creative and exploratory generation, with factual integrity.

The guiding principle for Lab is:

> **Creative freedom in expression. Intellectual honesty in factual claims.**

Chat and Research are grounded in sources. Content creation is the mode where a model can use its natural exploratory and creative abilities—across content types—without fabricating facts, statistics, quotations, events, citations, or source attribution. Sources inform and enrich the work; they should not unnecessarily cage its expression. Where a format requires factual rigor (for example, academic or journalism-style content), that rigor still applies.

---

## 2. Primary Navigation

Use a simple main tab bar in this exact order:

1. **Vault**
2. **Chat**
3. **Lab**

Chat is the middle tab and the default landing destination after login.

The top-level navigation should stay focused on these three product areas. Avoid turning the main navigation into a long list of tools or settings.

---

## 3. Vault

Vault is the master library of all original sources. It contains two clear destinations:

- **Sources**
- **Workspaces**

### 3.1 Sources

Sources is the canonical collection of every uploaded or stored document. All upload functionality belongs here; do not create a second competing document library inside Workspaces.

The list should be compact, readable, and easy to scan on a phone. Each document row can show useful at-a-glance information such as:
- File/document name
- Format or file type
- Date added
- Processing state: **Ready**, **Processing**, or **Failed**
- Other concise metadata where it helps users identify or manage the source

Avoid letting long filenames or metadata break the layout. Use truncation or a compact secondary line where appropriate.

### 3.2 Source detail

Tapping a source opens a focused detail view with:
- Document identity and important metadata
- Processing state and a clear status explanation
- Content preview when supported
- Workspace memberships, where supported
- Relevant source actions, presented clearly and safely

Keep technical diagnostics secondary. The default view should help the user understand the document and its current state, not expose every internal processing detail.

### 3.3 Workspaces

Workspaces are focused project or topic environments built from references to Vault sources—not separate file stores.

The Workspaces page should:
- Display Workspaces as clear, compact cards.
- Place a prominent **Create Workspace** action near the top.
- Let the user name a Workspace and select existing Vault documents.
- Allow an empty Workspace to be created; sources can be added later.
- Avoid duplicate upload/library functionality within Workspace creation.

A Vault source may belong to multiple Workspaces. Removing a source from a Workspace removes only that membership; it must not delete the original Vault document. Vault deletion/Forget remains a distinct, explicit operation.

---

## 4. Chat

Chat is the primary conversation experience and should remain quick to enter, comfortable to use, and clear about the knowledge scope in effect.

### 4.1 Scope selector

A scope selector controls the visible conversation history and the context for new conversations. It should support:
- **Entire Vault**
- **No Knowledge**
- Named Workspaces

Example: selecting **GateBBreaker Workspace** filters the conversation list to conversations associated with that Workspace and opens or starts conversations in that Workspace context.

### 4.2 Scope behavior

- The selected scope determines the context for a new conversation.
- The conversation list reflects the selected scope.
- Switching scope filters history; it does not silently reassign existing conversations.
- Each conversation retains its original scope.
- The active Workspace should be easy to select in Chat even though Workspace creation and source membership are managed in Vault.
- The effective scope should be visible and understandable, without cluttering the conversation screen.

Chat remains source-strict and grounded. The interface must not imply that a response is based on a source when it is not.

---

## 5. Lab — Content Creation

Lab is the creative/content-production environment, not a generic tools dashboard.

Its landing page should use clear feature cards or tiles:

1. **Research** — the existing Nodusiam / RIL research experience. It remains an evolving prototype and ongoing engineering effort; the UI must not present it as a finished, mature feature.
2. **Written Content** — the primary upcoming content-creation feature.
3. **Audio Overview** — Coming Soon.
4. **Slide Deck** — Coming Soon.
5. **Mind Map** — Coming Soon.
6. **Nodusiam** — structured knowledge extraction and review from Vault sources, with source evidence, lineage, and human approval. Nodusiam is the renamed Second Brain experience; it remains an existing functional feature and should be entered through this Lab card.

Keep “Coming Soon” capabilities visibly planned but non-interactive until they are genuinely available.

### 5.1 Written Content

Written Content is the primary near-term Lab experience. Possible format choices include:
- Blog Style
- Research / Academic Style
- Article
- Journalism / News Style
- Report
- Custom

The existing functional generation modal should be retained and visually reorganized to fit the new experience. Do **not** replace it with a wizard.

Keep relevant existing controls such as provider/model selection and prompt/instructions, based on verified current functionality. Improve hierarchy, spacing, mobile layout, and clarity without removing working behavior or inventing controls/API contracts.

### 5.2 Workspace requirement and source context

Written Content generation must use a **selected Workspace only**, not Entire Vault.

- Require the user to select a Workspace before generation if one is not already selected.
- Make the active Workspace context clear in the creation flow.
- Use Workspace sources as the factual and knowledge foundation for the content.
- Do not confuse source grounding with a restriction that prevents creative exploration.

The Lab content-creation mode may be imaginative and exploratory while remaining honest about factual claims and source support.

---

## 6. UI and Interaction Principles

- **Mobile-first:** prioritize phone layouts, touch targets, readable typography, and stable spacing.
- **Clear hierarchy:** use simple labels, distinct page titles, and focused primary actions.
- **Progressive disclosure:** show essential status and actions first; place technical detail deeper.
- **Compact but informative:** document and Workspace lists should scan quickly without losing important context.
- **No duplicate ownership:** Vault owns originals; Workspaces organize references to them.
- **Scope clarity:** users should understand which sources or Workspace are active in Chat and Lab.
- **Preserve working functionality:** redesign presentation and flow without breaking existing generation, model/provider selection, routing, or data behavior.
- **Honest status:** prototypes and future features must be labeled accurately.
- **Responsive consistency:** phone and desktop should feel like the same product, adapted to their available space.

---

## 7. High-Level Information Architecture

```text
Nodus
├── Vault
│   ├── Sources
│   │   ├── Source list
│   │   └── Source detail / preview / status
│   └── Workspaces
│       ├── Workspace cards
│       ├── Create Workspace
│       └── Workspace detail / source membership
├── Chat  [default after login]
│   ├── Scope selector
│   │   ├── Entire Vault
│   │   ├── No Knowledge
│   │   └── Named Workspaces
│   ├── Scope-filtered conversation history
│   └── Conversation
└── Lab
    ├── Research  [Nodusiam / RIL prototype]
    ├── Written Content
    │   ├── Workspace selection / context
    │   ├── Format selection
    │   └── Existing generation modal, redesigned
    ├── Audio Overview  [Coming Soon]
    ├── Slide Deck  [Coming Soon]
    └── Mind Map  [Coming Soon]
```

---

## 8. Implementation Boundary

This document consolidates product/UI direction for review. It does not certify current implementation, backend readiness, route/API availability, or completion of any listed feature.

Before implementation:
1. Audit the current frontend and existing routes/components.
2. Verify current data and Worker/API contracts.
3. Map each direction above to existing functionality, missing behavior, and dependencies.
4. Implement incrementally, preserving working flows and validating mobile/desktop behavior.

Do not invent repository structure, database fields, or API contracts. Do not mark a feature complete based solely on its visual appearance.

---

**Steven R.**


## Phase One implementation update — 2026-12-17

Branch `feat/ui-phase-one` introduces the mobile-responsive primary product tab strip (Vault / Chat / Lab), routes `/` to the existing new-chat route, and adds a Lab landing page with Research and Workspace-linked Written Content entry points plus non-interactive Coming Soon cards for Audio Overview, Slide Deck, and Mind Map. Existing route handlers, ChatPage model/provider/Groq-account controls, backend imports and ResearchPage integration are retained. The existing Vault and Workspace pages remain the underlying sources/workspace destinations; no duplicate storage or backend contract was introduced. Theme remains provisional and new layout styling uses CSS variables/pure CSS.

**Validation status:** source changes committed to the feature branch; automated typecheck/build, runtime route/interaction checks, and staging deployment must be confirmed by CI/deployment before this phase is considered shipped. Do not interpret this note as a successful runtime test or deployment claim.
