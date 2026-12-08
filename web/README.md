# PoBrowser2

Theorycraft Path of Exile 2 builds in the browser, on top of Path of Building's own calc engine, with Claude editing the same build live.

```
browser (web/client)  ──HTTP + live events──►  node server (web/server)  ──JSON lines──►  LuaJIT daemon (web/daemon)
Claude (web/bin/pob)  ──────────────────────►        127.0.0.1 only                    owns one headless PoB build
```

Every change, whether from you in the browser or from Claude via the CLI, is recalculated by PoB, logged with its stat deltas, undoable, and pushed live to every open page.

Also: Ctrl+K search across nodes, gems, items, uniques, config and stats; a node power heatmap on the tree; "if removed" impact for every item, gem and skill group; import from a PoB code, XML, or a pobb.in / poe.ninja link.

## Run

Requirements: `luajit`, `node` 18+, system `zlib`, and the Lua 5.1 build of luautf8 (Arch: `sudo pacman -S lua51-luautf8`).

```bash
node web/server/server.js
```

Open the URL it prints (`http://127.0.0.1:49190/#t=…`). The token in the URL fragment authorises the page; it is not sent in requests' URLs and is dropped from the address bar after load.

## Claude's CLI

```bash
web/bin/pob state
web/bin/pob allocNode '{"id": 6789}'
web/bin/pob eval 'return build.calcsTab.mainOutput.TotalDPS'
web/bin/pob eval --mut --label "test" '<lua that changes the build>'
web/bin/pob search '{"q": "life"}'
web/bin/pob nodePower '{"stat": "dps"}'          # chunked: pass back cursor + rev until done
web/bin/pob removalImpact '{"slot": "Ring 1"}'   # also gemImpact {group,gem}, groupImpact {group}
web/bin/pob importCode '{"code": "https://pobb.in/<id>"}'
```

`pob` reads `web/.state/token.json` (written by the server, mode 0600) and uses the admin token, so its changes show as "Claude" in the change log.

## Security model

- Binds `127.0.0.1` only.
- Every `/api` request needs a per-run random token in the `X-PoB-Token` header (no cookies, so no ambient CSRF).
- `Host` must be `127.0.0.1:<port>` or `localhost:<port>` (blocks DNS rebinding); a foreign `Origin` is rejected.
- `eval` (arbitrary Lua) needs the admin token, which never reaches the page.
- Untrusted text from builds (item names, mods) is only inserted with `textContent`; a strict CSP blocks inline scripts.
- Imported build codes are size-capped before and after decompression.
- Link import makes the server's only outbound requests: GETs to `pobb.in` and `poe.ninja`, built from constants plus a strictly validated id (no client-controlled URL, no redirects followed, 10 s timeout, 2 MB cap, no cookies).

## Layout

- `daemon/pobd.lua`: boots PoB headless (mirrors `src/HeadlessWrapper.lua`), command loop, snapshot-based undo, autosave to `.state/current.xml`.
- `daemon/{stats,tree,skills,items,config,buildio,search}.lua`: commands and state per subsystem.
- `server/server.js`: no dependencies; spawns and restarts the daemon, serves the client, auth, events.
- `client/`: plain ES modules, no build step.

Upstream files under `src/` are never modified, so `git merge upstream/dev` stays clean.
