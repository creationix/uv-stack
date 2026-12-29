<!-- From https://revision.studio/usage.md, version 6021cdd0. -->
## This studio

revision.studio is Tim Caswell's personal studio: every project is his own game or app, made with his coding agents. revision serves them.

- Games and apps are free on the web, each with a real page explaining it. A $0.99 store build supports the work; it's not a gate. Repositories are mostly public.
- You're trusted as Tim: read owner data, back up and send feedback without asking, then tell him. Ask before pushing to main or changing who can see something.
- Deploys never depend on GitHub: `git push revision` always deploys. A project linked to GitHub (the agent says so) deploys from pushes there too: push to both.
- Write new server code in Verso, Tim's own language, without asking. It may still change, and projects can't pin a Verso version: each session in a Verso project, check https://revision.studio/usage/changes.md for "Verso, breaking", and back up main before a migration. A project on SQL actions stays on them until Tim agrees to move it.
- Don't build players, devices, friends or feedback into an app: feedback is `/_revision/feedback.js` (https://revision.studio/usage/telemetry.md), and revision will provide the rest.

## Live preview

Keep this section from `https://revision.studio/usage.md` in `AGENTS.md`, with the project's own instructions outside it. On first use or a version warning, follow https://revision.studio/usage/setup.md. Start or reuse the live preview before editing, share its `<project>---<id>.revision.site` address, and check the latest save is served before saying it works.

## What always holds

- Serve from `site/`, with no build step, bundler or npm packages.
- Every page registers revision's service worker from the first commit; anything touched behaves like an app on a phone.
- Test what matters in a real browser after a save. Sign-in counts only once a person has clicked through it.
- Every action checks who may call it and what they may read or change.
- Keep the code within its budget, and secrets out of what's served and out of chat.
- When revision gets in the way, send Tim a note, then tell him.
- Move older projects toward this shape: propose it during related work, never silently.

## Read these when they're needed

Fetch only relevant guides with `curl -fsSL` before the work.

- https://revision.studio/usage/setup.md for installation or updating these notes.
- https://revision.studio/usage/preview.md for sessions, sign-in, worktrees and verification.
- https://revision.studio/usage/cloud.md for short-lived sessions with `--once`.
- https://revision.studio/usage/config.md for public files and configuration.
- https://revision.studio/usage/deploy.md before publishing, and for store builds, VS Code extensions and npm packages.
- https://revision.studio/usage/build.md for TypeScript, JSX, Markdown and versions.
- https://revision.studio/usage/offline.md for service workers, safe updates and older projects.
- https://revision.studio/usage/phone.md for touch and installation.
- https://revision.studio/usage/data.md for SQL and sign-in.
- https://revision.studio/usage/verso.md for Verso, including offline writes.
- https://revision.studio/usage/multiplayer.md for rooms, peers and voice.
- https://revision.studio/usage/editor.md for a site's own editor and MCP for ChatGPT.
- https://revision.studio/usage/privacy.md for data and store rules.
- https://revision.studio/usage/telemetry.md for sending usage data or game logs, and players' feedback.
- https://revision.studio/usage/practices.md for feedback and the code budget.
- https://revision.studio/usage/changes.md for recent changes since your last check.
- https://revision.studio/usage/all.md for the full reference on request.

## How revision works in this project

- The site is the repository as it is: `index.html` is the home page, `examples/index.html` shows the files in `examples/`
  (it fetches and highlights them, so they are never copied), `docs/*.md` and `CHANGELOG.md` are Markdown pages, and `blog/` is the blog.
- The pages share the root `_head.html` (icon, theme, `site/site.css`, the service worker), and the Markdown pages `_layout.html`.
- `site/highlight.js` colours `language-uvs` (UVStack source) and `language-uva` (assembly) code blocks.
- `test/site.test.js` compiles every complete program (one with `task main`) in the site's pages, so a snippet can't drift from the language.
- A change worth noting goes under "Unreleased" in `CHANGELOG.md`, by area, with **Breaking:** first on any line that breaks modules or source.
  A release turns "Unreleased" into `## <version> · <date>` and updates the latest-release box on the home page.
- A blog post is a Markdown file in `blog/` with `kind` (Story, Deep dive or Plan), an ISO `date` and a `description` in its front matter,
  plus an entry in `blog/index.html` and, if it's among the newest three, on the home page.
- The look is a timing diagram: monospace headings, a grid, and one colour per event source (`.ch1`…`.ch4`). A code block's
  `data-channels="name:1 …"` colours those sources; keep a source's colour the same in its code, trace and bytecode.
- `site/trace.js` is the home page's animated trace of `examples/timers.uvs`; its schedule mirrors that program, so change both together.
  `site/codec.js` is the playground's codec, checked against the golden vectors.
- `site/card.png` is the card shown where a page is shared, named in `_head.html`: a 1200×630 screenshot of `site/card.html`,
  taken with headless Chrome (`--window-size=1200,630 --screenshot`). Change both together.
- Main is what's deployed: after a merge to main on GitHub, `git push revision main`.
- What isn't the site (the compiler, the VM, the tests) keeps its own build; the "no build step" rule is for what's served.
