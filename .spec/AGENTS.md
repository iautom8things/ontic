# Working with these specs

- Every test that proves a requirement carries `@tag spec: "<requirement.id>"` and calls production code.
- Verify with the test files you touched and `mix spec.check --base <base-sha>`. `bin/ontic-ship` runs the full suite once on the combined `main` commit.
- A stage may edit the spec files it advances only to acknowledge requirement or scenario changes its own work makes.
- Decisions in `decisions/` are accepted; change one only with a new decision that supersedes it.
