<div align="center">

# WPRack

**A portable WordPress development stack for Windows: start the servers, create sites and catch mail and errors from one real-time runner.**

**Nothing gets installed on your PC.** No installer, no services, no admin rights: everything runs from this one folder.

Nginx · MySQL 8.0 · PHP 8.3+ · phpMyAdmin · Mailpit

Release: `v3.1.2` · formerly **localhost-wp**

![Sites](./dashboard/dashboard1.png)

</div>

---

## Contents

- [Why WPRack](#why-wprack)
- [Quick start](#quick-start)
- [Everyday use](#everyday-use)
- [Addresses and logins](#addresses-and-logins)
- [Features](#features)
  - [Sites](#sites) · [Mail catcher](#mail-catcher) · [Error catcher](#error-catcher) · [Network catcher](#network-catcher) · [PHP & MySQL settings](#php--mysql-settings) · [Desktop app](#desktop-app)
- [Troubleshooting](#troubleshooting)
- [Under the hood](#under-the-hood)
- [Screenshots](#screenshots)

---

## Why WPRack

| | |
|---|---|
| **Nothing installed on your PC** | No installer, no Windows services, no admin rights. Nginx, MySQL, PHP, phpMyAdmin, Mailpit and the app itself all run from this one folder, with your sites and databases. Copy it to another drive or PC, or delete it to remove the stack.¹ |
| **One click per job** | Start and stop the stack, create a site, back up databases, all from the app. No terminal. |
| **Safe for live copies** | Every email your sites send is caught locally, so a copy of a live site can't mail real customers. |
| **See what's wrong** | PHP errors and outgoing HTTP calls from every site are collected, grouped and linked to the code. |
| **Fast** | OPcache, PHP workers and MySQL cache are adjustable from the app, with live numbers. |

¹ Outside the folder the app keeps only a Start menu shortcut (Windows needs it to show notifications), and a sign-in entry if you turn on **Open WPRack when I sign in to Windows**.

**Requirements:** Windows 10 or later, nothing else. PowerShell is already part of Windows, and you don't need to install PHP, MySQL, XAMPP, Node or anything else first.

---

## Quick start

1. **Get the code**

   ```
   git clone https://github.com/Rafiansagar/WPRack.git
   ```

2. **Open the app.** Double-click **`control-panel.bat`**.

3. **Run setup.** On first run the app shows **Run setup**. Pick a PHP version (8.3.31 is preselected) and it downloads and configures Nginx, MySQL, PHP, phpMyAdmin, Mailpit and the app's own window. Progress shows in the Activity log.

4. **Start the stack** and click **New site**. Your WordPress site opens at `http://localhost:9001`.

After the first run you don't need the bat: use `WPRack.lnk` in the folder, the Start menu entry, or pin the window to the taskbar.

> **Coming from localhost-wp?** Only the name changed. Your folder, sites, databases, settings and taskbar pin stay as they are. The app renames its own shortcuts to WPRack the next time it starts; files inside the stack (`electron\localhost-wp.exe`, `scripts\php\localhost-wp.php` and others) keep their old names on purpose.

---

## Everyday use

| Where | What you do there |
|---|---|
| **Sites** | Create, open, back up and delete sites. Each site has its own page with Overview, Errors and Network tabs. |
| **Errors** | Every PHP error from every site, grouped, with stack traces and **Open in VS Code**. |
| **Mail** | The caught-mail inbox, and the mail catcher's on/off switch. |
| **Network** | Every internet call your sites make, how long it took, and blocking. |
| **Stack** | Services, live PHP and OPcache numbers, database login, addresses and folders. |
| **Settings** | General, Stack, PHP & MySQL, and Notifications. |

The tray icon starts and stops the stack, opens phpMyAdmin and the inbox, and shows the state: green when everything runs, amber while busy, no dot when stopped.

---

## Addresses and logins

| What | Address |
|---|---|
| Your sites | `http://localhost:9001`, `9002`, … one port per site |
| Static sites | `http://localhost/sites/<folder>/` (plain HTML, CSS and JS in `sites\<folder>`) |
| phpMyAdmin | `http://localhost:8080` |
| Mail inbox | `http://localhost:8025` (SMTP `127.0.0.1:1025`) |
| MySQL | `127.0.0.1:3307`, user `root`, no password |
| PHP FastCGI | `127.0.0.1:9000` |
| The app | `http://localhost:7070` (or the next free port) |

**Settings > Stack > Open site links using** switches links between `localhost` and this PC's network address, handy for testing on a phone. Links from MCP follow it too.

---

## Features

### Sites

- **New site** creates the database, installs WordPress, writes `wp-config.php` and an Nginx vhost, and picks the next free port.
  - **Site type** is **Single site** or **Multisite**. A multisite is a network of subfolder sites (`/shop`), installed and ready with the username and password you set in the popup (`admin` / `admin` unless you change them). Its address is the one chosen in **Settings** under **Open site links using**; the other address redirects to it. Cloning, exporting and importing keep the network working.
- One copy of WordPress (`_wordpress-latest.zip`) is kept and reused for a day, so most new sites need no internet and install in seconds. Downloads are tried 3 times and checked before use.
- If a new site fails, it removes what it created so you can try the same name again. A name that is already a folder in `sites` (a site or a static site) is refused.
- **Clone site** (in a site's **⋯** menu) copies a site's files and database under a new name and port, for example to test a plugin update on a copy. The original is only read.
  - Its addresses are changed to the new port everywhere in the database, including serialized data (widgets, theme and plugin settings) and the escaped form page builders use, so nothing breaks. Folder paths saved by plugins are updated too.
  - `node_modules` folders are left out unless you tick **Include node_modules**: the site runs without them, and `npm install` rebuilds them. `vendor` and `.git` are copied; cache folders (`wp-content/cache`, Elementor's CSS) are skipped and rebuild themselves.
  - **Clean up the copy's database** (ticked by default) cleans the copy, never the original, before its addresses are changed, then optimizes its tables. See below for what it removes.
  - The database is copied as table files (MySQL's transportable tablespaces), which is fast even on a hard disk; each table of the original is paused for writes only while its file is copied.
  - If it fails, it removes the new folder, database and Nginx config.
- **WP admin opens logged in** as the site's first administrator; **Log in as…** in a site's **⋯** menu picks another. The app writes a one-time code to `config\login-codes\` (60 seconds, single use) and opens the site's own address with it; `scripts\php\admin-login.php` logs in with WordPress's own login cookie. No plugin, and nothing in the site's files or database changes. A used, expired or made-up code is ignored. Turn it off in **Settings > Stack**.
- **Clean up database** (in a site's **⋯** menu) removes WordPress's leftovers from that site: revisions beyond the latest 3 per post (or 0, 1, 5, 10), auto-drafts, trashed posts and comments, spam, orphaned post, comment and term data, and expired transients. It can then optimize the tables, rebuilding them at their real size (deleting rows alone doesn't shrink MySQL's files).
  - The dialog counts each item first; nothing is removed until you confirm.
  - A backup always runs first, into `sites\<site>\sql\`, and nothing is cleaned if it fails.
  - Only WordPress's own leftovers are touched: plugin tables, settings, users and unexpired transients never are. In a multisite, every site of the network is cleaned. Each item is all or nothing, and an optimized table is swapped in only when its rebuild is complete.
- **Backups:** databases are backed up when you stop the stack (or ask each time, set in **Settings**), and on demand per site. They go to `sites\<site>\sql\`, keeping the latest 5 of each site (2 to 100, set in **Settings > Stack**).
- **Restore database** (Backups card or **⋯** menu) puts one of a site's backups back, and can back up the current database first. The backup is loaded completely before it takes the site's place, so a broken one changes nothing.
- **Reset site** (**⋯** menu) gives a site a fresh WordPress database, with its title, address, first administrator and files kept, and the current theme and plugins activated again. **Advanced** can delete only transients, theme options or custom tables, and plugins, themes or uploads, for good or into the site's `recycle` folder. A multisite can't be reset; delete it and create a new one.
- **Export site** (**⋯** menu) puts a site's files and database in one zip in the `exports` folder. **Import site**, next to **New site**, makes a new site from that zip with its own name and port, on this PC or another, its addresses updated as Clone does. It never overwrites a site.
- **npm tab** (on a site's page) lists each plugin and theme with a `package.json` (in its own folder or one level down), on a Plugins and a Themes tab, with whether its `node_modules` is installed and each of its scripts with a **Run** button, plus **npm install**.
  - **Run** opens the script in a cmd window of its own, in that folder. The window is the terminal: its colors, prompts and Ctrl+C. It stays open at a prompt afterwards with the same Node.js, for more npm commands. WPRack doesn't track or stop it.
  - It uses the PC's own Node.js. Without one, **Download Node.js** puts the newest LTS in the stack's `node` folder (checked against nodejs.org's checksum); nothing is installed, and it keeps its npm cache there too. Once Node.js is installed on the PC, that one is used.
- **Automatic backup** (**Settings > Stack**, off at first) backs up your sites every few hours, daily or weekly at a set time. It runs while WPRack is open (the tray is enough) and the stack is running, never starts the stack itself, and makes up for missed times with one backup a couple of minutes after the stack next starts.

### Mail catcher

Every email your sites send (password resets, contact forms, WooCommerce orders) lands in a local [Mailpit](https://mailpit.axllent.org) inbox instead of going out.

- Works without a plugin: PHP's mail goes to the catcher, and SMTP plugins such as WP Mail SMTP and Easy WP SMTP are switched to it without touching their saved settings.
- New mail pops up a Windows notification; clicking it opens the inbox.
- Turn it off on the **Mail** page, or from the tray, and your sites send mail the normal way again.

<details>
<summary>How it works, and what it can't catch</summary>

- `php.ini` points PHP's mail at `127.0.0.1:1025`. `scripts\php\mail-catcher.php`, loaded before every request, forces WP Mail SMTP (`WPMS_ON` / `WPMS_MAILER`) and Easy WP SMTP (`EASY_WP_SMTP_ON` / `EASY_WP_SMTP_MAILER`) to PHP mail through their own constants, and switches any other SMTP mailer back to PHP mail just before sending.
- A site on `localhost` sends from `wordpress@localhost.test`, because WordPress rejects `wordpress@localhost`. A From address set by a site or plugin is kept.
- **Not caught:** plugins that send through a web API themselves (Post SMTP, FluentSMTP with an API mailer). Set their mailer to PHP / Default on local copies.
- Turning it off restores PHP's defaults (`SMTP = localhost`, `smtp_port = 25`) and stops loading `mail-catcher.php`. PHP restarts for about a second. The choice is kept in `config\mail-catcher.txt`.
- Mail is kept in `mailpit\mailpit.db` between restarts. Mailpit's version is `mailpit.version` in `versions.json`.

</details>

### Error catcher

Every PHP error from every site, in one place: **Errors** in the sidebar, and an **Errors** tab on each site.

- Grouped by message, file and line, with how often and when. Fatal errors are red, warnings amber.
- Click a row for the stack trace, the request that caused it, and **Open in VS Code** at that line.
- Alerts pop up as errors are caught. **Settings > Notifications** picks the level (Fatal only by default), and a site's **Errors** tab can mute its alerts.

<details>
<summary>Details</summary>

- It only watches. `debug.log`, on-page errors and WordPress's "critical error" page behave as before. With **Debug mode** off, WordPress hides notices and deprecations, so they aren't recorded; neither is anything silenced with `@`.
- The same error alerts at most once in 10 minutes, and nothing pops up while that error list is on screen. A fatal alert stays until closed, with a sound.
- Stored per site in `logs\errors\<site>.jsonl` (rolled to `.old.jsonl` at 4 MB). On/off is kept in `config\error-catcher.txt` and applies to the next request.

</details>

### Network catcher

Every call your sites make to the internet through WordPress (update checks, licence checks, APIs, remote fonts): **Network** in the sidebar, and a **Network** tab on each site.

- **Calls** shows each request: status, time (amber from 2 s), size, and the plugin or theme that made it.
- **Hosts** groups them per host, with average and slowest times.
- **Blocking:** *Log only* (default), *Block slow hosts* (an hour, after a 5 s call or a timeout), or *Block all external* (as if offline). A blocked call fails at once, so the page stops waiting on it.

<details>
<summary>Details</summary>

- Calls to this PC, private addresses and the site itself are never blocked. Local calls (WP-Cron, the site calling itself) are hidden unless you show them.
- Values that look like secrets (`key=`, `token=`, `license=`, …) are masked before anything is written.
- It sees WordPress's HTTP API (`wp_remote_get`, `wp_remote_post`, …), which core, plugins and themes use. Direct cURL or `file_get_contents` calls aren't seen.
- Stored per site in `logs\network\<site>.jsonl`. Rules are in `config\network-rules.json`, on/off in `config\network-catcher.txt`.

</details>

### PHP & MySQL settings

Change them in **Settings > PHP & MySQL**; see the live numbers on the **Stack** page.

| Setting | What it does |
|---|---|
| OPcache | Keeps compiled PHP in memory, so pages load much faster. Code edits still show at once. |
| Keep cache after restart | Saves compiled files in `opcache-cache`, so the first page after a restart is faster too. |
| OPcache memory / max files | Room for the cache, shared by all sites. |
| PHP workers | Requests PHP handles at once. When all are busy, requests wait, and Nginx gives a 504 after 60 s. |
| Memory limit, upload size, execution time | PHP's `memory_limit`, `upload_max_filesize` / `post_max_size` (and Nginx's body limit), `max_execution_time`. |
| MySQL cache | `innodb_buffer_pool_size`, changed live without a restart. |
| MySQL mode | **WordPress-friendly** (the default) accepts WordPress's `0000-00-00` dates, so database dumps from XAMPP, hosts and plugins import in phpMyAdmin. **MySQL 8 strict** refuses them ("Invalid default value"). Sites work the same either way; changed live. |

Nothing is changed by default: each setting shows the stack's own value until you change it, and **Reset** puts it back. A PHP change restarts PHP for about a second.

<details>
<summary>How the settings are applied</summary>

- A fresh setup gives: OPcache off, 4 workers, memory limit 128M, execution time 30 s, uploads 64M, MySQL cache 128M, WordPress-friendly MySQL mode.
- **Moving databases:** the stack's MySQL starts with `sql_mode` `STRICT_TRANS_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION` (as XAMPP's MariaDB and most WordPress hosts), and setup sets `collation-server=utf8mb4_unicode_ci`, so tables use collations XAMPP, MariaDB and hosting servers all know. Dumps go both ways without edits.
- Only changed settings are saved, in `config\php-tuning.json`. `php.ini` and `my.ini` are never edited, so setup and PHP version switches don't undo them.
- PHP reads them from `config\php-ini\localhost-wp.ini` after `php.ini` (`PHP_INI_SCAN_DIR`, set by `start-php.ps1`). MySQL gets `--innodb-buffer-pool-size` at start and `SET GLOBAL` while running. The upload size also sets Nginx's `client_max_body_size`.
- OPcache turned on here checks files for changes on every request (`opcache.revalidate_freq=0`). **Clear cache** empties memory and the `opcache-cache` folder.

</details>

### MCP

Any AI app on this PC that supports MCP over HTTP can work with your sites: ask it why a site is broken, what is in its database, or to clone a site before you try something.

| Tools | |
|---|---|
| **Read** | `stack_info`, `list_sites`, `site_info`, `list_errors`, `read_log`, `list_mail`, `read_mail`, `network_calls`, `query_database`, `check_cleanup`, `list_npm_scripts`, `job_status` |
| **Open on your screen** | `open_site`: the site, WP admin (logged in), its folder, or VS Code |
| **Change** (off by default) | `create_site`, `clone_site`, `backup_site`, `clean_database`, `run_npm_script`, `set_debug`, `set_catcher`, `change_setting`, `stack_control` |

1. In **Settings > MCP**, click **Turn on MCP** (it's off by default).
2. Click **Connect** next to your app: Claude CLI, Codex, OpenCode, Cursor or VS Code. If the app isn't on this PC, its row says so. For any other app, copy the JSON under **Another app** into its MCP settings.
3. Start a new session in the app and ask "how many sites do I have in WPRack?". **Last used** on the same page shows that it got through.

- WPRack has to be open; the tray is enough.
- **Allow changes** turns on the change tools. Deleting, resetting and restoring a site are not there at all; do those in WPRack.
- What an app reads (logs, mail, database rows) is sent to that app and the AI behind it. Keep that in mind for sites with real customer data.
- `query_database` runs as the MySQL user `wprack_read`, which can only read. WPRack makes it the first time. A query is stopped after 5 seconds.
- `change_setting` is the **PHP & MySQL** page of Settings, with the same choices, one setting at a time. `stack_control` starts, stops, restarts, or reloads Nginx.
- An AI app can't change WPRack's own settings: MCP and its key, one-click login and automatic backups. Nor can it turn the mail catcher off.
- `clean_database` is **Clean up database** from the site's menu: it backs up first, and the AI app has to name what to remove. `check_cleanup` only counts.
- `run_npm_script` runs only scripts that are in a plugin's or theme's `package.json`, or `npm install`. It runs hidden, one job at a time, and the AI app gets its output (`logs\npm\mcp-output.log`). It is stopped after 5 minutes without output or 20 minutes in all. Watchers and dev servers open in a cmd window instead.
- **Connect** adds one `wprack` entry to the app's own settings for your Windows user, and **Remove** takes it out. Before it changes a settings file, WPRack copies it to `<name>.wprack-backup` next to it. That copy can hold keys, like the file itself.
- "Connected" means connected from this page. WPRack doesn't notice when you take it out in the app itself.
- The key is kept in `config\mcp-key.txt`, not in git. After **New key**, click **Connect** again for each app.
- The address only works on this PC, so ChatGPT and Claude's custom connectors, which call from the internet, can't use it. Apps that only start MCP servers as programs (stdio) need a bridge such as `mcp-remote`.
- If 7070 was taken when WPRack started, it uses the next free port. Click **Connect** again so apps get the new address.

### Desktop app

The app is a portable Electron window (in `electron\`, nothing installed) with a tray icon.

- Closing the window hides it to the tray; **Quit** leaves the stack running.
- Long jobs show progress on the taskbar button, and a notification when they finish in the background.
- When Windows shuts down with the stack running, the app stops it cleanly first (logged in `logs\shutdown.log`).
- It checks GitHub for new releases every few hours.
- Each site's **⋯** menu has **Open in VS Code** when VS Code is installed.

<details>
<summary>Shortcuts, several stacks, and Electron updates</summary>

- Open the app with `WPRack.lnk`, `electron\localhost-wp.exe`, the Start menu entry, or a taskbar pin. Each stack folder is its own app with its own profile (`electron\userdata`) and pin.
- After the folder is renamed, moved or copied, the app points `WPRack.lnk` and its Start menu entry at the new place and removes the old folder's entries (only when that folder is gone from a drive that is plugged in). A taskbar pin has to be made again.
- The exe gets the name **WPRack - &lt;folder&gt;** and the WPRack icon, for Task Manager, notifications and the taskbar. Without that, Electron calls itself "Electron" and makes its own Start menu entry with no icon. `scripts\helper\brand-electron.ps1` does it with rcedit, Electron's own tool (checked by SHA-256), only while the app is closed: from `control-panel.bat`, from setup, or right after the app quits when the folder name changed. It patches a copy, checks that the copy starts, then swaps it in.
- What the app's shortcut clean-up removed is listed in `electron\userdata\shortcuts.log`.
- **Several stacks on one PC** share ports, so one runs at a time. Each app takes its own port (7070 or the next free one), only counts services whose `.exe` is in its own folder, and refuses **Start** while another stack runs, naming its folder.
- If the Electron download fails, `control-panel.bat` falls back to an Edge app window. To add or upgrade Electron (checked against its SHA-256 list; version is `electron.version` in `versions.json`):

  ```
  powershell -ExecutionPolicy Bypass -File scripts\helper\get-electron.ps1
  ```

</details>

---

## Troubleshooting

<details>
<summary><b>A page shows 504 Gateway Time-out</b></summary>

Every PHP worker was busy for 60 seconds, usually with slow calls to outside servers. Check the **Stack** page (workers busy) and **Network** (slow hosts). Raise **PHP workers** in Settings, or turn on **Block slow hosts**.

</details>

<details>
<summary><b>The first page load is slow</b></summary>

- After a restart: turn on **OPcache** and **Keep cache after restart**.
- After a site sat unused for hours: WordPress catches up on update checks and scheduled jobs on that visit. **Network** shows which outside calls it made.
- Windows Defender scans every PHP file it reads. Excluding the stack folder in **Windows Security > Virus & threat protection > Exclusions** helps (needs admin rights).

</details>

<details>
<summary><b>New site failed</b></summary>

It cleans up after itself, so try the same name again. A download is retried 3 times; if the internet is down, an older saved copy of WordPress is used when there is one.

</details>

<details>
<summary><b>Start refuses because another stack is running</b></summary>

Stacks share ports. Stop the other one from its own app (the message names its folder).

</details>

<details>
<summary><b>Renamed, moved or copied the stack folder</b></summary>

Setup writes the folder's full path into the Nginx, MySQL, PHP and WP-CLI settings. Quit the app, rename or move the folder, then open the app from the new place with `control-panel.bat` (the old shortcuts point at the old folder).

The app sees that the settings point elsewhere, says where the folder was moved from, and offers **Fix paths** instead of **Start**:

- The old path is changed to the new one in `nginx\conf\nginx.conf`, every site's `config\nginx\*.conf`, `mysql\my.ini`, `php\php.ini`, `config\php-ini\*.ini` and `wp-cli\wp.bat`. Nothing else is touched, and a neighbour like `E:\localhost-wp-8.5` never matches `E:\localhost-wp`.
- Each changed file is copied to `config\path-fix-backup\<time>\` first. If one can't be written, the ones already changed are put back.
- Then the stack starts. With **Also fix the folder path in site databases** ticked, each site whose database holds the old path (a plugin's saved settings, for example) is backed up to its `sql` folder and updated, serialized data included. Only this stack's own MySQL is used.

Pin the app to the taskbar again afterwards. Shortcuts you copied elsewhere yourself, and a caching plugin's own files, may still name the old folder.

</details>

---

## Under the hood

<details>
<summary><b>What setup does</b></summary>

- Downloads Nginx, MySQL, PHP (NTS, your chosen version), phpMyAdmin, Mailpit and Electron. Existing folders aren't downloaded again; to change PHP, delete `php\` and run setup.
- Configures `php.ini` (extensions, uploads, mail), `my.ini` and MySQL's data folder, the Nginx configs and phpMyAdmin.
- To skip download time, extract the packages from the URLs in `versions.json` into `nginx\`, `mysql\`, `php\` and `phpmyadmin\` first.

</details>

<details>
<summary><b>Versions</b> (<code>versions.json</code>)</summary>

All versions and download addresses live in `versions.json`; the scripts hold none.

| Key | Meaning |
|---|---|
| `php.default` | PHP version preselected in setup (`8.3.31`) |
| `php.min` | Oldest PHP setup accepts (`8.3.0`) |
| `nginx`, `mysql`, `phpmyadmin`, `mailpit`, `electron` | Version plus a download URL template (`{v}` = version, `{mm}` = major.minor) |

PHP builds come from windows.php.net: the newest patch of each branch from `releases/`, older ones from `releases/archives/`.

</details>

<details>
<summary><b>What runs before every request</b></summary>

`php.ini`'s `auto_prepend_file` loads `scripts\php\localhost-wp.php`, which loads `error-catcher.php`, `mail-catcher.php` and `network-catcher.php`, each unless its `config\<name>.txt` says `off`, so switching a catcher needs no PHP restart. It also answers the Stack page's live OPcache numbers (`?__localhost_wp=status`, only from this PC). **Start stack** sets it up and leaves an `auto_prepend_file` of your own alone.

</details>

<details>
<summary><b>Ports and logs</b></summary>

- Sites get the next free port from `9001` up, skipping ports used by a vhost in `config\nginx\` or already listening. The last one is kept in `config\ports.txt`.
- Nginx logs: `nginx\logs\error.log`, phpMyAdmin's in `logs\nginx\phpmyadmin-error.log`. Older stacks wrote to a file named `nginx\off`; **Start stack** fixes that.

</details>

<details>
<summary><b>Folder layout</b></summary>

Tracked in git:

```
localhost-wp/
├─ dashboard/
│  ├─ index.html              The app's UI
│  ├─ electron/               Electron shell: main.js (window, tray, taskbar)
│  └─ server/
│     ├─ server.ps1           Local web server + JSON API on http://localhost:7070
│     ├─ mcp.ps1              MCP endpoint for AI apps (/mcp)
│     ├─ mcp-tools.ps1        What AI apps can do: the MCP tools
│     ├─ mcp-apps.ps1         Connect and Remove for Claude CLI, Codex and others
│     ├─ bridge.ps1           Loads cp-*.ps1 without the old WinForms GUI
│     └─ worker.ps1           Runs long stack and site jobs in the background
├─ scripts/
│  ├─ cp-core.ps1             Utilities, status checks
│  ├─ cp-stack.ps1            Start, stop, reload, PHP & MySQL settings
│  ├─ cp-sites.ps1            New site, backup, delete
│  ├─ cp-npm.ps1              npm tab and MCP: packages, Node.js, running scripts
│  ├─ cp-reset.ps1            Restore database, Reset site
│  ├─ cp-transfer.ps1         Export site, Import site
│  ├─ cp-paths.ps1            Fix paths after the stack folder is renamed or moved
│  ├─ control-panel.ps1       Old WinForms GUI (no longer launched)
│  ├─ php/
│  │  ├─ localhost-wp.php     Loaded before every request; loads the catchers that are on
│  │  ├─ error-catcher.php    Records PHP errors per site
│  │  ├─ network-catcher.php  Records (and can block) outgoing calls
│  │  ├─ admin-login.php      One-click WP admin login with one-time codes
│  │  ├─ mail-catcher.php     Keeps WordPress mail in the catcher
│  │  ├─ ini-values.php       Reads php.ini's values for the settings page
│  │  ├─ clone-db.php         Copies a site's database table by table, as files
│  │  ├─ db-clean.php         Counts, cleans and optimizes a site's database (Clean up, Clone)
│  │  ├─ site-reset.php       The database side of Restore, Import and Reset site
│  │  └─ clone-replace.php    Changes a cloned site's addresses, serialized data kept intact
│  └─ helper/
│     ├─ setup.ps1            First-time setup
│     ├─ download.ps1         Download and extract helpers
│     ├─ versions.ps1         Reads versions.json, finds PHP builds
│     ├─ get-electron.ps1     Portable Electron (checksum verified)
│     ├─ brand-electron.ps1   WPRack's name and icon on the Electron exe
│     ├─ ensure-mail.ps1      Mailpit, php.ini's mail lines, auto_prepend_file
│     ├─ start-php.ps1        Starts PHP FastCGI with your settings
│     ├─ tuning.ps1           PHP & MySQL settings: saved, checked, applied
│     ├─ ensure-php-runtime.ps1
│     ├─ backup-databases.ps1
│     └─ create-nginx-conf.ps1
├─ control-panel.bat          First launch
├─ index.html                 The "server is running" page at http://localhost
├─ versions.json              Versions and download URLs
└─ VERSION
```

Created on your PC (not in git): `nginx\`, `mysql\`, `php\`, `phpmyadmin\`, `mailpit\`, `electron\`, `config\`, `logs\`, `sites\`, `opcache-cache\`.

</details>

---

## Screenshots

| Sites | Stack |
|---|---|
| ![Sites](./dashboard/dashboard1.png) | ![Stack](./dashboard/dashboard2.png) |
| **Settings, PHP & MySQL** | **Server running** |
| ![Settings, PHP & MySQL](./dashboard/dashboard3.png) | ![Server running](./dashboard/server-running.png) |
