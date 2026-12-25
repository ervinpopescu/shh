# Pi question cards for Shh

This opt-in Pi extension adds only the explicit `shh_ask` single-choice tool; it does not intercept Pi prompts, approvals, or other tools. Run it with `--no-session`: Pi otherwise saves tool arguments and results, including the question, options, and selected answer, to its session JSONL before the extension can intervene. It has no npm dependencies and requires Node.js built-ins plus Pi 1.7-compatible extension APIs.

## Start Pi

```sh
pi --no-session -e /path/to/integrations/pi-shh/extension.js
```

Run `/shh-link` and copy the opaque ID shown in the terminal. The socket starts on `/shh-link` or the first `shh_ask` call; it lives in `$XDG_RUNTIME_DIR/shh-pi/` or `~/.local/state/shh-pi/`, with a private directory and 0600 socket. Keep the extension loaded only in Pi instances you trust.

The executable is named `shh-pi-bridge` (without a `.js` suffix) and imports the sibling `runtime-path.js`. Shh runs it through the noninteractive SSH shell, so both `shh-pi-bridge` and `node` must be on that shell's `PATH`. Add the `integrations/pi-shh` directory and Node's bin directory to the remote shell startup configuration, or copy both `shh-pi-bridge` and `runtime-path.js` together into an existing `PATH` directory:

```sh
/path/to/integrations/pi-shh/shh-pi-bridge status INSTANCE_ID
/path/to/integrations/pi-shh/shh-pi-bridge answer INSTANCE_ID REQUEST_ID OPTION_INDEX
```

`status` prints bounded version-1 JSON. `answer` prints `{ "v": 1, "result": "accepted" | "stale" | "invalid" }`. The first phone/socket or terminal selection wins; pending questions expire after five minutes and are removed on abort or Pi session shutdown. `shh_ask` is not available in a concurrent pending request.

Pi and the helper must run as the same user and resolve the same runtime directory. In particular, if Pi has `XDG_RUNTIME_DIR` set, ensure the noninteractive SSH shell inherits the identical value; otherwise both use `~/.local/state/shh-pi/`. Runtime paths must be canonical, symlink-free paths. On hosts that expose OS aliases (for example, `/var` resolving to `/private/var`), configure the canonical path rather than the alias.

## Tests

```sh
node --test integrations/pi-shh/extension.test.js
```
