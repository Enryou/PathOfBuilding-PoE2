# PoBrowser2

Theorycraft Path of Exile 2 builds in the browser, on top of Path of Building's own calc engine, with Claude editing the same build live.

```
browser (web/client)  ──HTTP + live events──►  node server (web/server)  ──JSON lines──►  LuaJIT daemon (web/daemon)
Claude (web/bin/pob)  ──────────────────────►        127.0.0.1 only                    owns one headless PoB build
```

Every change, whether from you in the browser or from Claude via the CLI, is recalculated by PoB, logged with its stat deltas, undoable, and pushed live to every open page.

Also: Ctrl+K search across nodes, gems, items, uniques, config and stats; a node power heatmap on the tree; "if removed" impact for every item, gem and skill group; import from a PoB code, XML, a build file (PoB `.xml`, or the game's `.build`), or a pobb.in / poe.ninja link.

**Loadouts:** when a build has more than one PoB loadout, the top bar shows a **Loadout** menu that switches the tree, skills, items and config together (one undo step). The main skill stays the same if the other loadout has it. CLI: `web/bin/pob setLoadout '{"name": "Default"}'`.

## Run

Requirements: `luajit`, `node` 18+, system `zlib`, and the Lua 5.1 build of luautf8 (Arch: `sudo pacman -S lua51-luautf8`).

```bash
node web/server/server.js
```

Open the URL it prints (`http://127.0.0.1:49190/#t=…`). The token in the URL fragment authorises the page; it is not sent in requests' URLs and is dropped from the address bar after load.

### Portable archives (Linux, Windows)

`PoBrowser2-<version>-linux-x64.tar.gz` and `PoBrowser2-<version>-windows-x64.zip` contain everything needed: PoB's `src/` and `runtime/`, `web/`, Node.js, LuaJIT and lua-utf8. Unpack and run `start.sh` (Linux) or `start.cmd` (Windows); it opens the page in your browser (set `POB_WEB_OPEN=0` to only print the URL, `POB_WEB_PORT` for another port). Your builds, tokens and pathofexile.com sign-in are kept in `web/.state` inside the unpacked folder.

- Windows: unpack under your own user folder. Windows ignores the owner-only file modes used on Linux, so `web\.state` is only as private as the folder it is in. The executables are not code-signed, so SmartScreen may ask before running them.
- The launchers open the browser with a single-use launch code (`#c=…`), not the page token: a command line is readable by other local users on Linux (`/proc/<pid>/cmdline`). The page trades the code for the token once (`POST /api/claim`); after that, or after 60 s, the code is useless. A local user polling the process list could still claim it in that first moment; your page would then say "no token" and you open the printed URL instead.
- The tree art converter `web/bin/build-art` still needs python3, Pillow and zstd; without it the tree is drawn as vector shapes.

The archives are built by `.github/workflows/pobrowser2.yml` on every push to `web-ui`; a `pobrowser2-v<version>` tag also creates a draft release with both archives and `SHA256SUMS.txt`. Pinned versions are in `web/pkg/versions.env`. To build the Linux archive locally (needs Docker):

```bash
docker run --rm -v "$PWD/web/pkg:/pkg:ro" -v "$PWD/web/.cache/pkg:/out" quay.io/pypa/manylinux_2_28_x86_64 bash /pkg/build-native-linux.sh /out/native
web/pkg/fetch-node.sh linux web/.cache/pkg/node
web/pkg/stage.sh linux web/.cache/pkg/native web/.cache/pkg/node web/.cache/pkg local
```

`web/test/smoke.js <unpacked folder> --launcher` runs the archive's own smoke test (it deletes that folder's `web/.state`, and refuses to run on a git checkout outside CI).

### Character import from your account

**Import** also lists the Path of Exile 2 characters of your pathofexile.com account and imports one, the way PoB does: OAuth sign-in with PoB's public client `pob` (PKCE, callback on `http://localhost:49082`-`49084`), `GET /character/poe2/<name>`, then PoB's own importer. The sign-in opens in your browser; the server keeps the token in `web/.state/poe-account.json` (owner-only, plain text, like PoB's settings file) until you click **Sign out**. Only `account:profile` and `account:characters` are requested.

### In-game build planner

**Export** also offers a `.build` file for the in-game build planner, made by PoB's own exporter (`src/Modules/BuildExportPoE2.lua`): pick one loadout or all loadouts (one file each). The browser downloads it; move it into `Documents/My Games/Path of Exile 2/BuildPlanner/` (Steam on Linux: `~/.local/share/Steam/steamapps/compatdata/2694490/pfx/drive_c/users/steamuser/Documents/My Games/Path of Exile 2/BuildPlanner/`). Item slot notes become the in-game item notes. CLI: `web/bin/pob buildPlannerLoadouts`, `web/bin/pob exportBuildPlanner '{"loadout": 1}'` (an index from `buildPlannerLoadouts`, or `"*"` for all). When the set names don't pair up into loadouts, the active tree, skill set and item set are offered as "Current sets".

### Tree art (optional)

The passive tree draws PoB's own art (class and ascendancy backgrounds, node icons and frames) once it has been converted for the browser:

```bash
web/bin/build-art                  # latest tree version in src/TreeData (currently 0_5)
web/bin/build-art --version 0_4    # the version an older build uses; repeatable, or --all
```

Requirements: `python3` with Pillow built with WebP support (Arch: `sudo pacman -S python-pillow`; the script runs Python with `-I`, so a `pip install --user` Pillow is not seen), the `zstd` CLI, and `luajit`. It reads `src/TreeData/<version>/` (the `.dds.zst` texture arrays and PNGs listed in `tree.lua`) and writes WebP files plus a `manifest.json` to `web/.cache/art/<version>/` (gitignored, about 25 MB for 0_5). Re-running it only converts what changed. Without it, or when zoomed out, the tree is drawn as vector shapes and the tree toolbar says which command to run. Item card headers use PoB's `src/Assets` images directly.

## Game art and affiliation

This product isn't affiliated with or endorsed by Grinding Gear Games in any way.

Path of Exile game art is © Grinding Gear Games. PoBrowser2's own code in `web/` contains none of it. The portable archives include Path of Building's `src/` and `runtime/` unchanged, so they carry the game art Path of Building itself ships (`src/Assets`, `src/TreeData`), as Path of Building's own releases do. `web/bin/build-art` converts the copy that ships with Path of Building on your own machine into the local, gitignored `web/.cache/`, and the server only serves it to your own browser on `127.0.0.1`. Do not commit or publish `web/.cache/`.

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
- Every `/api` request needs a per-run random token in the `X-PoB-Token` header (no cookies, so no ambient CSRF). The one exception is `POST /api/claim`, which trades the launchers' single-use launch code for the page token.
- `Host` must be `127.0.0.1:<port>` or `localhost:<port>` (blocks DNS rebinding); a foreign `Origin` is rejected.
- `eval` (arbitrary Lua) needs the admin token, which never reaches the page.
- Untrusted text from builds (item names, mods) is only inserted with `textContent`; a strict CSP blocks inline scripts.
- Imported build codes are size-capped before and after decompression.
- `.build` files go through PoB's own importer: passive tree, skills and notes. The format has no character level, and items only as text hints, so those are not imported; gem levels are PoB's defaults. Files are size-capped, and the resulting build must pass the same XML checks as a build code.
- Game art under `/art/` is static and served without the token (images can't send headers): `/art/tree/<version>/<file>` from `web/.cache/art/` and `/art/pob/<file>.png` from `src/Assets/`. Paths must match a strict allowlist (`<digits>_<digits>` version; file names of letters, digits, `_ - .` only, no `..`, `%`, `\` or extra `/`), and the resolved file and its realpath must stay inside that directory (`server/artpath.js`).
- Link import makes the server's only outbound requests: GETs to `pobb.in` and `poe.ninja`, built from constants plus a strictly validated id (no client-controlled URL, no redirects followed, 10 s timeout, 2 MB cap, no cookies).

## Layout

- `daemon/pobd.lua`: boots PoB headless (mirrors `src/HeadlessWrapper.lua`), command loop, snapshot-based undo, autosave to `.state/current.xml`.
- `daemon/{stats,tree,skills,items,config,buildio,search}.lua`: commands and state per subsystem.
- `server/server.js`: no dependencies; spawns and restarts the daemon, serves the client, auth, events. `server/artpath.js`: `/art/` path validation.
- `bin/pob`: Claude's CLI. `bin/build-art`: converts PoB's tree art into `.cache/art/`.
- `client/`: plain ES modules, no build step.

Upstream files under `src/` are never modified, so `git merge upstream/dev` stays clean.
