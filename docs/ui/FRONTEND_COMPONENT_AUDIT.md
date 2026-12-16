# Nodus Frontend Component Audit — UI Redesign Safety Reference

**Repository:** `raagassteven6-max/nodus`  
**Branch reviewed:** `main`  
**Audit date:** 2026-12-17  
**Purpose:** Pre-redesign component and dependency audit to reduce regressions, broken navigation, orphaned handlers, and dead functionality while moving UI sections.  
**Status:** Working reference for Phase One; not a final architecture or visual specification.  
**Owner signature:** Steven R.

---

## 1. Audit boundary and confidence

This is a source-level inspection of the current repository frontend structure and its visible imports, routes, component responsibilities, styling, and backend boundary. It is intended as a migration safety map.

It is **not** a claim that every route has been runtime-tested or that a formal unused-code analyzer has completed. Before implementation, refresh this audit against the exact current branch and run the repository's actual typecheck, build, and tests. Re-audit any files changed since this snapshot.

## 2. Current frontend structure observed

| Path | Observed role | Redesign handling |
|---|---|---|
| `src/App.tsx` | Main app shell, route table, navigation/sidebar, shared page helpers, and multiple page-level components; currently a large single file (~56 KB) | Highest-risk refactor target. Extract/reorganize incrementally; preserve route and behavior contracts |
| `src/styles.css` | Main global styling and layout rules (~41 KB); current dark/navy/blue theme and responsive styles | Keep theme initially. Establish CSS variables/tokens and migrate styles in small, verified steps |
| `src/main.tsx` | React application entry point | Keep stable unless mounting/provider structure requires a change |
| `src/components/MessageMarkdown.tsx` | Markdown rendering for chat messages | Reuse; do not replace during shell/page restructuring |
| `src/components/MessageMarkdown.test.tsx` | Tests for message Markdown component | Preserve and run |
| `src/components/ResearchPage.tsx` | Research/RIL page implementation separated from App.tsx | Treat as existing feature integration; preserve props, callbacks, API calls, and behavior |
| `src/components/ui/button.tsx` | Existing reusable button primitive | Review and reuse where compatible; do not create parallel button systems casually |
| `src/lib/backend.ts` | Frontend backend/API operations, data types, and Supabase/Worker boundary (~26 KB) | Treat as protected behavior layer; UI work should call existing operations rather than duplicate them |
| `src/lib/model-label.ts` | Model display-label utility | Preserve; shared with model UI |
| `src/lib/cn.ts` | Class-name utility | Preserve and reuse where appropriate |
| `src/lib/storage-fetch.ts` | Storage-fetch utility | Avoid altering unless a verified UI integration defect requires it |
| `src/lib/*.test.ts` | Backend, model-label, storage-fetch tests | Preserve; run relevant suites after changes |
| `package.json` | React 19, React Router 7, Vite, TypeScript, Vitest, Tailwind v4, lucide-react and related dependencies | Existing stack is sufficient for Phase One; avoid adding a new styling/UI framework without a concrete need |

### Existing route map observed in App.tsx

- `/` → redirects to `/home`
- `/home` → HomePage
- `/conversations` → ConversationsPage
- `/conversations/:id` → ChatPage (new conversation uses the existing `new` route convention)
- `/vault` → VaultPage
- `/vault/:documentId` → DocumentPage
- `/workspaces/:id` → WorkspacePage
- `/research` → ResearchPage
- `/second-brain` → BrainPage
- `/settings` → SettingsPage
- Unknown routes → redirect to `/home`

**Do not silently remove or break routes** during the new Vault / Chat / Lab navigation. Route migration, redirects, and feature availability must be explicitly mapped and tested.

## 3. Current App.tsx responsibilities and migration map

App.tsx currently combines the application frame with many page implementations. Before splitting it, trace each component's state, data loading, route params, callbacks, and backend operations.

| Current element / page | Responsibilities to preserve |
|---|---|
| `App` | Auth session state, mobile navigation open/close, sidebar/topbar, current route, page rendering |
| `useData` | Shared asynchronous loading, busy/error state, refresh, and data setter behavior |
| `pageName` | Route-aware breadcrumb/page label |
| `Heading` | Shared page title, eyebrow, subtitle, optional action layout |
| `State` | Loading/error/empty/content states and retry behavior |
| `HomePage` | Document/conversation/workspace counts, recent conversation links, new-chat navigation |
| `ConversationsPage` | Conversation listing, empty/loading/error states, opening and creating conversations |
| `ChatPage` | Conversation fetch/history, workspace association, retrieval scope, model catalog, manual model choice, Groq account selection, send/retry/error states, citations, message Markdown, mobile thread list |
| `VaultPage` | Document listing/search/upload/status, forget-review workflow and related controls |
| `DocumentPage` | Document detail and existing document operations |
| `WorkspacePage` | Workspace detail, source membership, workspace operations and conversations |
| `BrainPage` | Existing Second Brain/RIL entry and page functionality; investigate exact behavior before moving |
| `SettingsPage` | Existing settings/auth/configuration functionality |

This table is a responsibility map, not a proposal to extract every component in one pass. Keep component names or add a documented compatibility mapping while routes and layouts are moved.

## 4. Critical behavior contracts to protect

### Chat
- Conversation IDs and `/conversations/:id` route handling must remain stable.
- New conversation creation must preserve the current `new` route/navigation behavior.
- Existing conversations retain their stored workspace relationship and history.
- Retrieval scope values and backend arguments must not be changed just to match new UI labels.
- Preserve current model catalog loading, manual model selection, and persisted selection.
- Preserve independent Groq account selection and local preference key behavior.
- Preserve no-silent-model-switch / provider-fallback error handling for manual selections.
- Preserve retry/idempotency key behavior for message send.
- Preserve loading guards, send disabled states, notices, source citations, and message rendering.

### Vault and documents
- Master document ownership and upload flow stay in Vault/Sources.
- Existing upload stages, processing states, search/filter behavior, detail links, and error/retry states must not be dropped.
- Existing Forget / review flows are not ordinary document deletion; preserve their explicit review controls and backend semantics.
- Document removal from a workspace must remain distinct from deleting the Vault document.

### Workspaces
- Preserve workspace IDs and route parameters.
- Preserve create/update/delete and document membership operations.
- Preserve conversation associations and detached/deleted-workspace history behavior.
- Do not implement a second upload/library model inside Workspace pages.

### Research / RIL / Second Brain
- ResearchPage is already separate; do not rewrite it as a visual shell placeholder.
- Trace its calls and data expectations before moving it under Lab.
- Second Brain is a separate existing route/page; its current feature state and relationship to RIL must be checked before any consolidation or redirect.
- Avoid representing a prototype as complete or silently disabling an existing page.

### Authentication and app shell
- Preserve Supabase session initialization and auth-state subscription cleanup.
- Preserve signed-in/signed-out states and sign-out behavior.
- Keep mobile menu open/close and scrim accessibility behavior.
- Preserve route fallback and page breadcrumbs during navigation changes.

## 5. UI and CSS risk notes

1. **Large App.tsx is a coupling risk.** It mixes routing, page composition, data orchestration, and feature logic. Extracting components can change hook lifecycles, state ownership, and effect timing if done carelessly.
2. **Global CSS is large and selector-driven.** Moving markup or renaming classes can break styles without TypeScript errors. Keep a class mapping and verify responsive behavior after each extraction.
3. **Existing theme is provisional.** Keep colors and visual treatment for now. Centralize tokens through CSS custom properties before broad polish; avoid mixing final branding decisions into structural work.
4. **Tailwind v4 is installed alongside handwritten global CSS.** Do not assume the app is already fully Tailwind-componentized or convert all styles to a new system as part of Phase One.
5. **The existing UI primitive inventory is small.** There is a button primitive, but most current UI is authored directly in App.tsx/CSS. Introduce shared primitives only where repeated use is real and behavior remains identical.
6. **Route-based state and page-local state are coupled.** Preserve deep links, refresh behavior, back/forward navigation, and direct access to document/workspace/conversation routes.
7. **Responsive CSS must be checked at narrow widths.** Current desktop sidebar, topbar, chat rail, document grid, modals, menus, and page padding may have specific mobile behavior. Do not assume changing the primary nav automatically solves mobile layouts.
8. **Avoid visual-only dead controls.** Every button, card, menu item, tab, selector, and placeholder must either navigate, call a real operation, change actual state, or be clearly marked Coming Soon and disabled/non-interactive.
9. **Do not duplicate backend behavior in UI.** Keep API/data transformations in existing backend/lib layer unless a reviewed refactor intentionally relocates and tests them.
10. **No speculative deletion.** A function, route, CSS selector, or state variable should not be removed merely because it appears unrelated to the new three-tab layout. Prove unused status through reference tracing, build/typecheck, tests, and targeted runtime checks.

## 6. Dead-function and orphan-control prevention checklist

Before deleting, renaming, or moving any function/component/style:

- [ ] Search all imports, direct references, JSX references, route registrations, and callback references.
- [ ] Check whether it is referenced by tests, lazy/effect callbacks, route parameters, or dynamic lookup.
- [ ] Check whether its CSS class is applied by markup, conditional states, or responsive variants.
- [ ] Trace any backend operation it invokes and preserve the operation's call contract.
- [ ] Verify whether the UI is an existing entry point to a feature even if that feature is prototype/unfinished.
- [ ] Run TypeScript typecheck and production build.
- [ ] Run all relevant Vitest tests.
- [ ] Test direct URL load, in-app navigation, refresh, browser back/forward, and sign-in state.
- [ ] Test mobile and desktop; include loading, empty, error, disabled, and success states.
- [ ] Confirm no visible control is dead and no existing feature has become unreachable.
- [ ] Record any intentionally removed/deprecated behavior and the replacement route/control.

## 7. Recommended Phase One refactor order

1. Reconfirm branch and working tree; read this document and `FRONTEND_UI_DIRECTION.md`.
2. Establish baseline: typecheck, build, tests, route inventory, and current staging behavior. Record failures that predate redesign.
3. Add shared CSS tokens and small layout primitives without changing page behavior.
4. Introduce the new app shell/navigation while keeping legacy routes reachable and mapped.
5. Move or compose Vault/Sources and Workspace screens incrementally; keep backend calls in place.
6. Reorganize Chat shell and scope affordance while protecting all current chat state and model/provider/account logic.
7. Add Lab landing structure and route Research/ResearchPage into it without breaking direct access; connect Written Content only to its existing flow or clearly label it not yet implemented.
8. Add explicit redirects/aliases only after route-by-route parity is verified.
9. Run regression checks, inspect mobile and desktop staging, and review the final diff for unused imports, unreachable controls, and accidental feature removals.

## 8. Baseline test commands

Use the repo's scripts (from package.json):

- `npm run typecheck`
- `npm run build`
- `npm test`

If dependency installation or execution is unavailable in the working environment, record that as **not run**, not as a passing check. Add targeted tests for newly extracted components and critical route/interaction behavior where coverage is currently missing.

## 9. Audit limitations / items to verify during scheduled work

- This document does not assert formal whole-repository dead-code analysis or complete runtime coverage.
- Confirm exact App.tsx component boundaries and all page operations from the latest branch before extraction; the file is large and can change after this audit.
- Inspect the remaining CSS and feature-specific page sections for selector collisions and stateful modal/control behavior as each area is touched.
- Inspect ResearchPage and BrainPage end-to-end before their new Lab placement is implemented.
- Determine whether any existing Home/Conversations/Workspace/Second Brain routes need compatibility links after the new navigation is introduced.
- Verify current tests and build on the live checkout before claiming a clean baseline.

---

**Working rule:** Move presentation in small, reversible steps. Keep existing functions and feature paths alive until the replacement is connected, tested, and verified.

**Signed:** Steven R.


## Phase One implementation update — 2026-12-17

Branch `feat/ui-phase-one` introduces the mobile-responsive primary product tab strip (Vault / Chat / Lab), routes `/` to the existing new-chat route, and adds a Lab landing page with Research and Workspace-linked Written Content entry points plus non-interactive Coming Soon cards for Audio Overview, Slide Deck, and Mind Map. Existing route handlers, ChatPage model/provider/Groq-account controls, backend imports and ResearchPage integration are retained. The existing Vault and Workspace pages remain the underlying sources/workspace destinations; no duplicate storage or backend contract was introduced. Theme remains provisional and new layout styling uses CSS variables/pure CSS.

**Validation status:** source changes committed to the feature branch; automated typecheck/build, runtime route/interaction checks, and staging deployment must be confirmed by CI/deployment before this phase is considered shipped. Do not interpret this note as a successful runtime test or deployment claim.


## Vault UI split implementation audit — 2026-12-17

Refreshed against main after PR #47 and checked the Vault route/page responsibilities before moving UI.

### Route mapping after Vault split

- `/vault` → `VaultHubPage`: two destination cards only, Sources and Workspaces. Counts use existing `listDocuments` and `listWorkspaces` read calls.
- `/vault/sources` → existing `VaultPage`: canonical source list, search, upload flow, status display, Forget-review queue, and existing backend calls. This is a route move, not a replacement library.
- `/vault/workspaces` → `WorkspaceIndexPage`: lists every workspace from existing `listWorkspaces`, links to existing `/workspaces/:id` details, and creates using existing `createWorkspace`.
- `/vault/:documentId` → existing `DocumentPage`: explicit static Vault routes are registered first so `sources` and `workspaces` are not interpreted as document IDs.
- `/workspaces/:id` → existing `WorkspacePage`: workspace edit, source membership, conversations, and delete behavior retained.

### Protected behavior and review

- Source upload remains in the existing VaultPage and calls `uploadDocument`; no second upload or storage system was introduced.
- Source search, status, document-detail links, Forget/review controls, and retry behavior remain attached to the Sources route.
- Workspace cards use existing IDs and detail route. Workspace creation uses `createWorkspace`; membership remains in WorkspacePage through existing `addWorkspaceDocument` / `removeWorkspaceDocument` operations.
- Removing a workspace source link remains distinct from Vault Forget/deletion.
- The new landing page does not alter Chat, Lab, Research/RIL, auth, provider/model, Groq-account, or backend/API code.
- Responsive styling uses existing global CSS and theme variables; colors remain provisional.

### Validation

Source-level route ordering, references, and existing operation call sites reviewed. Automated typecheck, production build, tests, browser/mobile interaction inspection, and staging deployment must be checked through the repository workflow before this change is marked shipped.


## Workspace detail isolation correction — 2026-12-17

Reviewed the current UI direction §3.3 and this audit's Workspace responsibilities before editing. The Workspaces index is the sole place that displays the full collection of Workspace choices. Opening a Workspace detail must show only that selected room, not a sibling Workspace switcher/list embedded in the detail page.

### Change map

- `/vault/workspaces` remains the complete Workspace list and create entry point (`WorkspaceIndexPage`).
- `/workspaces/:id` remains the direct/deep-link route to one selected Workspace (`WorkspacePage`).
- Removed the sibling Workspace list from the `WorkspacePage` render tree. Replaced it with an “All Workspaces” return link to the index.
- A missing/invalid Workspace ID now presents a clear not-found state and a real return link, rather than asking the user to choose from a removed in-page list.
- Removed the now-orphaned `.workspace-list` and `.workspace-choice` styling and their responsive variants. Workspace index cards continue to use their own `.vault-workspace-card` classes.
- Kept `listWorkspaces` in `WorkspacePage` because the current function still uses its data to resolve the requested `:id` to a Workspace; it is not dead code.
- Preserved selected Workspace create/edit/delete, source linking/removal, conversation listing/creation, and their existing backend calls. No backend or database behavior changed.
- The Workspaces index remains the only surface where sibling Workspace cards are shown; direct detail URLs and browser navigation remain supported.

### Validation required for release

Review route rendering, typecheck/build/tests, direct Workspace deep link, return-to-index navigation, mobile/desktop layout, and source membership/delete/conversation interactions. Do not claim deployment until the staging workflow and HTTP verification complete.


## Lab Nodusiam entry-point move — 2026-12-17

Refreshed this mapping against the current main frontend before changing the Second Brain entry point. Reviewed the existing nav array, LabPage, BrainPage, and route declarations.

### Change map

- Removed the standalone “Second Brain” link from the legacy sidebar navigation; feature discovery/entry is now through Lab.
- Added a functional Lab card named **Nodusiam** with a Brain icon and a clear description of the existing structured-knowledge review/extraction experience.
- The card links to `/lab/nodusiam`, which renders the existing BrainPage component and its current data operations.
- Renamed the page heading from “Second Brain” to “Nodusiam”; extraction, scope, source selection, candidate review tabs, approval/defer/dispute/reject, refresh, and evidence/history UI remain intact.
- Preserved `/second-brain` as a compatibility redirect to `/lab/nodusiam` so old bookmarks/deep links do not break.
- Existing Research (/research) stays a separate Lab card/route; Research/RIL prototype behavior is not conflated with the structured-knowledge Second Brain workflow.
- No backend operations, data contracts, API calls, or database behavior changed. Brain icon import remains used by the new Lab card; BrainPage remains referenced by its new route.

### Validation

Route/card/sidebar/title references were reviewed in source. Run repository typecheck, Vitest, production build, direct route/legacy redirect checks, mobile/desktop Lab layout inspection, and staging deployment before claiming release.


## Header Settings and Lab Nodusiam direction update — 2026-12-17

Refreshed this audit against current `main` before editing. Reviewed `App` shell/topbar/sidebar nav, the `SettingsPage` route, existing `SettingsIcon` import, and Lab card/page composition.

### Settings entry-point move

- Removed the Settings destination from the sidebar `nav` array so the feature is no longer duplicated in the left navigation.
- Replaced the topbar's current Search everything icon/button (which only navigated to `/vault` and did not provide global search) with a compact gear icon link to `/settings`.
- The gear uses the existing `SettingsIcon` import and shared `icon-btn` styles plus a small header-specific CSS class; it has an accessible name and title.
- Kept the `/settings` route and existing `SettingsPage` component intact: authentication/sign-in/sign-out, service health check, privacy/retrieval status, and appearance summary remain available. No settings controls or auth/backend functions were moved, duplicated, or removed.
- Kept document-level Sources search and other actual Search usages; only the misleading topbar Search everything control was replaced.

### Lab Nodusiam direction

- Added item 6 to §5 Lab in `FRONTEND_UI_DIRECTION.md`: Nodusiam description identifies the existing Second Brain experience as structured knowledge extraction/review from Vault sources, including evidence, lineage, and human approval, and specifies the Lab card as its entry point.
- No UI Direction sections were rewritten beyond the requested addition.

### Function/route safety review

- `SettingsPage` remains referenced by the existing `/settings` route.
- `SettingsIcon` remains used in the header gear.
- `Search` remains used in actual document search and other existing feature controls; its import is not dead.
- `navigate` remains used elsewhere in App and was not removed.
- Settings route behavior and all backend contracts remain unchanged.

### Validation status

Source-level audit confirms topbar gear → `/settings`, sidebar no longer has a Settings item, and the SettingsPage route is retained. Automated typecheck, tests, production build, mobile/desktop inspection, and staging deployment must be verified before release.


## Sidebar/drawer removal and Nodus header mark — 2026-12-17

Refreshed against `main` and the current App shell before removal. The prior sidebar was legacy navigation/profile chrome; Vault / Chat / Lab are already the primary navigation and Settings remains available from the header gear.

### Change map

- Removed the entire sidebar/drawer markup and its legacy Home / Conversations / Vault / Workspaces / Research navigation array.
- Removed the three-line mobile hamburger, drawer close button, drawer-open state, and overlay scrim.
- Placed the existing blue square `n` Nodus brand mark at the left side of the topbar as a link to the default Chat route. This is a temporary mark while the new icon design is in progress; no new logo asset was fabricated.
- Removed drawer-only CSS and mobile drawer rules; set the main area to full viewport width and centered the floating Vault / Chat / Lab navigation against the full app viewport.
- Preserved top-level Vault / Chat / Lab navigation, Settings gear and route, connection status, auth session initialization, sign-out function on Settings, all page routes, conversation history controls, and existing feature/backend logic.
- Kept `/home` and `/conversations` routes/components available for direct navigation and existing in-feature links; no feature page or backend operation was deleted.

### Validation status

Source-level markup/import/CSS changes reviewed. Automated typecheck, Vitest, production build, CI, staging deployment, and browser/mobile layout verification remain to be confirmed before calling this released.


## Settings card layout and account action verification — 2026-12-17

- Kept the Settings page as four feature cards: Account, Service health, Privacy & retrieval, and Appearance.
- Desktop uses a predictable two-column/two-row arrangement in that order; narrow screens stack all four cards into one column with full-width controls and readable card content.
- Account behavior remains state-dependent: authenticated users see their email/session state and Sign out; signed-out users see the email/password Sign in form. The form uses Supabase `signInWithPassword`, validation, busy state, auth-busy gating, and visible success/error notice. Sign out calls Supabase Auth; App's existing auth-state listener updates the shell when the session ends.
- Service health retains its functional Check connection action using `backend.health()`, with checking/healthy/unavailable state display.
- Privacy & retrieval remains informational safeguard status; Appearance remains the existing Midnight theme summary. No new nonfunctional toggles were introduced.
- No routes, backend contracts, or auth flows changed; CSS-only layout repair.
