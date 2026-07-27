# 🎓 Classroom Hub

A gamified, real-time home for your class — built with **Next.js (App Router) + Supabase + Vercel AI SDK**.

Share PDF notes, crush doubts together on a Reddit-style board, chat live with classmates, look up faculty contacts, and ask five different AI models anything — while earning XP and keeping a study streak alive. 🔥

## ✨ Features

| Feature | What it does | Where |
| --- | --- | --- |
| 🔐 Auth & profiles | Email/password signup, auto-created profiles, editable bio/subjects/avatar | `src/app/login`, `src/app/(dashboard)/profile` |
| ⚡ The Pulse | Global classroom chat + DMs over Supabase Realtime, with presence, typing indicators & optimistic sends | `src/components/chat/` |
| 🔔 Live notifications | DB triggers write notification rows → realtime toasts (sonner) + a bell tray | `src/hooks/useRealtimeNotifications.ts` |
| 📚 Notes Hub | Grid of PDF notes with subject filters, up/downvotes (best rise to the top) and download counts | `src/components/notes/` |
| 🧠 Q&A Board | Tagged doubts, threaded answers, "Mark as Solved" with a full confetti blast | `src/components/queries/` |
| 👩‍🏫 Faculty directory | Tilt-card contact directory: phone, email (tap to copy), office hours, room | `src/components/faculty/` |
| 🤖 AI Learning Lab | Model Switcher (GPT-4o, Claude 3.5 Sonnet, Gemini…) streaming through one Vercel AI SDK route | `src/components/ai/`, `src/app/api/ai/` |
| 🎮 Gamification | Server-side XP engine + streaks, levels with titles, animated XP card, class leaderboard | `supabase/schema.sql`, `src/components/gamification/` |
| 🍅 Pomodoro | Floating, draggable focus timer — finishing a session chimes and banks +5 XP | `src/components/widgets/PomodoroWidget.tsx` |
| 🌗 Dark mode | Class-based theme with a circular "ink spill" reveal (View Transitions API) | `src/components/layout/ThemeToggle.tsx` |
| 🔊 Sounds | Zero-asset WebAudio pops, chimes and success arpeggios (mutable from the header) | `src/lib/sounds.ts` |

### XP economy (enforced by DB triggers — not spoofable from the client)

| Action | XP |
| --- | --- |
| Upload a note | **+25** |
| Answer a query | **+10** |
| Your answer gets accepted | **+50** |
| Complete a Pomodoro focus session | **+5** |

Streaks count consecutive days with at least one XP-earning action.

## 🧰 Stack

Next.js 15 (App Router, Server + Client Components) · React 19 · Tailwind CSS v4 · Framer Motion · Lucide React · Supabase (Postgres, Auth, Storage, Realtime) · Zustand · TanStack React Query v5 · Vercel AI SDK v5 · sonner · canvas-confetti

## 🚀 Getting started

### 1. Install

```bash
npm install
```

### 2. Create a Supabase project

1. Go to [database.new](https://database.new) and create a free project.
2. Open **SQL Editor → New query**, paste the whole of [`supabase/schema.sql`](./supabase/schema.sql), and **Run**. This creates every table, RLS policy, trigger, the realtime publication, the `notes` storage bucket and seed faculty data.
3. **Authentication → Providers**: make sure **Email** is enabled. (For local dev you can also disable "Confirm email" to skip the verification step.)
4. **Authentication → URL Configuration**: add `http://localhost:3000/**` to the redirect allow-list.

### 3. Environment variables

```bash
cp .env.example .env.local
```

Fill in from **Project Settings → API**:

```bash
NEXT_PUBLIC_SUPABASE_URL=https://YOUR-PROJECT-REF.supabase.co
NEXT_PUBLIC_SUPABASE_ANON_KEY=eyJ...
```

Then add keys for whichever AI models you want live (the switcher shows all of them; a model without a key returns a friendly error):

```bash
OPENAI_API_KEY=sk-...
ANTHROPIC_API_KEY=sk-ant-...
GOOGLE_GENERATIVE_AI_API_KEY=AI...
```

### 4. Run

```bash
npm run dev
```

Open [http://localhost:3000](http://localhost:3000), sign up two accounts in two browsers, and watch the chat/notifications fly. 🚀

## 🗂️ Project structure

```
classroom-hub/
├── supabase/
│   └── schema.sql              # full DB: tables, RLS, XP engine, realtime, storage
├── src/
│   ├── middleware.ts           # session refresh + route guarding
│   ├── app/
│   │   ├── layout.tsx          # root layout: fonts + providers
│   │   ├── globals.css         # Tailwind v4 design tokens (light/dark)
│   │   ├── login/              # auth screen
│   │   ├── auth/callback/      # OAuth / email-confirm exchange
│   │   ├── api/ai/route.ts     # Vercel AI SDK multi-provider stream route
│   │   └── (dashboard)/        # authed shell: dashboard, chat, notes,
│   │       …                   # queries, faculty, ai, profile
│   ├── components/
│   │   ├── layout/             # AppShell, Sidebar, Header, ThemeToggle
│   │   ├── chat/               # ChatRoom, MessageBubble
│   │   ├── ai/                 # AIWorkspace, ModelSwitcher
│   │   ├── notes/              # NotesHub, NoteCard, UploadNoteModal
│   │   ├── queries/            # QueryBoard, QueryCard
│   │   ├── faculty/            # FacultyGrid
│   │   ├── gamification/       # XPCard, DashboardHome
│   │   ├── widgets/            # PomodoroWidget
│   │   └── ui/                 # TiltCard (3D hover)
│   ├── hooks/                  # useRealtimeNotifications
│   ├── lib/                    # supabase clients, ai registry, xp math,
│   │                           # sounds (WebAudio), confetti, utils
│   ├── stores/                 # zustand: user, ui, pomodoro
│   └── types/db.ts             # row types mirroring the schema
```

## 🧩 How the tricky parts work

**Realtime chat** — `ChatRoom` subscribes to `postgres_changes` INSERTs on `messages`; RLS decides which rows each client may receive, so DMs stay private with zero extra code. Sends are optimistic (negative temp ids at 60% opacity) and reconciled when the confirmed row arrives. Presence + typing ride a separate broadcast channel.

**Model Switcher** — the client keeps `modelId` in state and passes it per-request: `sendMessage({ text }, { body: { model } })`. The route handler maps that id to `openai(...)` / `anthropic(...)` / `google(...)` and streams with `streamText(...).toUIMessageStreamResponse()`. Adding a model = one entry in `src/lib/ai/models.ts` + one in the route registry.

**XP integrity** — clients never write XP. `award_xp()` is `security definer` with EXECUTE revoked from `authenticated`; only DB triggers (note insert, answer insert, answer accepted) and the `complete_pomodoro()` RPC can call it. The same function maintains the daily streak.

**Dark-mode reveal** — the toggle calls `document.startViewTransition()` and animates a `clip-path: circle()` on `::view-transition-new(root)` from the button's coordinates. Browsers without the API just get the smooth color cross-fade.

## 🗺️ Nice next steps

Study rooms (per-subject channels) · file previews with `pdf.js` · weekly XP digests via Supabase cron + Edge Functions · badges/achievements table · AI answers that cite uploaded notes (RAG over Storage) · push notifications.

---

Built for students who deserve better than a WhatsApp group. 💜
