# AtomBots

A port of Beam Bots to AtomVM. Everything that can run on the ESP32 does, and the rest runs on the dev machine.
The plan, decisions and spike results are in `PLAN.md`. Read it
before starting a step. The first robot that uses this is in `../balance-bot`.

## Rules

- `bb` and `spark` run only at compile time on the laptop. Never pack them into an `.avm`. `packbeam --prune`
  still includes Spark, so exclude them explicitly.
- Runtime code must work on AtomVM: no Elixir `Registry`, `Logger` or `Regex`. Use Erlang's `:logger`.
- Nothing from the network goes through `binary_to_term`. Use the fixed binary codec.
- Run `packbeam` under OTP 29. OTP 27 can't read these beams.
- `bb` is pinned to 0.31.x, the version the step 0 spike checked.
- Code adapted from `bb` or `bb_mcuhub` keeps its attribution and SPDX headers.
- The AtomVM fork is in `../AtomVM`. Leave changes there uncommitted and suggest a commit message.
- Flash and bench-test from the laptop, not Livebook.
