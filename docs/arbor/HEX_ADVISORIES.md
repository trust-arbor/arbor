# Hex Dependency Advisories

Status recorded 2026-12-22, from `./bin/mix hex.audit` and an OSV query over
every tracked `mix.lock`. A package is listed under Residual Advisories when no
compatible patched release can be selected without a separate constraint or
dependency migration.

## Remediated in This Packet

The umbrella lock had ten affected packages. It moves those, and what has to
move with them:

| Package | From | To | Advisories |
| --- | --- | --- | --- |
| `phoenix_live_view` | 1.2.12 | 1.2.18 | CVE-2026-126334, CVE-2026-134907, CVE-2026-144442, CVE-2026-144882 |
| `phoenix` | 1.8.15 | 1.8.19 | CVE-2026-121807, CVE-2026-128361, CVE-2026-129344 |
| `plug` | 1.20.3 | 1.21.0 | CVE-2026-120287, CVE-2026-130409, CVE-2026-135639, CVE-2026-155471 |
| `mint` | 1.11.0 | 1.12.1 | CVE-2026-134902, CVE-2026-140329, CVE-2026-142018, CVE-2026-143856, CVE-2026-144881, CVE-2026-144982 |
| `hpax` | 1.1.0 | 1.1.1 | CVE-2026-129527, CVE-2026-139970, CVE-2026-144493 |
| `db_connection` | 2.10.2 | 2.10.3 | CVE-2026-133555 |
| `postgrex` | 0.22.4 | 0.23.1 | CVE-2026-139965 |
| `decimal` | 3.2.0 | 3.2.1 | CVE-2026-137152 |
| `idna` | 7.1.0 | 8.0.0 | CVE-2026-117678 |
| `yaml_elixir` | 2.12.2 | 2.13.1 | CVE-2026-140436 |

`phoenix_pubsub` 2.3.0 -> 2.4.1 follows `phoenix`. `swoosh` 1.28.1 -> 1.31.1 and
`jsv` 0.27.0 -> 0.29.1 follow `idna` 8.

The locks of the packages, their examples and the clients move to the same
versions. The lock of the standalone LLM example was further behind and also
moves `req_llm`, `cowboy`, `cowlib`, `jsv` and `plug_crypto` past their
advisories.

CVE-2026-126334 is reachable in Arbor. The dashboard checks the login in a
`live_session` hook, and a client that joined without its URL skipped the hook,
so a browser whose session had ended could still open a page.
`live_view_join_security_regression_test.exs` in `arbor_dashboard` joins that
way over a real channel frame.

`plug` 1.21 lowers the default body limit of its JSON and in-memory multipart
parsers from 8 MB to 1 MB.

### Requirements in `packages/`

A lock protects only the project it belongs to. Whoever depends on a package
gets what the `mix.exs` of the package allows, so the requirements in
`packages/` exclude the affected versions of the libraries they name.

## Residual Advisories

None. The advisories listed here on 2026-08-20 for `cowlib`, `decimal`, `req`
and `hackney` no longer apply to the locked versions.

## Verification

```text
./bin/mix hex.audit
```

It exits `0` for the umbrella and for every package, example and client project
with a lock of its own. OSV reports none of the 129 locked package versions as
affected.
