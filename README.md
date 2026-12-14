# AtomBots

[Beam Bots](https://hex.pm/packages/bb) on [AtomVM](https://atomvm.org). Everything that can run on the ESP32
does, and the rest runs on your dev machine.

- Describe the robot in Beam Bots' DSL, compiled on the laptop into plain data.
- Get a supervision tree that matches the robot's body.
- Arm and disarm it safely, with the ESP32 having the final say.

**Status:** just started. Nothing works yet. See [PLAN.md](PLAN.md).

## Development

Tool versions are pinned in `.tool-versions`.

```sh
mise install
mix deps.get
mix test
```

## License

Apache-2.0, the same as Beam Bots.
