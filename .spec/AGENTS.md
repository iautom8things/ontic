# Working with these specs

- Every test that proves a requirement carries `@tag spec: "<requirement.id>"` and calls production code.
- Verify with `mix precommit` and `mix spec.check --base <base-sha>`. Host tiers: `make gates-host`, `make e2e` on homebox.
- A stage may edit the spec files it advances only to acknowledge requirement or scenario changes its own work makes.
- Decisions in `decisions/` are accepted; change one only with a new decision that supersedes it.
