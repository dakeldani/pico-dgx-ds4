# AGENTS.md — instructions for agents working on this fork

This repo is `dakeldani/pico-dgx-ds4`, our fork of `Picom-code/pico-dgx-ds4`. The recipe
our 4x DGX Spark lane runs lives at `ds41f-4xgx10-switchless/` — its
[README](ds41f-4xgx10-switchless/README.md) is the authority on how the engine is built,
configured and served. **Follow the README's procedure first; this file only adds the
agent-specific rules and points at what our deployment actually pins.** `altar1-4xgx10-switchless/`
is a different recipe (a different model) in the same clone — do not confuse the two.

## Repo layout and pin lineage

- `origin` is `https://github.com/dakeldani/pico-dgx-ds4` (dakeldani's account; pushes need a
  token for that account). `upstream` is `https://github.com/Picom-code/pico-dgx-ds4`.
- The fork carried no commits of its own until 2026-12-01: upstream HEAD was `922dddb`
  ("docs: SPEED-Bench at 16 streams…"), and our lane ran exactly that build. Since 2026-12-01
  `main` is `4af1d65` = `922dddb` + one commit:
  - `4af1d65` — `Encoding`'s `#[default]` moved `V41` → `V41_1017` in
    `ds41f-4xgx10-switchless/frontend/src/encoding.rs` (usage text updated in `main.rs`), plus
    [ds41f-4xgx10-switchless/docs/lane-pin-1017.md](ds41f-4xgx10-switchless/docs/lane-pin-1017.md)
    documenting the pin and its evidence. `v4.1` stays available via `--encoding v4.1`.
- Work on a feature branch (`feat/<topic>`), compile-check (`cargo check` in
  `ds41f-4xgx10-switchless/frontend/` for front-end changes; the engine builds with
  `cmake -S engine -B engine/build && cmake --build engine/build`), then merge fast-forward to
  `main` and push both. Never force-push; never merge with a failing compile check.

## What our deployment pins (rank 0's box)

- **Chat encoding 1017** — DeepSeek-V4.1-Flash-1017 (`1bae0e10`) has been the served checkpoint
  since 2026-10-18. `dsfront enccheck` validated the port against the checkpoint's own
  `encoding.py`: 0 mismatches over 6,305 encode / 4,009 parse cases — that is why `4af1d65`
  makes 1017 the fork's default. Evidence: `docs/lane-pin-1017.md`.
- **Front-end args** — `DSGB10_FRONT_ARGS` in the serving profile carries the tokenizer and the
  served name, e.g. `--tokenizer $HOME/DeepSeek-V4.1-Flash-1017/tokenizer.json --model-name
  deepseek-v4.1-flash-1017 --encoding 1017`. With this fork's default the explicit
  `--encoding 1017` is redundant but harmless; keep it if your deployment mixes forks.
- **Rank paths** — `fleet.conf` / `fleet-uncensored.conf` on the boxes name each rank's weights,
  Engram shards/hashmap and spill directory (the two files differ only in those paths: the 1017
  lane spills to `~/dsgb10/spill/`, the uncensored variant to `~/dsgb10/spill-uncensored/`).
  They are box-specific and untracked on purpose — write your own from
  [`fleet/homelab.conf`](ds41f-4xgx10-switchless/fleet/homelab.conf); do not commit fleet data.
- **The running service** — binaries in `~/dsgb10/service/bin` on the boxes, started by
  `engine/server/service.sh`. Rebuilding or restarting the live lane is an owner decision; an
  agent changing this repo does not touch the running service unless told to.

## Build + serve (summary — the README's "How to use" has the full procedure)

1. Build on rank 0 only: `cmake -S engine -B engine/build && cmake --build engine/build -j4`
   (engine, `sm_121a`, CUDA 13.0) and `(cd frontend && cargo build --release -j4)`. The scripts
   copy the binaries to the other boxes at start.
2. Cut rank weight files, Engram shards and the hash map from the checkpoint (README steps 4–5).
3. Write your fleet file, export `FLEET=…`, verify the ring:
   `engine/server/ring.sh engine/comm/run4.sh engine/build/comm/ring_test`.
4. Start: `DSGB10_KEY_FILE=… DSGB10_FRONT_ARGS=… engine/server/service.sh start`; check with
   `service.sh status`, then a `/v1/models` + one-word chat probe. `service.sh stop` stops it.
5. Validate a build before trusting it: `golden/refhash.sh` hashes and
   `engine/server/tests/serve_test.py --ced` (17 checks) — README step 8.

## Discipline for agents

- **Plan and verify before applying.** This recipe has no DRY_RUN flag; the equivalent is doing
  the read-only checks first (read the README section, check current state, write down the exact
  commands), then applying once. Do not restart a working service to see whether an error goes
  away — diagnose from logs first.
- **One change per commit**, message says what and why. Two identical failures = stop and report
  the exact error, do not attempt a third workaround.
- **Only real changes count.** Do not push documentation of things nobody did, and do not edit
  upstream files "in place" to reconfigure a deployment — deployment values live in the serving
  profile (`DSGB10_FRONT_ARGS` / `DSGB10_ENGINE_ARGS`), the fleet file and `service.sh`'s
  environment, not in tracked recipe files.
- The owner decides what ships and when the lane restarts. When in doubt, ask.
