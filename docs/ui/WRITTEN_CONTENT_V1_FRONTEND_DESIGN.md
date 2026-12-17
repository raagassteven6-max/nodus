# Nodus Written Content v1 — Frontend Design & Layout

**Prepared by: Steven R.**  
**Phase:** Frontend-first implementation  
**Route:** `/lab/written-content`  
**Entry point:** Existing Written Content card in Lab

## Purpose
A dedicated, responsive writing studio within Nodus Lab. It gives users a focused composition interface while keeping the selected Workspace and manually chosen model/provider visible. This phase establishes the UI only; it does not pretend generation or retrieval is active.

## Page sections

### 1. Header and navigation
- Existing Nodus application shell, top navigation, breadcrumb, and page heading are retained.
- Lab return link and “NODUS LAB · WRITING STUDIO” eyebrow.
- Title and concise explanation of grounded, exploratory writing.

### 2. Content format
Six selectable format cards:
- Article — informative and explanatory
- Blog Post — conversational and engaging
- Academic Writing — formal and evidence-led
- Report — structured findings
- Journalism / News — factual reporting
- Custom Content — user-defined format

Selection has an accessible pressed state and a distinct active border/background.

### 3. Workspace context
- Loads Workspace options using the existing `listWorkspaces` frontend operation.
- Workspace selection is explicit; no default Workspace is silently assumed.
- Loading and retrieval errors are surfaced in the interface.
- Workspace-only scope is the intended future generation contract.

### 4. Writing instructions
- Flexible multiline prompt for topic, audience, purpose, tone, structure, and specific requirements.
- No rigid multi-step wizard or unnecessary questionnaire.
- Prompt remains local to the UI in this frontend-only phase.

### 5. Provider and model
- Provider/model options load from the existing `backend.models()` catalog.
- Provider and model are manually selected; unavailable models are excluded from the selectable model list.
- Existing model display-name formatting is reused.
- Groq shows the existing independent GQ-KEY1 / GQ-KEY2 / GQ-KEY3 account preference and stores the selection in the same local preference used by Chat.
- No automatic model switching or generation request is introduced.

### 6. Generate action
- A prominent Generate Content control establishes the intended primary action.
- It remains disabled until generation plumbing is implemented.
- The page explicitly states that this is a frontend preview and that prompt/model choices are not submitted. This avoids a misleading dead control.

### 7. Draft and evidence panel
- Responsive right-side panel on wider screens; stacks below the composer on mobile.
- Reserved for generated draft, review/refinement, and source traceability.
- Empty state explains what will appear when generation is connected.
- Source panel describes intended evidence/gap/conflict visibility without inventing citations or claiming retrieval occurred.

## Layout and visual behavior
- Reuses Nodus existing dark appearance, blue accent, typography, button styles, and app shell.
- Two-column composition on desktop: writing controls (larger) and draft/evidence rail.
- Single-column stacked layout on narrow screens.
- Content type grid changes from three columns to two on mobile.
- Panels use existing theme CSS variables where available, subtle borders, rounded corners, restrained spacing, and legible muted helper text.
- No new UI framework or dependencies.

## Frontend scope and non-goals
Included: route, Lab entry card update, responsive controls, Workspace list, existing model catalog, provider/model/account preference UI, draft/evidence empty state.

Not included: writing API/Worker endpoint, retrieval planner, RAG/context assembly, prompt execution, generated draft persistence, citation generation, export/copy workflow, or backend tests. Those require a separate implementation phase.

## Implementation notes
- Page is composed in the existing `src/App.tsx` route/page structure to match the current frontend architecture.
- Existing Lab, Chat, Workspace, Vault, Research, and Nodusiam routes remain unchanged.
- No backend or database contract was modified.

## Review checklist
- [ ] Open Lab and confirm Written Content navigates to the dedicated page.
- [ ] Verify each format card selects and visibly reflects state.
- [ ] Verify Workspace list loads and handles empty/error states.
- [ ] Verify provider/model catalog selection and Groq account preference.
- [ ] Check desktop two-column and mobile stacked layout.
- [ ] Confirm Generate is clearly marked as not wired in this frontend phase.

---
**Steven R.**
