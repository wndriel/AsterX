# ASTERX — Boundary Edition v4.6

![Status](https://img.shields.io/badge/status-experimental-orange)
![Purpose](https://img.shields.io/badge/purpose-private%20testing-blue)
![Risk](https://img.shields.io/badge/live%20server%20risk-high-red)

> **Experimental client-side automation for controlled Roblox security testing.**
> Use only in a private test place that you own or are authorized to test. Do not
> run it in public games or against other players. It may violate Roblox or game
> rules and can result in account enforcement.

ASTERX v4.6 is a Luau research artifact for evaluating detection of client-side
movement, interaction, and automation patterns. It is designed for private,
authorized test environments and is not an anti-cheat bypass.

## Features

- **Movement and farming:** tween-based movement with speed variation and
  destination jitter, plus distance-checked coin interaction. Initial speed is
  28 studs/s.
- **Bag handling:** configurable bag limit and optional character reset when the
  limit is reached.
- **Kill Competition:** optional tool detection, target search, approach, and
  tool activation with a configurable cooldown. Keep this disabled unless
  testing in a controlled place with consenting participants or test dummies.
- **Calibration controls:** adjustable movement, interaction, and targeting
  settings for detector experiments.
- **Persistence:** configuration and counters can be saved to executor files;
  session-only behavior is used when file I/O is unavailable. Existing configs
  with the previous 52 studs/s starting value migrate to 28 on first load.
- **Interface:** Farm, Calibration, and About tabs; draggable window; a subtle
  animated radial background; a clean AsterX title; toast notifications;
  Insert toggles visibility.

## Requirements

ASTERX runs in a Roblox client executor environment and relies on executor APIs
for UI placement, touch interaction, and optional file persistence. Available
APIs vary by executor. Persistence requires `writefile`, `readfile`, and
`isfile`; without them, saved configuration and statistics are session-only.

## Setup for a private test place

1. Confirm you own the test place or have explicit authorization to test it.
2. Review the script and configure your detector and test environment first.
3. Load `AsterX.luau` only in that private test environment.
4. Press **Insert** to show or hide the interface.
5. Use the Farm and Calibration tabs to run the specific detector scenarios you
   intend to measure. Leave Kill Competition disabled unless your test specifically
   requires it.

Do not use this script in public matchmaking or on games you do not control.

## Configuration and saved files

The Calibration tab exposes movement, touch, bag, reset, and knife settings.
Use **SAVE CONFIG** to persist settings when the executor supports file I/O.
The script uses these files:

| File | Contents |
|---|---|
| `asterx_config.json` | Saved configuration |
| `asterx_stats.json` | Coin, reset, and knife-hit counters |

The script can also read legacy `voidhub_config.json` and `voidhub_stats.json`
files when no ASTERX file is available.

## Limitations

- This depends on executor-specific APIs and behavior; compatibility is not
  guaranteed.
- Coin and map discovery use game-specific names and structures, so other
  experiences may not match them.
- Client-side actions may be detected or rejected by server-side validation.
- No anti-detection, obfuscation, or account protection is provided.

## License

Provided as-is for educational and authorized private testing. No warranty is
provided. The user is responsible for complying with the rules of the test
place and the platform.
