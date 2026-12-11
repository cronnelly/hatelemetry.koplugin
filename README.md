<p align="center">
  <img src="logo.png" alt="KOReader" width="320">
</p>

# HA Telemetry — KOReader plugin

> **This is a fork** of [hudsonbrendon/hatelemetry.koplugin](https://github.com/hudsonbrendon/hatelemetry.koplugin). It differs from upstream `main` (v0.4.0) in this:
> - **`frontlight_max` in every check-in**: the top of the device's frontlight scale (24 or 25 on a Kindle, 100 on a Kobo), so Home Assistant can end its frontlight slider there. Used by our fork of the integration, [cronnelly/ha-koreader](https://github.com/cronnelly/ha-koreader); upstream's integration ignores the field.
> - **Webhook only.** The legacy REST mode (sensors written straight into Home Assistant with a long-lived token) is removed, with its `token` setting, its *Entity prefix* menu item, `ha_client.lua` and `sensors.lua`. A `token` left in an existing `ha_config.lua` is ignored.
> - **Test connection works in webhook mode**: it sends a real check-in and shows Home Assistant's answer. Upstream's only tested the REST mode and reported "token is not set" to webhook users.
> - **A wrong `webhook_id` is reported as a failure.** Home Assistant answers 200 with an empty body for an id it doesn't know, which upstream counts as success.
> - **Pending plugin updates.** Where the [AppStore plugin](https://github.com/omer-faruq/appstore.koplugin) is installed, this plugin asks it every 3 days (the number of days is a menu setting), in a background process, which installed plugins have an update waiting, and sends the count and the names with every check-in. Home Assistant can ask for that check with a button. While something is pending it also looks, without network, whether the update has been installed, so Home Assistant follows within moments of KOReader restarting. Our fork of the integration shows them as `sensor.koreader_plugin_updates`. It uses AppStore's own update check (written against AppStore v1.15.0); if that changes, the fields are left out and check-ins go on as before.
> - **Realtime link (from v0.6.0, experimental).** With [our fork of the integration](https://github.com/cronnelly/ha-koreader), v0.10.0 or later, and that reader's *Realtime link* switch on in Home Assistant, the reader holds one connection to Home Assistant open while it is awake, and a command (a page turn, a message) arrives in about a second where it otherwise waits for the next check-in. A small helper process holds the connection (`rtlink.lua`, run with KOReader's own `./luajit`); when Home Assistant rings, it wakes KOReader through a named pipe that KOReader's input loop reads, and the plugin checks in. Nothing polls, the helper stops while the reader sleeps, and the timed check-ins go on as before. The helper tries a stream first (server-sent events); where the path carries none (a refusal, a proxy that holds it back, a stream cut short twice in a row) it uses long polls, and after more than 6 failed tries in an hour it stops trying. From v0.6.1 it is then started again at each check-in for a single try (one stream, and one long poll if that is refused or cut), silently, so the link comes back by itself within one check-in interval of the path working again; before that it stayed down until the reader next slept and woke. While Home Assistant is away or starting (an error from the proxy, or the empty answer it gives before the integration is loaded) it asks again slowly and doesn't count that. Every check-in tells Home Assistant how the link is held (`realtime`: `sse`, `long_poll` or `off`), because behind a proxy Home Assistant can't see a reader leave. A page turned from Home Assistant counts as somebody reading: it resets KOReader's sleep and dimming timers the way a touch does (page turns only, not the frontlight or a message). There is no setting on the reader. Tried on a Kindle only; a reader without `./luajit` (Android) never starts it.
> - **A command's result reaches Home Assistant at once (from v0.6.0).** The check-in that fetches a command reports the reader as it was before the command, so upstream shows the result only with the next timed check-in. After a command that changes something Home Assistant shows (frontlight on/off and level, warmth, a jump to a page or chapter, a bookmark, a sync request) this plugin checks in once more half a second later. Not after page turns (many, and the page number can wait), Wi-Fi, a message, suspend or restart. These extra check-ins share the ring check-ins' budget (60 in 10 minutes).
> - **Timed check-ins see the book you opened (from v0.6.0).** KOReader makes a new plugin object when a book opens or closes, and the timed check-in kept running on the one it started with. After a start in the file browser, every timed check-in therefore reported "no book" until the reader had slept once. It now goes through the object alive at that moment.
> - **Check-ins are on from the first start (from v0.6.0).** *Send telemetry on sleep/wake & open/close* and *Periodic updates while awake* are ticked by default; upstream ships both unticked, so a new reader sends nothing until someone finds the menu. A reader that has unticked either keeps it unticked.
> - **Its own releases, from v0.5.0.** Upstream's last release is v0.4.0; this fork's version numbers go on from there by themselves.
> - **A neutral example address in `ha_config.sample.lua`** (`homeassistant.example.com`), where upstream has its author's own server.
>
> To switch a reader from upstream's plugin to this fork, copy every `.lua` file of a release over the old ones (keep your `ha_config.lua`; `main.lua` needs the files added since: `plugin_updates.lua`, `realtime.lua`, `rtlink.lua` and `rt_proto.lua`), delete `ha_client.lua` and `sensors.lua`, and restart KOReader.

KOReader plugin that pushes reading and device **telemetry** from a Kindle (or any
KOReader device) to **Home Assistant**, and **applies commands** sent back from Home
Assistant — frontlight, warmth, wifi, page turns, on-screen messages and more.

Companion Home Assistant integration: **[ha-koreader](https://github.com/cronnelly/ha-koreader)**
— the native integration that receives this telemetry and exposes the entities/controls.

## How it works

On each check-in (sleep/wake, open/close a book, or a periodic loop) the plugin builds a
snapshot and posts it to the webhook of the
[ha-koreader](https://github.com/cronnelly/ha-koreader) integration, which exposes all
entities **and** returns control commands in the response.

> **e-ink note:** commands from Home Assistant are applied on the device's next check-in
> with WiFi on — not instant while the screen is off.

## Installation

Copy this folder into KOReader's plugins directory, keeping the `.koplugin` suffix:

```
koreader/plugins/hatelemetry.koplugin/
```

- **USB:** mount the device and copy to `/<device>/koreader/plugins/`.
- **SSH:** `scp -r` the folder to `/mnt/us/koreader/plugins/` (path may vary).
- **Zip:** download `hatelemetry.koplugin-vX.Y.Z.zip` from the [latest release](https://github.com/cronnelly/hatelemetry.koplugin/releases/latest)
  and unzip it into the plugins folder.

Then restart KOReader. The plugin appears under **Tools → HA Telemetry**, once `ha_config.lua`
exists (see below). It checks in by itself from then on: both of its send settings are on by default.

## Configuration

Copy `ha_config.sample.lua` to `ha_config.lua` (gitignored) and fill it in:

| Field | Description |
|---|---|
| `host` | Home Assistant host (e.g. `homeassistant.local`) |
| `port` | Port (e.g. `8123`, or `443` behind TLS) |
| `https` | `true` if Home Assistant uses HTTPS |
| `webhook_id` | The id at the end of the webhook URL that the integration shows when you add a reader. Treat it as a password: it is the only thing protecting the webhook. |

KOReader reads `ha_config.lua` when it starts: restart it after a change.

## Menu (Tools → HA Telemetry)

- **Send telemetry on sleep/wake & open/close** — push on lifecycle events. On by default.
- **Periodic updates while awake** — push on a timed loop. On by default.
- **Update interval (s)** — seconds between timed check-ins (300 by default).
- **Test connection** — send a real check-in now and show the result: success, or the reason
  (no network, a setting missing in `ha_config.lua`, Home Assistant's error, or a `webhook_id`
  it doesn't know). Commands waiting in Home Assistant are applied, as on any check-in.
- **Check plugin updates** — ask the AppStore plugin now which installed plugins have an
  update waiting (it shows the last count). Greyed out without AppStore. See below.
- **Plugin update check every (days)** — days between the online checks (3 by default,
  1 to 30).
- **Show current snapshot** — preview the data that would be sent.

### Plugin updates

With the [AppStore plugin](https://github.com/omer-faruq/appstore.koplugin) installed, a
check-in starts a check when the last one is 3 days old (a day old, if it failed or GitHub
left some plugins unanswered). *Plugin update check every (days)* in the menu changes the
3, from 1 to 30. The check runs AppStore's own update check in a background
process, so nothing appears on screen and the reader stays usable; the result is saved,
sent at once when it changed, and sent with every check-in from then on.

Between those checks, while an update is pending, the plugin looks again **without network**:
at the first check-in after KOReader starts and then every 15 minutes, AppStore compares
what is installed with what the last online check found. An update you install therefore
leaves the count as soon as KOReader has restarted. This look can only take plugins off the
list; a new release is found by the next online check, by *Check plugin updates* in the
menu, or by the *Check plugin updates* button our fork of the integration adds in Home
Assistant (the reader runs the check at its next check-in).

- Only plugins AppStore has **matched with a repository** are checked. One copied onto the
  reader by hand is not, until you match it in AppStore (*Updates* → *Match with repo*).
- The count is AppStore's: a release you told AppStore to ignore is not counted.
- Without a GitHub token in AppStore, GitHub answers 60 requests an hour per network; a
  check uses 1 to 3 per plugin. Plugins it could not ask about are reported as failed, not
  as up to date.
- A check still running when the reader goes to sleep is stopped and tried again a day later.

## Telemetry sent

| Field | Description | HA entity (ha-koreader) |
|---|---|---|
| `reading` | Book open / reading | `binary_sensor.koreader_reading` |
| `is_charging` | Device charging | `binary_sensor.koreader_charging` |
| `wifi_connected` | Wi-Fi connected | `binary_sensor.koreader_wifi` / `switch.koreader_wifi` |
| `battery_level` | Battery (%) | `sensor.koreader_battery` |
| `device_model` | Device model | device info |
| `book_title` | Book title | `sensor.koreader_book_title` |
| `book_author` | Book author | `sensor.koreader_book_author` |
| `book_series` | Series / collection | `sensor.koreader_book_series` |
| `book_format` | File format | `sensor.koreader_book_format` |
| `book_language` | Language | `sensor.koreader_book_language` |
| `chapter` | Current chapter | `sensor.koreader_chapter` |
| `progress_percent` | Progress (%) | `sensor.koreader_progress` |
| `current_page` | Current page | `sensor.koreader_current_page` |
| `total_pages` | Total pages | `sensor.koreader_total_pages` |
| `pages_left` | Pages left in book | `sensor.koreader_pages_left` |
| `pages_left_chapter` | Pages left in chapter | `sensor.koreader_pages_left_in_chapter` |
| `time_to_finish_book_min` | ETA to finish book (min) | `sensor.koreader_time_to_finish_book` |
| `time_to_finish_chapter_min` | ETA to finish chapter (min) | `sensor.koreader_time_to_finish_chapter` |
| `reading_speed_pph` | Reading speed (pages/h) | `sensor.koreader_reading_speed` |
| `reading_time_today_min` | Reading time today (min) | `sensor.koreader_reading_time_today` |
| `pages_read_today` | Pages read today | `sensor.koreader_pages_read_today` |
| `session_time_min` | Current session (min) | `sensor.koreader_session_time` |
| `total_time_min` | Lifetime time for the book (min) | `sensor.koreader_total_reading_time` |
| `annotations_count` | Highlights / notes (combined) | `sensor.koreader_annotations` |
| `highlights_count` | Highlights only | `sensor.koreader_highlights` |
| `notes_count` | Notes only | `sensor.koreader_notes` |
| `koreader_version` | KOReader revision | device `sw_version` |
| `frontlight` | Frontlight level, in the device's own scale (0–24 on a Kindle, 0–100 on a Kobo) | `sensor.koreader_frontlight` / `number.koreader_frontlight` |
| `frontlight_max` | Top of that scale | sizes the `number.koreader_frontlight` slider ([cronnelly/ha-koreader](https://github.com/cronnelly/ha-koreader)) |
| `plugin_updates` | Installed plugins with an update waiting, by the AppStore plugin (absent without it, and until the first check) | `sensor.koreader_plugin_updates` ([cronnelly/ha-koreader](https://github.com/cronnelly/ha-koreader)) |
| `plugin_update_list` | Those plugins: `name`, and `installed` / `available` version where known (20 at most; absent when none) | attribute `plugins` |
| `plugin_updates_checked`, `plugin_updates_failed`, `plugin_updates_at` | Plugins asked about, lookups GitHub did not answer, time of the check | attributes `checked`, `failed`, `checked_at` |
| `frontlight_on` | Frontlight on/off | `binary_sensor.koreader_frontlight_on` |
| `warmth` | Frontlight warmth | `sensor.koreader_warmth` / `number.koreader_warmth` |
| `last_seen` | Snapshot timestamp | attribute |

## Commands applied

Commands returned by Home Assistant are applied on the next check-in:

| Command | Effect |
|---|---|
| `show_message` | Show a text message on screen |
| `set_frontlight` | Set frontlight brightness |
| `set_frontlight_power` | Turn frontlight on/off |
| `set_warmth` | Set frontlight warmth |
| `set_wifi` | Turn Wi-Fi on/off |
| `page_turn` | Turn to next/previous page |
| `goto_page` | Jump to a specific page |
| `goto_chapter` | Jump to next/previous chapter |
| `toggle_bookmark` | Bookmark the current page |
| `set_dark_mode` | Toggle night mode |
| `suspend` | Put the device to sleep |
| `restart` | Restart KOReader |
| `refresh` | Refresh the e-ink screen |
| `sync_now` | Trigger a sync |
| `check_plugin_updates` | Run the online plugin-update check now (see [Plugin updates](#plugin-updates)); ignored without AppStore |

## Development

Tests use [busted](https://lunarmodules.github.io/busted/):

```bash
brew install luarocks && luarocks install busted
busted
```

CI runs the suite on every push/PR, and can be started by hand from the Actions tab (on
this fork GitHub doesn't start workflows on pushes). Tagging `vX.Y.Z` builds a plugin zip
and publishes a GitHub release where workflows run on pushes; here the release is made
by hand with the same zip.
