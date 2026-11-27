# mimir-skills

Twenty-five skills for coding agents, in plain `SKILL.md` folders. They come from the working setup behind the mimir orchestrator repository, cleaned of everything specific to that setup; the table says how much each was used there. Some are original. Some are forks of other people's skills, licensed under the MIT (Massachusetts Institute of Technology) License, with changes we found useful, and each of those names its upstream author and pins the upstream commit in [`CREDITS.md`](CREDITS.md).

Each skill is a folder under `skills/` with a `SKILL.md` (frontmatter with `name` and `description`, then the method) and, where needed, `references/` files that the skill points to. Copy the folders you want into whatever skills directory your agent reads.

Several skills mention an orchestrator. That is the main agent or session that reads a request, picks the work and attaches skills to tasks. If you run a single agent, read "the orchestrator" as that agent. Five skills read a project profile (commit-and-push-gate, parallel-run-control-plane, session-handoff, run-close-pack, morning-brief). Each looks for `<skill-name>.profile.md` in your project root, for example `run-close-pack.profile.md`, and asks where it is if the file is missing. The skill's `profiles/example.md` lists every field for a fictional project: copy it to your project root under the required name and fill it in.

## Start here

- [build-team](skills/build-team)
- [deepreview](skills/deepreview)
- [deeperreview](skills/deeperreview)
- [deepestreview](skills/deepestreview)
- [improve-loop](skills/improve-loop)

These five had at least three direct calls in the window above.

## Quickstart

### Claude Code

Copy the skill folders you want into `.claude/skills/` in your project, or into `~/.claude/skills/` to use them in every project. Then invoke one by name, for example `/deepreview`.

Keep the repository's `LICENSE` and `CREDITS.md` with the copies, as "Installing" below explains.

### Codex

Copy the skill folders you want into `.agents/skills/` in your project, or into `~/.agents/skills/` to use them in every project. Then invoke one by name, for example `$deepreview`.

Keep the repository's `LICENSE` and `CREDITS.md` with the copies, as "Installing" below explains.

## The skills

### Original skills

| Skill | What it does | Use in the source setup |
|---|---|---|
| [changelog-drafter](skills/changelog-drafter) | Drafts a Keep-a-Changelog entry from the git log and proposes a version bump. | no direct calls recorded |
| [refine-pattern](skills/refine-pattern) | Tightens a plan so counted fan-out and cross-task references are exact. | no direct calls recorded |
| [deepreview](skills/deepreview) | Two-stage critical review with four independent reviewers and two adjudicators. | used directly, 3 calls |
| [deeperreview](skills/deeperreview) | The same review at a larger panel size. | used directly, 18 calls |
| [deepestreview](skills/deepestreview) | The same review at the largest panel size. | used directly, 9 calls |
| [improve-loop](skills/improve-loop) | Improves an artifact in rounds until an independent panel puts it at the bar. | used directly, 8 calls |
| [build-team](skills/build-team) | Runs a build with a PM (project manager), an isolated test author, two developers and independent QA (quality assurance); a task the build log names as mechanical can take the light path, one developer plus QA. Borrows report fields from pstack and credits it. | used directly, 28 calls |

Use in the source setup counts direct Skill-tool calls in one Claude Code setup over the 60 days up to 19 November 2026. Counts are for that setup's own copies, which these files were generalised from, and they measure use, not results. Loads by another skill and attachments by an agent were not counted. no-mistakes wraps a separate upstream command-line tool, so a call count for the skill says nothing about that tool; it is not counted. Codex sessions were not counted, because their logs list every installed skill and cannot separate use from availability.

### Originals that read a project profile

| Skill | What it does | Use in the source setup |
|---|---|---|
| [commit-and-push-gate](skills/commit-and-push-gate) | Builds a commit from the session's own changes and gates what may be committed. | no direct calls recorded |
| [parallel-run-control-plane](skills/parallel-run-control-plane) | Rules for a build that runs two or more lanes at once. | loaded by build-team, not counted |
| [session-handoff](skills/session-handoff) | Writes a structured handoff so a session can be cleared and resumed. | used directly, 1 call |
| [run-close-pack](skills/run-close-pack) | Closes a run whose output reaches users: freeze, decisive suite, public pack. Borrows report fields from pstack and credits it. | loaded by build-team, not counted |
| [morning-brief](skills/morning-brief) | Finds the latest daily brief and surfaces the action items first. | no direct calls recorded |

### Forks with our changes

| Skill | What it does | Use in the source setup |
|---|---|---|
| [typescript-discipline](skills/typescript-discipline) | Numbered TypeScript type-design rules with a report form. | no direct calls recorded |
| [engineering-principles](skills/engineering-principles) | One file per engineering principle, each with numbered checks. | attached by a review agent, not counted |
| [prototype](skills/prototype) | Throwaway prototypes that answer one logic or look-and-feel question. | no direct calls recorded |
| [proof-map](skills/proof-map) | A standing document on how to launch, drive and prove an app, plus upkeep. | no direct calls recorded |
| [explain-how](skills/explain-how) | Read-only walkthroughs of a subsystem and what to know before changing it. | no direct calls recorded |
| [merge-intent-resolution](skills/merge-intent-resolution) | Resolves a conflict in progress by recovering what each side meant. | used directly, 2 calls |
| [internal-technical-writing](skills/internal-technical-writing) | Sentence and structure rules for runbooks, READMEs (read-me files) and PR (pull request) text, with a cold-read test. | no direct calls recorded |

### Forks generalised from a private setup

| Skill | What it does | Use in the source setup |
|---|---|---|
| [blast-radius](skills/blast-radius) | Finds what a change could break outside its diff and proves it with one check. | attached by a review agent, not counted |
| [agent-instruction-audit](skills/agent-instruction-audit) | Read-only audit of agent instructions and repeated mistakes. | no direct calls recorded |
| [architecture-alternatives](skills/architecture-alternatives) | Compares two or three structurally different designs, then challenges the pick. | used directly, 1 call |
| [root-cause-diagnosis](skills/root-cause-diagnosis) | Read-only root-cause loop for bugs and regressions. | used directly, 2 calls |
| [wayfinder](skills/wayfinder) | Charts a goal too big for one session as a live map of decision tickets. Tickets mode needs the task-tracker operations listed in Vocabulary. | no direct calls recorded |

### Re-fork of a current upstream

| Skill | What it does | Use in the source setup |
|---|---|---|
| [no-mistakes](skills/no-mistakes) | The no-mistakes push gate from Kun Chen's project, with a short local contract added. | upstream tool, not counted |

## Vocabulary

Skills here name what they need in capability words instead of tool names, so they work with whatever your agent offers. If a capability is missing, a skill says which step it blocks and marks that step unverified.

| Word | Meaning |
|---|---|
| package | One skill folder: its `SKILL.md` and the files it points to. |
| run request | A step the skill does not run itself: the exact command, directory, inputs, expected result and evidence to bring back, handed to the orchestrator to run. |
| orchestrator | The main agent or session that reads a request, routes the work and attaches skills to tasks. With a single agent, that agent. If you are also the orchestrator, carry out run requests yourself after stating their effects, under the rules the skill sets for the orchestrator: a step that writes runs in an isolated checkout, never the shared working tree, and every step the skill calls irreversible goes to the owner first. |
| owner | The person who owns the project and makes the decisions the skill must not make for them. |
| `filesystem` | Read (and where a skill says so, write) files in the project. |
| `git-read` | Read-only git: status, log, diff, blame, history. Nothing that changes the tree, the index, refs or remotes. |
| `shell` | Run shell commands. Skills that say "read-only shell" limit it to search and listing. |
| `docs` | The owner's documents: notes, specs, plans and decision records, which may live outside the repository. |
| `review-page` | A page or message where the owner compares options and answers with real controls. Any equivalent works. |
| `task-tracker` | The project's task or ticket list. Read-only unless a skill says it files tasks. wayfinder's tickets mode files tickets: it needs to create a ticket with a chosen id, title, kind, body, blockers and priority, and to show a ticket's full state before and after each write. If your tracker assigns ids itself, map the approved logical keys to the ids it assigns. |
| `style-check` | A check of wording against the project's own style rules, where it has them. |
| `logs` | Read logs and run records. |
| `status` | Read the current state of the system or run (queues, jobs, health). |
| `user-decision` | Ask the owner a question and wait for the answer. |
| `subagent-orchestration` | Start separate agent contexts, tell when each is finished and collect their results. |
| `artifact-build` | Produce a file or build artifact through the orchestrator's normal tools. |
| `python-tooling` | Run Python scripts that ship with a skill. |

## Installing

Copy whole skill folders into your agent's skills directory, so each folder keeps its `references/` and any upstream notice files. Keep the repository's [LICENSE](LICENSE) (MIT, covers the originals and our changes) and [CREDITS.md](CREDITS.md) with the copies, for example in the directory above the folders, because the forks are MIT-licensed work by other authors and their notices have to travel with them.

Some skills load or name others. A required companion is installed with the skill; a related skill is optional.

| Skill | Required companions | Related skills |
|---|---|---|
| agent-instruction-audit | none | commit-and-push-gate, engineering-principles, no-mistakes, root-cause-diagnosis, session-handoff, typescript-discipline |
| architecture-alternatives | none | build-team, deeperreview, deepestreview, deepreview, engineering-principles, explain-how, prototype, root-cause-diagnosis |
| blast-radius | none | deeperreview, deepestreview, deepreview, engineering-principles, no-mistakes, root-cause-diagnosis |
| build-team | parallel-run-control-plane, run-close-pack | none |
| changelog-drafter | none | none |
| commit-and-push-gate | none | none |
| deeperreview | none | deepestreview, deepreview |
| deepestreview | none | deeperreview, deepreview |
| deepreview | none | deeperreview, deepestreview |
| engineering-principles | none | build-team, no-mistakes, prototype, root-cause-diagnosis |
| explain-how | none | root-cause-diagnosis |
| improve-loop | none | deepreview |
| internal-technical-writing | none | blast-radius, changelog-drafter, commit-and-push-gate, no-mistakes, run-close-pack |
| merge-intent-resolution | none | commit-and-push-gate, no-mistakes, root-cause-diagnosis |
| morning-brief | commit-and-push-gate | none |
| no-mistakes | none | none |
| parallel-run-control-plane | none | run-close-pack |
| proof-map | none | build-team, engineering-principles, no-mistakes, root-cause-diagnosis, typescript-discipline |
| prototype | none | architecture-alternatives, build-team, engineering-principles, explain-how |
| refine-pattern | none | none |
| root-cause-diagnosis | none | blast-radius, build-team, engineering-principles, explain-how |
| run-close-pack | parallel-run-control-plane | build-team |
| session-handoff | none | none |
| typescript-discipline | none | build-team, engineering-principles, root-cause-diagnosis |
| wayfinder | engineering-principles, prototype, root-cause-diagnosis | build-team, explain-how, morning-brief, parallel-run-control-plane, refine-pattern, session-handoff |

### Prerequisites outside this repository

- **no-mistakes** is a skill for Kun Chen's separate `no-mistakes` command-line tool (kunchenguid/no-mistakes). Install and configure that tool first, following its own documentation. If the `no-mistakes` command is missing, that is an installation problem, and the skill cannot help. If the command is installed but a run misbehaves, `no-mistakes doctor` reports what is wrong with the configuration.
- **build-team** relies on acceptance checks that you implement yourself: a spec readiness check, a stub-fail check, an assertion-diff check, a criterion-tag check and a run-manifest reporter for your test runner. [acceptance-checks.md](skills/build-team/references/acceptance-checks.md) specifies each as a contract. Without them build-team can still run as a team, but the frozen-suite gate is unverified and the build report must say so.
- Several skills use a test runner, git and a shell. `changelog-drafter` needs Python 3.

### Criteria skills

`typescript-discipline`, `engineering-principles`, `internal-technical-writing` and `blast-radius` hold criteria or a method. They activate when you or the orchestrator name the skill, or when it is attached to a task as a labeled input; an agent picking one on its own does not activate it. A worked example of such a task brief:

```text
Task: review the diff on branch feature/export for type-design problems.
Attached input (labeled): skills/typescript-discipline/SKILL.md
Report each numbered rule as met, failed, not applicable or unverified, with a file and line for each result.
```

## Credits and licence

Every fork is listed in [CREDITS.md](CREDITS.md) with its upstream skill, author, repository, pinned commit, licence line and what we changed. The licence notices of the upstream projects are kept in the skill folders that adapt them.

This repository is MIT licensed, see [LICENSE](LICENSE). Contributions need a DCO sign-off, see [CONTRIBUTING.md](CONTRIBUTING.md).
