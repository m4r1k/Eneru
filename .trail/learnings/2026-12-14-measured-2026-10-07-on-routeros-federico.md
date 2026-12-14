---
title: Measured 2026-10-07 on RouterOS 7.21.5 (CRS310)
author: Federico
date: 2026-12-14
id: l-e9b02a50
scope: repo
status: active
touches:
  - "tests/test_api_auth.py#test_read_json_body_non_timeout_read_error_is_bad_request.BrokenBody.read"
  - "tests/test_api_auth.py#test_read_json_body_timeout_is_bad_request.TimeoutBody.read"
  - "tests/test_cli_self_test.py#TestHttpJson.test_ok._Resp.read"
---

## Decided
Measured on the user's MikroTik CRS310-8G+2S+, RouterOS 7.21.5, read-group user `eneru-probe@192.168.178.4` (issue #128 follow-up):

- Valid command (`:put ok`, `/system identity print`): rc=0 every time (~50/50 runs).
- Any error (`true`, `:nonexistent`, `sh -c ...`, `export PATH=...; ...`): prints "bad command name"/"syntax error"/"expected end of command" but rc is **random 0 or 1** (a race, independent of piping). So a failed RouterOS command cannot be detected from the exit code.
- Auth failure: rc=255 (ssh's own).
- Quotes, `;`, `[...]` and time arithmetic survive the exec channel byte-for-byte.
- Both the 6.1.8 `export PATH` prefix and the 6.2.1 `sh -c` wrapper reject the whole line, so the real command never runs.

The user's routers must never be shut down (disruptive); only read-only probes via a `read`-group user. Related: project-v62-release-pr126

_From Claude Code's memory of this repo, last updated Oct 7._
