# AtomBots plan

The first robot is the balance bot. Its robot file, apps, wiring and bench results are in `../balance-bot`;
see `../balance-bot/ATOMBOTS.md`.

## Status (14 Dec 2026)
- **`../balance-bot/COMPONENTS.md` updated** (217dd02): the ESP32-only option
  now lists Beam Bots as ported, instead of "No Beam Bots on board".
- **Prerequisite done (11 Dec):** both AtomVM branches were rebased on `release-0.7` (92a63351) and tested,
  then the PRs were opened against `release-0.7`:
  - [atomvm/AtomVM#2509](https://github.com/atomvm/AtomVM/pull/2509), `esp32-pcnt` (293ae0f0).
    `test_pcnt` passed on a classic ESP32 (ESP-IDF 5.5.4, built in Colima).
  - [atomvm/AtomVM#2510](https://github.com/atomvm/AtomVM/pull/2510), `timer-interval-functions`
    (e11594a9). Fixes #146. `test_estdlib` passed on the unix build and on OTP 27.
- **Step 0 done (11 Dec):** see "Step 0 results" under Steps.
- **Step 1 started (14 Dec):** this repo exists, with the tools and `bb` version pinned. Next are a trial
  `bb` upgrade (0.38.1 is out), the DSL extension, the `__robot__/0` emitter and the link codec.
- **Plan revised (14 Dec):** the link now uses authenticated binary packets instead of Erlang terms, a hung
  loop or VM now stops the motors, and the Erlang distribution spike is dropped. See "Link protocol",
  "Safety" and "Prior art".

## Context
We're porting everything we can of Beam Bots (`bb` 0.31.2) to AtomVM, and running the rest on the dev
machine. The port starts with:
1. Describing the robot in a declarative DSL.
2. A supervision tree generated from that description that matches the physical robot
   (robot → link → joint → sensors/actuators).
3. BB's safety model: arm/disarm, and disarm callbacks that don't need the component's process.

Transmissions are also in milestone 1. Estimators, controllers, custom states and commands, and parameters
follow in milestone 2, then pre-compiled kinematics. The dev machine compiles the DSL and runs the real BB
as a twin, for what can't run on AtomVM or doesn't need to: the dashboard, MCP, Nx kinematics and URDF export.

The goal is for the ESP32-only bot (phase 1 of the build plan) to get BB's structure without a Pi.

### What can and can't come over (checked against bb 0.31.2, spark 2.7.8 and our AtomVM fork)
- **Spark (the DSL library):** all of its work runs at `mix compile` on the laptop. The output is plain
  compiled functions in the robot module, e.g. `entities([:topology])` returning literal structs. AtomVM
  runs `.beam` files compiled on the laptop, so the DSL output works there. Spark itself never needs to
  run on the device. The one runtime trap is `Application.fetch_env`, used only for "configurable"
  options, so we don't use those.
- **BB's runtime can't come over.** It depends on:

| BB dependency | Works on AtomVM? | Replacement |
|---|---|---|
| `Registry` (naming, pubsub) | No. Elixir stdlib; needs ETS `select`/`match`, which AtomVM lacks | Registered atoms per component path, fixed at compile time; `:erlang.whereis/1` |
| `BB.PubSub` | – | `avm_pubsub` from eavmlib (see below) |
| `Logger` | No. The Elixir `Logger` module isn't in exavmlib | Erlang `:logger` (`libs/estdlib/src/logger.erl`) |
| `Regex` / `Spark.Options` runtime validation | No `re` NIF on AtomVM | Validation happens at compile time only |
| `localize` units (`~u(0.1 meter)`) | No. CLDR data, a native build step, 200 modules | Convert to SI floats at compile time |
| Nx kinematics | No | Pre-compiled kinematics (later; see below) |
| Splode errors, `:telemetry` | Untested; not needed | Plain `{:error, reason}` tuples |

- **AtomVM pieces we build on:** `supervisor` (one_for_one/one_for_all), `gen_statem`, `gen_server`,
  `ets` (new/insert/lookup/delete_object/update_counter), the `PCNT` module (our fork) and
  the Xtensa JIT.

### Decisions
- **Its own repo**, `~/Code/atom_bots` (Elixir app `:atom_bots`). The balance bot's robot module and
  ESP32 app go in `balance-bot/firmware/`.
- **DSL:** a Spark extension that runs at compile time only. It copies BB's entity syntax
  (link, joint, sensor, actuator, command, origin/axis/limit) from `bb/lib/bb/dsl/*.ex` (Apache-2.0;
  keep the SPDX headers). Step 0 checks whether BB's own extension can be used directly instead.
- **Milestone 1:** the tree + arm/disarm on the ESP32 with encoders and PWM. No IMU and no balance loop yet.

## DSL → plain data
- A final Spark transformer injects `def __robot__/0` into the robot module. It returns a **plain
  nested map** with atoms, floats and `{module, opts}` child specs, plus each component's precomputed
  registered name and pubsub topic. The runtime calls only `__robot__/0`, never Spark's accessors.
- Units are converted to SI floats in that transformer.
- Spark is a `runtime: false` dependency. Check that the `.avm` has no `Elixir.Spark.*` beams (`packbeam list`).

## Runtime on AtomVM
```
AtomBots.Supervisor (robot, one_for_one)
├── avm_pubsub            – registered as <robot>_pubsub
├── AtomBots.Runtime      – gen_statem: disarmed | armed | disarming | error; commands; safety
├── AtomBots.Deadman      – stops the motors if the loop hangs; feeds the hardware watchdog
├── AtomBots.Remote       – UDP commands + telemetry, link-timeout watchdog (outside the topology)
└── AtomBots.TopologySupervisor
    └── LinkSupervisor :body
        ├── link sensors
        └── JointSupervisor :left_wheel / :right_wheel
            ├── actuator :motor   (LEDC, DRV8871)
            ├── sensor   :encoder (PCNT)
            └── LinkSupervisor :<child link> (nested, as in BB)
```
- **Supervisor builders:** port `bb/lib/bb/{supervisor,topology_supervisor,link_supervisor,joint_supervisor}.ex`.
  Swap Elixir `Supervisor`/`Registry` for AtomVM's `:supervisor` and registered atoms
  (e.g. `:"balance_bot/body/left_wheel/motor"`).
- **PubSub = `avm_pubsub`** (`~/Code/AtomVM/libs/eavmlib/src/avm_pubsub.erl`). Our subscriber-monitor
  fix is merged upstream (PR #2450, on release-0.7). `AtomBots.PubSub` is a thin wrapper around it:
  - BB-style subtree subscribe `[:sensor, :body]` → subscribe to `[:sensor, :body]` and
    `[:sensor, :body, '#']`. Subscribing to `[]` (everything) → `['#']`. `'+'` comes free for one level.
  - Messages arrive as `{pub, Topic, From, Term}`. We use that format as is, with no BB message wrapper.
  - Message-type filtering happens in the subscriber.
  - `pub/3` is a `gen_server:call`, so use it for state changes and telemetry (≤ 50 Hz), never inside the loop.
- **Periodic work** (sensor polling, telemetry, watchdog) uses `timer:send_interval/3` and `timer:cancel/1`
  from the `timer-interval-functions` branch (7084194d: deadlines that don't drift, and the timer dies
  with its owner, so a restarted component leaves no timer behind). It's in PR #2510.
- **Safety, ported from `bb/lib/bb/safety.ex`:**
  - Actuators implement `disarm(opts)`, a function that doesn't need their process.
  - Components register with Runtime in `init`.
  - On disarm, or when any component crashes while armed, Runtime calls every `disarm/1` with a timeout.
    Any failure moves it to `:error`, which needs `force_disarm`.
  - Restarted components always start disarmed.
- **Safety beyond BB's:** BB's model covers crashes, not hangs. LEDC is hardware PWM, so if the loop or the
  VM hangs, the motors keep their last duty.
  - **Motor deadman** (`AtomBots.Deadman`, its own process): while armed, whatever drives the motors bumps a
    counter on each real cycle. In milestone 1 that's a small fixed-rate loop writing the `set_duty`
    setpoints; in milestone 2 it's the balance loop. If the counter stops advancing for the window
    (start with 100 ms), Deadman calls each actuator's `disarm/1` directly, then tells Runtime.
  - **Hardware watchdog:** Deadman feeds the ESP-IDF task watchdog (`esp:task_wdt_add_user/1` and
    `task_wdt_reset_user/1`, with panic on timeout). A hung VM or a dead Deadman resets the chip, and the
    bot boots disarmed. Nothing else feeds it.
  - **Gating:** disarm revokes the loop's direct hardware handles, and a write that arrives after disarm is
    refused. A balance loop that keeps commanding can't undo a disarm.
  - **Explicit arm:** fresh commands never re-arm the bot. Only `arm` does.
  - **Required safe action:** every actuator declares `:brake` or `:coast`. Leaving it out fails the compile.
  - **Progress, not packets:** each sensor carries a sequence number that advances only on a successful new
    read. A reading is untrusted until its number has been seen advancing.
- **Behaviours:** `AtomBots.Sensor`, `AtomBots.Actuator`, `AtomBots.Command`, `AtomBots.Controller` and
  `AtomBots.Estimator` (see "Other BB parts" for the milestone each one lands in).
- **Not yet ported (on the laptop twin for now):** check each one after milestone 2.
  - Command categories (limits on which commands run at the same time): probably plain state machine logic.
  - Motion/IK: BB's solver stays on the laptop. Closed-form IK for the ESP32 comes with pre-compiled kinematics.
  - Collision checks: may port as plain math, but could be too slow on the ESP32.
- **Laptop only:** URDF export, because it's a development tool.
- **Logging:** `:logger` directly.
- **Hot path (milestone 2):** components hand the loop direct hardware handles (PCNT unit, LEDC channel)
  at arm time. The loop publishes at a decimated rate. Milestone 1 only defines the interface.
- **Sim mode:** `opts[:sim]` swaps in fake components, so the same tree runs on the laptop BEAM and
  AtomVM's unix build.

## AtomVM build image
- Built from a local merge of `esp32-pcnt` and `timer-interval-functions` until their PRs merge
  (see Status). Afterwards, from the upstream release that contains both.
- Later (milestone 2): benchmark float math with the default double-precision image against
  `AVM_USE_SINGLE_PRECISION` (`src/libAtomVM/term_typedef.h:120`), with the Xtensa JIT on. The classic
  ESP32's FPU only does single precision.

## Link protocol (milestone 1)
Between `AtomBots.Remote` on the ESP32 and the laptop (a test script in milestone 1, `AtomBots.Twin.Link` in
milestone 2). It runs over UDP, and the packets can arm motors, so nothing from the network is trusted until
it's authenticated.
- **Codec:** `AtomBots.Link.Codec`, one module shared by both ends.
  - Fixed binary layouts with a version byte, decoded by pattern matching. Unknown or wrong-size packets are dropped.
  - **No `binary_to_term` on network data.** Its `safe` option stops new atoms, but not oversized terms,
    functions inside terms, wrong shapes or decoder bugs.
- **Parameters** travel as numeric IDs generated from the robot file. The ESP32 checks their bounds. The
  handshake includes a hash of the robot file, so a laptop and ESP32 built from different files refuse to connect.
- **Authentication:** HMAC-SHA256 on every packet, in both directions (`crypto:mac/4`), checked with
  `crypto:hash_equals/2` before the payload is decoded. The shared key is in NVS on the ESP32, and in an
  environment variable or untracked file on the laptop. It never goes in git.
- **Replay protection:**
  - The laptop's hello carries a nonce. The ESP32 replies with that nonce and a random session ID.
  - The HMAC covers the direction, session ID and sequence number. Only increasing sequence numbers are accepted.
  - A new session takes over only after a valid packet that uses its ID, so a replayed hello can't drop the
    live session. Taking over disarms first.
- **Acks:** commands and parameter sets carry a request ID. They're resent until acked, and applied once.
- **Telemetry** is fire-and-forget at a capped rate.
- **Watchdog feed:** only an authenticated packet with an advancing sequence number counts.
- **Not covered:** HMAC doesn't encrypt, so telemetry is readable on the WiFi. Jamming just causes a disarm.

## Laptop twin: real BB + bb_liveview + bb_mcp, mirroring the ESP32 (milestone 2)
The ESP32 runs AtomBots and has the final say on safety. The laptop runs the **real** BB with the
**same robot file**, started in twin mode. Each sensor and actuator in the laptop tree is a proxy for
its counterpart on the ESP32. `bb_liveview` and `bb_mcp` work unchanged, because the BB APIs they
call all run locally on the laptop:
- **Safety:** `BB.Safety.arm/disarm/force_disarm/state`
- **Commands:** `BB.Command.list/cancel/await`, `BB.Robot.Runtime.execute`
- **Parameters:** `BB.Parameter.list/set`
- **Joints:** `BB.Actuator.set_position`
- **State:** `BB.PubSub` messages

- **One robot file, two targets.** `BalanceBot.Robot` uses `BB`'s DSL plus our `AtomBots` Spark extension.
  - ESP32 target: the extension emits `__robot__/0` (plain data), as above.
  - Twin target (`MIX_TARGET=twin`): one of our transformers rewrites every sensor/actuator child spec
    into a proxy, `{AtomBots.Twin.ProxySensor | ProxyActuator, remote: path, orig: spec}`.
  - Visuals (box/cylinder/mesh) stay in the DSL for the dashboard's 3D twin. The ESP32 emitter drops them.
  - This depends on step 0 confirming that BB's DSL extension compiles together with ours.
- **`AtomBots.Twin.Link`** (laptop GenServer) owns the connection to the ESP32's `AtomBots.Remote`.
  - It forwards the ESP32's pubsub traffic into `BB.PubSub` under the same paths. Encoder counts are
    converted to `BB.Message.Sensor.JointState` (radians), so the dashboard's model animates and
    `bb_mcp`'s event buffer records them.
  - It sends a heartbeat. The ESP32's watchdog disarms if the laptop goes quiet.
- **Arm/disarm:** the twin transformer injects BB `arm`/`disarm` commands (`BB.Safety` routes through
  `__bb_arm_command__`). Their handlers ask the ESP32 and succeed only when it confirms.
  - Proxy actuators' `disarm/1` sends a disarm too.
  - If the ESP32 disarms on its own (watchdog, crash, error), Link calls `BB.Safety.disarm` on the laptop.
    The laptop mirrors the ESP32's state and never overrides it.
- **Parameters** (balance gains, limits): declared in the robot's `parameters` DSL.
  - The ESP32 gets their defaults through `__robot__/0`.
  - On the laptop, `BB.Parameter.set` (from the dashboard or MCP) publishes `[:param | path]`. Link
    forwards the change, and it takes effect on the ESP32 once the ESP32 acknowledges it.
  - Persisting them in ESP32 NVS comes later.
  - The ESP32 side is a small param table in `AtomBots.Runtime`, which the loop reads through ETS.
- **MCP for Claude:**
  - `bb_mcp` runs over streamable HTTP inside the twin app.
  - Register it with `claude mcp add --transport http balance-bot http://localhost:<port>/mcp`.
  - Tuning then goes through `set_parameter`, `get_state`, `query_events` (telemetry history) and
    `list_commands`/execute.
  - MCP access can arm a physical robot. Keep the bench rules: wheels up, current-limited supply, and
    the ESP32 watchdog. A parameter whitelist or limits in the DSL can bound what tuning can set.
- **Transport (decided): authenticated binary packets over UDP.** See "Link protocol". The laptop's
  heartbeat feeds the ESP32's link watchdog.
  - **Not Erlang distribution:** a connected node can run any code on the other one, including the laptop.
    The cookie is the only gate, and traffic isn't encrypted by default.

## Other BB parts
Design reference throughout: **`bb_nsk`** 0.1.3 (in the Hex cache), BB's balance bot for the Nerves
Starter Kit. Its `BB.NSK.Balance.Controller` has:
- A PD law on lean, plus a slow trim integrator on the setpoint.
- A `:fallen` state: brake past `fall_angle`; catch again only within `catch_angle` *and* below `catch_rate`.
- Commands `stand`, `fall` and `arm`.
- A tuning helper: median oscillation period → `kd = kp × period / 8`.

It runs at 100 Hz through pubsub. Ours can go further because we have encoders: full-state feedback on
wheel position/velocity plus lean/lean rate.

**Milestone 1**
- **Transmissions** (`bb/lib/bb/transmission.ex`): reduction, offset and direction in the DSL. The
  conversion constants are computed at compile time into `__robot__/0`. The motor ↔ joint conversion
  is plain arithmetic on the ESP32.
- **Messages:** the ESP32 publishes compact tuples, e.g. `{:joint_state, t_ms, pos, vel}`,
  `{:imu, …}` and `{:battery, v}`. `AtomBots.Twin.Link` converts them to `BB.Message.Sensor.JointState`,
  `Imu` and `BatteryState`. The tuple ↔ struct mapping lives in one module, shared by both sides.

**Milestone 2 (balancing)**
- **Estimators:** port `bb_estimator_ahrs` 0.2.2 (complementary, Mahony, Madgwick). It's plain Elixir
  with its own `ahrs/math.ex` and no Nx. Start with complementary for pitch. Add a wheel odometry
  estimator. On the ESP32, estimators run inline in the loop process, not through pubsub (hot path);
  they publish at the telemetry rate.
- **Controllers:**
  - `AtomBots.Controller` owns shared hardware buses: I2C for the IMU, and later the STS3215 servo UART.
  - Port `BB.Controller.Threshold` / `PatternMatch` as rules in the DSL, e.g. battery below the cutoff →
    `command(:disarm)`.
  - The balance loop itself is a controller, modeled on `bb_nsk`'s.
  - Drive commands set a target speed and yaw rate, never a torque or duty bias. A constant torque keeps
    accelerating the wheels until the bot falls.
- **Custom states and commands:**
  - States in the DSL (`:fallen`, `:standing`), with `allowed_states` and `next_state` on commands.
  - Commands take arguments, e.g. `drive speed: _, turn: _`.
  - The Runtime gen_statem grows these states. Command categories with concurrency limits
    stay on the twin for now.
- **Parameters in NVS:** gains and limits are declared in the DSL with bounds.
  - The ESP32 loads them from NVS at boot (`esp:nvs_*`; see atomvm_examples `EspNvs`), falling back to
    the `__robot__/0` defaults.
  - It writes them to NVS on an acknowledged set, rate-limited to save flash wear.
  - The bounds also cap what MCP tuning can set.
  - Port `bb_nsk`'s oscillation-period helper on the laptop side, as an MCP-visible command.

**Diagnostics and twin extras**
- **Diagnostics:** components report `:ok | :warn | :error` with a reason. Runtime marks a sensor
  `:stale` when its sequence number hasn't advanced within 3× its period. Diagnostics travel to the twin as messages,
  and a stale safety-critical sensor (the IMU while balancing) disarms.
- **Twin sim mode:** `BalanceBot.Twin` started with BB `simulation: :kinematic` and no Link, for
  dashboard and MCP work without the bot.
- **Physics simulation:** a `Plant` behaviour (commands in, sensor readings out, one time step per call),
  modeled on `BBMCUHub.Sim.Plant`. The first plant is MuJoCo on the laptop. The same balance code runs in
  simulation and on the bot, so gains get a first pass before any hardware is at risk. They still need
  tuning on the bot.
- **URDF export:** `mix bb.to_urdf` on the twin target, for use in other tools.

## Prior art: bb_mcuhub
[bb_mcuhub](https://github.com/lostbean/bb_mcuhub) (Apache-2.0), suggested by James, the creator of Beam Bots.
It links a BB brain on a Pi to ESP32 hubs running C, with generated wire code and an on-chip deadman. Its
example is a two-wheel balancing bot. It's close to our Pi + ESP32 option, while AtomBots puts the brain and the
balance loop on the ESP32 itself, so we borrow ideas instead of depending on it.
- **Taken:** the deadman on the motor chip, trusting progress instead of packets, loops that go silent on
  disarm, required safe actions, driving by speed and yaw rate, and the simulation interface.
- **Different:** its deadman re-arms when fresh commands resume. Ours needs an explicit `arm`.
- **Skipped:** the C generator and its drift tests (both our ends are Elixir and share one codec), CAN, the
  hub tree and COBS framing (UDP already keeps packets separate).
- Any code we adapt keeps its attribution and license header.

## Later: pre-compiled kinematics (after milestone 1; the balance bot doesn't need it)
1. **`AtomBots.Kinematics`:** joint origins folded to literal 16-float tuples at compile time. At runtime,
   a plain tuple-math chain walk, ported from `BB.Math.Transform` (already tuple-based, with no Nx in `compose/2`).
2. **Generated FK and Jacobian per chain:** the chain multiplied out as symbolic Elixir AST at compile
   time, constants folded, emitting `fk(chain, q1, q2)`.
3. **Compile-time lookup tables** for low-dimensional calibrated mappings (servo angle → wheel height on
   the wheel-legged bot).
4. **Closed-form IK per mechanism** (five-bar: two circle intersections) instead of BB's iterative solver.
   Closed chains can't be written in a tree topology anyway.

## Steps
0. **Spike, half a day:** compile a robot module with a minimal Spark extension (and try BB's own
   `BB.Dsl` extension), pack it, and run it on AtomVM's unix build. Check that `__robot__/0` reads back
   correctly and that no Spark beams are packed.
1. Create `~/Code/atom_bots` (done): a mise-pinned Elixir/OTP that AtomVM supports, with ExAtomVM for packbeam.
   Add the DSL extension and the `__robot__/0` emitter, with ExUnit tests on the emitted map. Add
   `AtomBots.Link.Codec` with its tests.
2. Runtime: the PubSub wrapper, the Runtime gen_statem with safety, Deadman, disarm gating, the required
   safe-action check, supervisor builders and sim components.
   ExUnit tests on the BEAM.
3. Run the sim tree on AtomVM's unix build (with the timer branch merged). Arm, kill an actuator, check
   that it disarms and the restarted process is disarmed.
4. ESP32 components (Drv8871 on LEDC, PcntEncoder), the hardware watchdog, and Remote (UDP with the
   codec, HMAC and sessions, plus the link watchdog). Add a way to write the link key to NVS.
5. The `balance-bot/firmware` app. Run `mix atomvm.packbeam` and flash the `.avm` from the laptop
   onto the custom image (no Livebook). balance-bot commits go straight to main.
6. (Milestone 2) Twin app `balance-bot/twin` (a Phoenix endpoint hosting `bb_liveview` and `bb_mcp`),
   `AtomBots.Twin.{Link, ProxySensor, ProxyActuator}`, and the twin transformer. Verify the arm round
   trip, a disarm that starts on the ESP32 showing up in the dashboard, and MCP `set_parameter`
   reaching the ESP32.

### Step 0 results (11 Dec 2026)
BB's own DSL works, so we don't need to copy its syntax.
- **Setup:** the robot module is `use BB, extensions: [Spike.AtomBots]`, a `body` link with two `continuous`
  wheel joints, each with a motor (with `transmission`) and an encoder. Our extension adds no sections,
  only a transformer that runs after `BB.Dsl.RobotTransformer` and injects `__robot__/0`. That function
  returns, per component: `{module, opts}`, a registered name such as
  `:"balance_bot/body/left_wheel/left_motor"`, a topic, the transmission and the joint origins.
- **On AtomVM's unix build** (packing only the robot module, an entry module and two stand-in components,
  23 KB, run with `atomvmlib.avm`):
  - `__robot__/0` reads back correctly, and `mod.disarm(opts)` through a child spec returns `:ok`.
  - BB's own `robot/0` works too. It's already in SI floats and holds only `BB.Robot*` structs (maps
    on AtomVM), with no Nx and no Localize. Our emitter reuses BB's builder for the unit conversion.
  - `__bb_states__/0` and `__bb_default_parameters__/0` work.
  - Spark's accessors (`spark_dsl_config/0`, `entities/1`) are `undef`. That's expected and fine,
    because the runtime only calls `__robot__/0`.
- **What step 1 has to handle:**
  1. `packbeam --prune` still packs 25 of Spark's 53 beams, because the robot module refers to them.
     The firmware pack has to exclude `spark` and `bb` explicitly.
  2. BB checks at compile time that component modules declare `@behaviour BB.Sensor` or `BB.Actuator` and
     define `options_schema/0`, so ESP32 components need both. `options_schema/0` calls Spark, so it's
     called only on the laptop.
  3. BB needs Elixir ≥ 1.19. The spike used Elixir 1.20.4 on OTP 29.1.2, which `release-0.7` supports.
     The `packbeam` escript has to run under OTP 29, because OTP 27 can't read the beams.
  4. The robot beam is 19 KB, mostly Spark metadata that nothing calls on the device. That's acceptable.
- **Not checked yet:** packing through ExAtomVM's `mix atomvm.packbeam` (step 1), and running it on
  the ESP32.

## Verification
- `mix test` in atom_bots: the DSL's emitted map and unit conversion, pubsub topic mapping, the
  arm/disarm state machine, and disarm-on-crash in sim. Also:
  - Link codec: every message round-trips, and random bytes never crash the decoder.
  - Link security: packets with a bad HMAC, and replayed, reflected or old-session packets, are rejected.
  - Disarm while a loop is still commanding: no motor writes afterwards, and only `arm` resumes them.
  - An actuator without a safe action fails to compile.
- AtomVM unix build: the same sim scenario, with the state transitions logged through `:logger`.
- On the ESP32, wheels off the ground, bench supply limited to 2.5 A (../balance-bot/MOTOR_TESTS.md):
  - Arm over UDP, drive each wheel with `duty`, and check that the encoder telemetry counts the right way.
  - Check that the motors brake on each of: (a) `disarm`, (b) the UDP sender stopping (the watchdog
    should fire within 500 ms), and (c) a crash forced in the motor process.
  - Suspend the loop process: Deadman stops the motors within its window.
  - Suspend Deadman: the hardware watchdog resets the chip, and it boots disarmed.
  - Check that the DRV8871 inputs stay low through reset and boot on the chosen pins. If not, change pins or
    add pull-downs.
- Measure HMAC time per packet on the ESP32, to check it fits beside the loop.
- Record heap use with the tree running, to set the memory budget for milestone 2.
