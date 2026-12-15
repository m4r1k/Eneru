---
title: Reply directly inside Pullfrog and CodeRabbit PR review threads
author: Federico
date: 2026-12-15
branch: ci/coderabbit-gate-and-pullfrog
id: l-404c4367
scope: repo
status: active
src: agent
touches:
  - AGENTS.md
---

## Decided
Whenever Pullfrog or CodeRabbit leaves a review comment or opens a thread on a PR, reply directly inside that thread explaining what changed (with the commit SHA) or why a finding was declined or deferred. Never silently fix or ignore bot review threads without answering in-thread. Applies to every harness and model working on Eneru (also codified as Primary Directive #7 in AGENTS.md).

## Watch out
Answering only in chat or in a top-level PR summary leaves the inline thread unexplained for both the reviewer bot on re-review and future readers inspecting the PR history.
