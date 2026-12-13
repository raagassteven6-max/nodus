# Nodus frontend

React 19 + TypeScript + Vite application. Tailwind CSS 4 is enabled through the Vite plugin. UI primitives follow the shadcn/ui composition pattern (Radix Slot, CVA, clsx and tailwind-merge); product-specific layouts are kept local.

## Project direction

The product vision, approved architecture decisions, phased roadmap, and development operating rules are maintained in [docs/NODUS_MASTER_PLAN.md](docs/NODUS_MASTER_PLAN.md). Read it before planning or implementing product changes.

## Local setup

1. Copy `.env.example` to `.env.local`.
2. Set the **Nodus-Staging** Supabase project URL and public anon/publishable key, plus the deployed AI/API Worker URL. Never use a service-role key or provider key in Vite variables.
3. Run `npm install`, `npm run dev`.

## Commands

- `npm run typecheck`
- `npm test`
- `npm run build`

## Integration boundaries

The browser uses Supabase Auth and owner-scoped RLS reads for documents, conversations, messages and workspaces. Uploads create a document row, place the original in the private `vault` bucket, then call the existing authenticated Worker ingestion endpoint. Conversation creation and chat use the documented Worker routes.

The Worker currently exposes non-streaming chat, so this first pass uses a request/response composer rather than pretending to stream. Document preview, workspace membership editing, saved-memory operations, and Forget are not wired because no verified browser-facing contracts for those actions were found. Those controls are intentionally unavailable.

## Routes

`/home`, `/conversations/:id`, `/vault`, `/vault/:documentId`, `/workspaces/:id`, `/second-brain`, `/settings`.
