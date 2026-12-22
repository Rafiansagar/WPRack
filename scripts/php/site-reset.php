<?php
// WPRack: the database side of Restore, Import, Reset site and new multisites (run by
// scripts\cp-reset.ps1 with php.exe, never through a website).
//
//   prepare  <dump .sql> <out.sql>
//            copies a dump without the lines that name a database, so it loads
//            into whichever database the caller picks
//   swap     <port> <live db> <new db> <table prefix, or *>
//            puts the new database's tables in place of the live ones (only
//            those with the prefix), in one all-or-nothing RENAME
//   install  <port> <live db> <new db> <prefix> <public folder> <1 to keep the theme>
//            installs a fresh WordPress into the (empty) new database, with the
//            live one's title, addresses, language and first administrator
//   activate <public folder> <plugin file>
//   parts    <port> <db> <prefix> <items> <theme to switch to, or ->
//            items: transients,mods,plugins,tables-empty,tables-drop
//   network  <public folder> <host:port> <title> <username> <password> (both base64)
//            installs WordPress with that super admin and turns it into a multisite
//            network of subfolder sites; wp-config.php's lines are the caller's
//
// The last line on success is "RESULT <json>". Anything else is a failure.
if (PHP_SAPI !== 'cli') {
    return;
}
ini_set('memory_limit', '-1');
ini_set('display_errors', 'stderr');
set_time_limit(0);
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);

function wprack_fail($msg) { fwrite(STDERR, $msg . "\n"); exit(1); }
function wprack_done($data) { echo "\nRESULT " . json_encode((object) $data, JSON_INVALID_UTF8_SUBSTITUTE) . "\n"; exit(0); }
function wprack_q($name) { return '`' . str_replace('`', '``', $name) . '`'; }
function wprack_connect($port, $db = null) {
    $c = new mysqli('127.0.0.1', 'root', '', $db, (int) $port);
    $c->set_charset('utf8mb4');
    $c->query('SET SESSION sql_log_bin = 0');
    $c->query("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'");
    return $c;
}
// A database's tables (or views), with the prefix only when one is given.
function wprack_tables($c, $db, $prefix = '', $type = 'BASE TABLE') {
    $st = $c->prepare('SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_TYPE = ? ORDER BY TABLE_NAME');
    $st->bind_param('ss', $db, $type);
    $st->execute();
    $out = array();
    foreach ($st->get_result()->fetch_all() as $r) {
        if ($prefix === '' || stripos($r[0], $prefix) === 0) $out[] = $r[0];
    }
    $st->close();
    return $out;
}
function wprack_core_tables($prefix) {
    $t = array('commentmeta', 'comments', 'links', 'options', 'postmeta', 'posts', 'term_relationships', 'term_taxonomy', 'termmeta', 'terms', 'usermeta', 'users');
    return array_map(function ($n) use ($prefix) { return $prefix . $n; }, $t);
}
function wprack_option($c, $prefix, $name) {
    $st = $c->prepare('SELECT option_value FROM ' . wprack_q($prefix . 'options') . ' WHERE option_name = ?');
    $st->bind_param('s', $name);
    $st->execute();
    $r = $st->get_result()->fetch_row();
    $st->close();
    return $r ? (string) $r[0] : '';
}
function wprack_set_option($c, $prefix, $name, $value) {
    $st = $c->prepare('UPDATE ' . wprack_q($prefix . 'options') . ' SET option_value = ? WHERE option_name = ?');
    $st->bind_param('ss', $value, $name);
    $st->execute();
    $st->close();
}

$wprack_mode = $argv[1] ?? '';
$wprack_need = array('prepare' => 4, 'swap' => 6, 'install' => 8, 'activate' => 4, 'parts' => 7, 'network' => 7);
if (!isset($wprack_need[$wprack_mode]) || $argc < $wprack_need[$wprack_mode]) wprack_fail('site-reset.php: wrong arguments');

// ---- prepare -----------------------------------------------------------------
if ($wprack_mode === 'prepare') {
    $in = @fopen($argv[2], 'rb');
    if (!$in) wprack_fail('the file cannot be opened');
    $out = @fopen($argv[3], 'wb');
    if (!$out) wprack_fail('no temporary file could be written');
    $start = true;   // at the start of a line (long lines come in pieces)
    $tail = '';
    while (($l = fgets($in, 1 << 20)) !== false) {
        // mysqldump escapes line breaks in data, so a line starting like this is a statement.
        $skip = $start && preg_match('/^(CREATE DATABASE|DROP DATABASE|USE)\b/i', $l);
        $start = substr($l, -1) === "\n";
        if ($skip) {
            if (!$start) wprack_fail('the file has an unexpected line');
            continue;
        }
        if (fwrite($out, $l) !== strlen($l)) wprack_fail('the drive is full');
        $tail = substr($tail . $l, -400);
    }
    fclose($in);
    fclose($out);
    if (strpos($tail, '-- Dump completed') === false) wprack_fail('the file is incomplete (its last line is missing)');
    wprack_done(array());
}

// ---- swap --------------------------------------------------------------------
if ($wprack_mode === 'swap') {
    list(, , $port, $live, $new, $prefix) = $argv;
    if ($prefix === '*') $prefix = '';
    $c = wprack_connect($port);
    $c->query('CREATE DATABASE IF NOT EXISTS ' . wprack_q($live) . ' CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci');
    foreach (array($live, $new) as $d) {
        if (wprack_tables($c, $d, $prefix, 'VIEW')) wprack_fail("the database has views, which can't be swapped safely");
    }
    $out = wprack_tables($c, $live, $prefix);
    $in = wprack_tables($c, $new, $prefix);
    if (!$in) wprack_fail('the new database is empty');
    $old = 'wprack_old_' . bin2hex(random_bytes(4));
    $c->query('CREATE DATABASE ' . wprack_q($old) . ' CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci');

    // A table with triggers can't change database: they come off first and go back on after.
    $triggers = array($live => array(), $new => array());
    foreach (array($live => $out, $new => $in) as $d => $tables) {
        foreach ($c->query('SHOW TRIGGERS FROM ' . wprack_q($d))->fetch_all(MYSQLI_ASSOC) as $r) {
            if (!in_array($r['Table'], $tables, true)) continue;
            $x = $c->query('SHOW CREATE TRIGGER ' . wprack_q($d) . '.' . wprack_q($r['Trigger']))->fetch_assoc();
            $triggers[$d][] = array($r['Trigger'], $x['SQL Original Statement'], $x['sql_mode']);
        }
    }
    $restore = function ($list) use ($c, $live) {
        $c->select_db($live);
        foreach ($list as $t) {
            $c->query("SET SESSION sql_mode = '" . $c->real_escape_string($t[2]) . "'");
            $c->query($t[1]);
        }
    };
    $dropped = array();
    $moved = false;
    try {
        foreach ($triggers as $d => $list) {
            foreach ($list as $t) {
                $c->query('DROP TRIGGER ' . wprack_q($d) . '.' . wprack_q($t[0]));
                if ($d === $live) $dropped[] = $t;
            }
        }
        $sql = array();
        foreach ($out as $t) $sql[] = wprack_q($live) . '.' . wprack_q($t) . ' TO ' . wprack_q($old) . '.' . wprack_q($t);
        foreach ($in as $t) $sql[] = wprack_q($new) . '.' . wprack_q($t) . ' TO ' . wprack_q($live) . '.' . wprack_q($t);
        $c->query('RENAME TABLE ' . implode(', ', $sql));
        $moved = true;
        $restore($triggers[$new]);
    } catch (Throwable $e) {
        if (!$moved) {
            // Nothing moved: put the live triggers back and drop the (empty) holding database.
            try { $restore($dropped); } catch (Throwable $x) { fwrite(STDERR, 'a trigger was lost: ' . $x->getMessage() . "\n"); }
            if (!wprack_tables($c, $old)) $c->query('DROP DATABASE ' . wprack_q($old));
            wprack_fail($e->getMessage());
        }
        fwrite(STDERR, 'a trigger was not restored: ' . $e->getMessage() . "\n");
    }
    // In place by now: a leftover holding database is not a failure.
    try {
        $c->query('SET SESSION foreign_key_checks = 0');
        $c->query('DROP DATABASE ' . wprack_q($old));
    } catch (Throwable $e) { fwrite(STDERR, "could not drop $old\n"); }
    wprack_done(array('tables' => count($in)));
}

// ---- parts -------------------------------------------------------------------
if ($wprack_mode === 'parts') {
    list(, , $port, $db, $prefix, $items, $theme) = $argv;
    $items = explode(',', $items);
    $c = wprack_connect($port, $db);
    $o = wprack_q($prefix . 'options');
    $like = function ($s) use ($c) { return "'" . $c->real_escape_string(addcslashes($s, '_%\\')) . "%'"; };
    $res = array();
    if (in_array('transients', $items, true)) {
        $c->query("DELETE FROM $o WHERE option_name LIKE {$like('_transient_')} OR option_name LIKE {$like('_site_transient_')}");
        $res['transients'] = $c->affected_rows;
    }
    if (in_array('mods', $items, true)) {
        $c->query("DELETE FROM $o WHERE option_name LIKE {$like('theme_mods_')} OR option_name LIKE {$like('mods_')}");
        $res['mods'] = $c->affected_rows;
    }
    if (in_array('plugins', $items, true)) wprack_set_option($c, $prefix, 'active_plugins', 'a:0:{}');
    if ($theme !== '-') {
        wprack_set_option($c, $prefix, 'template', $theme);
        wprack_set_option($c, $prefix, 'stylesheet', $theme);
    }
    $drop = in_array('tables-drop', $items, true);
    if ($drop || in_array('tables-empty', $items, true)) {
        $c->query('SET SESSION foreign_key_checks = 0');
        $res['tables'] = 0;
        foreach (array_udiff(wprack_tables($c, $db, $prefix), wprack_core_tables($prefix), 'strcasecmp') as $t) {
            $c->query(($drop ? 'DROP TABLE ' : 'TRUNCATE TABLE ') . wprack_q($t));
            $res['tables']++;
        }
    }
    wprack_done($res);
}

// ---- network, install and activate: WordPress itself is loaded, at the top level ----------
if ($wprack_mode === 'activate') {
    list(, , $wprack_public, $wprack_plugin) = $argv;
    $_SERVER['HTTP_HOST'] = 'localhost';
    $_SERVER['REQUEST_METHOD'] = 'GET';
    $_SERVER['REQUEST_URI'] = '/wp-admin/plugins.php';
    define('WP_ADMIN', true);
    define('WP_USE_THEMES', false);
    chdir($wprack_public);
    require $wprack_public . '/wp-load.php';
    require_once ABSPATH . 'wp-admin/includes/admin.php';
    $wprack_admins = get_users(array('role' => 'administrator', 'number' => 1, 'orderby' => 'ID', 'fields' => 'ID'));
    if ($wprack_admins) wp_set_current_user($wprack_admins[0]);
    $wprack_r = activate_plugin($wprack_plugin);
    // "unexpected output" is only printed text: the plugin is active.
    if (is_wp_error($wprack_r) && $wprack_r->get_error_code() !== 'unexpected_output') wprack_fail($wprack_r->get_error_message());
    wprack_done(array('active' => is_plugin_active($wprack_plugin)));
}

if ($wprack_mode === 'network') {
    list(, , $wprack_public, $wprack_domain, $wprack_title, $wprack_login, $wprack_pass) = $argv;
    $wprack_login = (string) base64_decode($wprack_login, true);
    $wprack_pass = (string) base64_decode($wprack_pass, true);
    if ($wprack_login === '' || $wprack_pass === '') wprack_fail('the username or password is missing');
    define('WP_INSTALLING', true);
    define('WP_INSTALLING_NETWORK', true);
    define('WP_SITEURL', 'http://' . $wprack_domain);
    $_SERVER['HTTP_HOST'] = $wprack_domain;
    $_SERVER['REQUEST_METHOD'] = 'GET';
    $_SERVER['REQUEST_URI'] = $_SERVER['PHP_SELF'] = '/wp-admin/install.php';
    chdir($wprack_public);
    require $wprack_public . '/wp-load.php';
    if (is_blog_installed()) wprack_fail('WordPress is already installed there');
    add_filter('pre_http_request', function () { return new WP_Error('wprack', 'no network during an install'); });
    add_filter('pre_wp_mail', '__return_true');
    require_once ABSPATH . 'wp-admin/includes/upgrade.php';
    $wprack_email = 'admin@example.com';
    $wprack_r = wp_install($wprack_title, $wprack_login, $wprack_email, true, '', wp_slash($wprack_pass));   // slashed, as wp-admin/install.php passes it
    if (empty($wprack_r['user_id']) || !empty($wpdb->last_error)) wprack_fail('WordPress could not be installed. ' . $wpdb->last_error);
    // As wp-admin/network.php does it.
    foreach ($wpdb->tables('ms_global') as $wprack_k => $wprack_v) $wpdb->$wprack_k = $wprack_v;
    install_network();
    $wprack_r = populate_network(1, $wprack_domain, $wprack_email, $wprack_title . ' Sites', '/', false);
    if (is_wp_error($wprack_r)) wprack_fail($wprack_r->get_error_message());
    if (!$wpdb->get_var("SELECT COUNT(*) FROM $wpdb->blogs") || !$wpdb->get_var("SELECT COUNT(*) FROM $wpdb->sitemeta WHERE meta_key = 'site_admins'")) wprack_fail('the network was not created completely. ' . $wpdb->last_error);
    wprack_done(array('user' => $wprack_login));
}

list(, , $wprack_port, $wprack_live, $wprack_new, $wprack_prefix, $wprack_public, $wprack_theme) = $argv;
$wprack_c = wprack_connect($wprack_port, $wprack_live);
if (wprack_tables($wprack_c, $wprack_new)) wprack_fail('the new database is not empty');
$wprack_keep = array();
foreach (array('blogname', 'siteurl', 'home', 'WPLANG', 'blog_public', 'permalink_structure', 'template', 'stylesheet', 'admin_email') as $wprack_k) {
    $wprack_keep[$wprack_k] = wprack_option($wprack_c, $wprack_prefix, $wprack_k);
}
$wprack_user = $wprack_c->query('SELECT u.* FROM ' . wprack_q($wprack_prefix . 'users') . ' u JOIN ' . wprack_q($wprack_prefix . 'usermeta') . " m ON m.user_id = u.ID AND m.meta_key = '"
    . $wprack_c->real_escape_string($wprack_prefix . 'capabilities') . "' WHERE m.meta_value LIKE '%\"administrator\"%' ORDER BY u.ID LIMIT 1")->fetch_assoc();
$wprack_c->close();
if (!$wprack_user) wprack_fail('the site has no administrator to keep');

// wp-config.php's own values come second: PHP keeps a constant's first value,
// so WordPress only ever sees the new database. Checked again below.
define('DB_NAME', $wprack_new);
define('DB_USER', 'root');
define('DB_PASSWORD', '');
define('DB_HOST', '127.0.0.1:' . (int) $wprack_port);
define('WP_INSTALLING', true);            // no plugins, no theme
define('WPMU_PLUGIN_DIR', __DIR__ . '/no-mu-plugins');
define('WP_SITEURL', $wprack_keep['siteurl']);
$_SERVER['HTTP_HOST'] = (string) parse_url($wprack_keep['siteurl'], PHP_URL_HOST) ?: 'localhost';
$_SERVER['REQUEST_METHOD'] = 'GET';
$_SERVER['REQUEST_URI'] = '/wp-admin/install.php';
$_SERVER['PHP_SELF'] = '/wp-admin/install.php';
function wp_new_blog_notification($title, $url, $user, $password) { }
chdir($wprack_public);
require $wprack_public . '/wp-load.php';
if ($wpdb->get_var('SELECT DATABASE()') !== $wprack_new || DB_NAME !== $wprack_new) wprack_fail("the site's wp-config.php chose another database, so nothing was done");
if ($wpdb->prefix !== $wprack_prefix) wprack_fail("the site's table prefix is '{$wpdb->prefix}', not '$wprack_prefix'");
if (is_multisite()) wprack_fail('a multisite network cannot be reset');
add_filter('pre_http_request', function () { return new WP_Error('wprack', 'no network during a reset'); });
add_filter('pre_wp_mail', '__return_true');
require_once ABSPATH . 'wp-admin/includes/upgrade.php';

$wprack_r = wp_install($wprack_keep['blogname'], $wprack_user['user_login'], $wprack_user['user_email'], (bool) $wprack_keep['blog_public'], '', wp_generate_password(32), $wprack_keep['WPLANG']);
$wprack_id = (int) ($wprack_r['user_id'] ?? 0);
if (!$wprack_id || !empty($wpdb->last_error)) wprack_fail('WordPress could not be installed. ' . $wpdb->last_error);
// The administrator as before: same password, name and address.
$wpdb->update($wpdb->users, array_intersect_key($wprack_user, array_flip(array('user_pass', 'user_nicename', 'user_email', 'user_url', 'user_registered', 'display_name'))), array('ID' => $wprack_id));
$wpdb->delete($wpdb->usermeta, array('user_id' => $wprack_id, 'meta_key' => 'default_password_nag'));
// Written straight to the table: update_option() compares with wp-config.php's WP_HOME, not the saved value.
$wprack_set = array('siteurl' => $wprack_keep['siteurl'], 'home' => $wprack_keep['home'], 'blogname' => $wprack_keep['blogname'], 'admin_email' => $wprack_keep['admin_email'], 'permalink_structure' => $wprack_keep['permalink_structure'], 'rewrite_rules' => '');
if ($wprack_theme === '1' && is_dir(WP_CONTENT_DIR . '/themes/' . $wprack_keep['stylesheet'])) {
    $wprack_set['template'] = $wprack_keep['template'];
    $wprack_set['stylesheet'] = $wprack_keep['stylesheet'];
}
foreach ($wprack_set as $wprack_k => $wprack_v) $wpdb->update($wpdb->options, array('option_value' => $wprack_v), array('option_name' => $wprack_k));
if ($wprack_keep['WPLANG'] !== '') update_option('WPLANG', $wprack_keep['WPLANG']);
if (!$wpdb->get_var("SELECT COUNT(*) FROM $wpdb->users") || !$wpdb->get_var("SELECT option_value FROM $wpdb->options WHERE option_name = 'siteurl'")) wprack_fail('WordPress was not installed completely');
wprack_done(array('user' => $wprack_user['user_login']));
