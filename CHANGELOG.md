# Changelog

Generated from the commit history by [git-cliff](https://git-cliff.org), so an
edit made here is lost. To change it, regenerate it:

```
git cliff -o CHANGELOG.md
```

and commit the result as `chore(changelog): regenerate`, the last commit of
the pull request. CI fails a pull request whose file differs.

## [0.1.0] - 2026-12-23

### CI

- Run on stacked pull requests

### Documentation

- Design ADRs and API sketch
- First-version status, deferred work and ADR details
- Design ADRs and API sketch (#1)

### Features

- Journal schemas and generated migration
- Durable gen_statem with recorded effects, leases and durable timers

### Miscellaneous

- Scaffold tsuzuki
- Drop the test directory placeholder

### Testing

- Keep the test directory so CT runs before the first suite

### Build

- Pin rebar3_sbom to a ref that reads {vsn, git}

