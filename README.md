# My Custom NixOS Configuration

This configuration system is designed to be extremely modular and versatile, enabling its use across multiple systems without any modifications.

## Structure
The configuration is divided into several pieces:

### Modules
Custom NixOS modules that can enable various NixOS options. Each module can be enabled using the NixOS configuration syntax:
```nix
config.MODULES.<module-name>.enable = true;
```

### Users
Contains configurations for each user. Users can enable custom modules and modify NixOS options according to their preferences. Users can be enabled as follows:
```nix
config.USERS.<user-name>.enable = true;
```

### Profiles
Profiles allow combining multiple users or modules to streamline configurations. They can be enabled using the following syntax:
```nix
config.PROFILES.<profile-name>.enable = true;
```

### Hosts
Configuration for each physical machine, including hardware specifications. Host configurations can enable modules, users, and profiles as needed.

### GymLog
`gymlog.hp` is Tailscale-only, with no app token. The live plan is `/var/lib/gymlog-config/plans.json` (owner `hermes:gymlog`, mode `0640`). On startup, GymLog copies the old `/var/lib/gymlog/plans.json` there if the new file does not exist. Privately back up the live plan, `/var/lib/gymlog/logs.json`, and `/var/lib/gymlog-config/config.json`. Building hp requires authenticated access to the private GymLog GitHub input.

hp scrapes GymLog on loopback and remote-writes to akos01. In Grafana, open **Fleet → GymLog**. Hermes can update the plan and preferences in `/var/lib/gymlog-config`; workout history remains read-only. Its `set_preferences` tool controls rest seconds, weekday workout plans, and weigh-in days.
When replacing `plans.json`, edit it atomically in that directory and preserve mode `0640` so GymLog can read the replacement.

After a workout, Hermes can read `recent_workouts` and use `set_exercise_target` with the returned `exerciseKey` to set the next suggested weight. Omit both rep bounds to preserve the exercise’s existing range; use `target_kg: null` to resume using the last logged weights. The workout screen shows red ↓ below the band and green ↑ at or above its top, without displaying historical reps.

In `plans.json`, set `min` and `max` on an exercise to show a gray rep range until actual reps are entered. Set `warmupSets` to a list of 1-based set numbers (e.g. `[1, 2]`) to label them **W** and preserve the warm-up marker in workout logs.

The fleet applies `packages/gymlog-mobile-targets.patch` to the locked app source. Remove it when updating the GymLog input to a revision that includes the rep-range and warm-up UI changes.

### Zotero WebDAV
On a Tailscale-connected device, choose HTTPS and enter `hp.tail546fb.ts.net/webdav` in Zotero's WebDAV URL field. Zotero appends `/zotero/` itself. This uses the node's publicly trusted Tailscale certificate, but the route is tailnet-only and is not on Funnel or Cloudflare. Use the existing SFTPGo credentials.

For semantic search, install `/etc/zotero-ai-search.xpi` via **Tools → Plugins → Install Plugin From File** on the Zotero workstation. **Tools → AI Search** finds papers by title, abstract, or searchable PDF text. The workstation exports a one-way snapshot to the search host; it never syncs the live Zotero database. Only downloaded, Zotero-managed attachments are copied. Image-only PDFs need OCR before full-text indexing. The embedding provider receives the indexed text through OmniRoute, as it does for the Obsidian vault.

In Hermes, ask: “Find this paper in Zotero, read the PDF, and write an Obsidian literature note with page citations.” `zotero_search` finds papers, `zotero_item` resolves citation metadata and local read-only attachments, and the existing document tools read those files. Hermes writes the note to the existing synced vault, not to Zotero.

## Build System
A Makefile is utilized to simplify rebuilding, switching, and git operations. For assistance, run:
```bash
make help
```
