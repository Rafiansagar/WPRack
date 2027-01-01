<?php
// WPRack: reads one site for the MCP tools (run by dashboard\server\mcp-tools.ps1
// with php.exe, never through a website). One JSON object comes in on stdin and
// one goes out on stdout; a failure prints its reason on stderr and exits 1.
//
//   {"mode":"query", "port":3307, "db":"shop", "sql":"SELECT ...", "limit":50}
//   {"mode":"info",  "port":3307, "db":"shop", "prefix":"wp_", "pub":"E:/.../public", "mysql":true}
//
// A query runs as the MySQL user "wprack_read", which may only SELECT from the
// databases of sites that were asked about, so MySQL itself refuses any change.
// That user is made the first time it's needed.
if (PHP_SAPI !== 'cli') {
    return;
}
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
ini_set('memory_limit', '512M');

const WPRACK_SECONDS = 5;       // a query is stopped after this
const WPRACK_CELL    = 2000;    // characters kept of one value
const WPRACK_TOTAL   = 60000;   // characters kept of all rows

function wprack_out($data) {
    echo json_encode($data, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE);
    exit(0);
}

function wprack_connect($user, $port, $db) {
    $c = mysqli_init();
    $c->options(MYSQLI_OPT_CONNECT_TIMEOUT, 3);
    $c->options(MYSQLI_OPT_INT_AND_FLOAT_NATIVE, 1);
    $c->real_connect('127.0.0.1', $user, '', $db, (int) $port);
    $c->set_charset('utf8mb4');
    return $c;
}

// The read-only connection; its user and its right to this database are added when missing.
function wprack_reader($port, $db) {
    try {
        return wprack_connect('wprack_read', $port, $db);
    } catch (mysqli_sql_exception $e) {
        $root = wprack_connect('root', $port, '');
        $name = addcslashes(str_replace('`', '``', $db), '_%\\');   // _ and % are wildcards in GRANT
        $root->query("CREATE USER IF NOT EXISTS 'wprack_read'@'localhost' IDENTIFIED BY ''");
        $root->query("GRANT SELECT ON `$name`.* TO 'wprack_read'@'localhost'");
        $root->close();
        return wprack_connect('wprack_read', $port, $db);
    }
}

function wprack_cell($v) {
    if (!is_string($v)) {
        return $v;
    }
    if (!preg_match('//u', $v)) {
        return '(binary, ' . strlen($v) . ' bytes)';
    }
    if (strlen($v) <= WPRACK_CELL) {
        return $v;
    }
    return preg_replace('/[\x80-\xBF]*$|[\xC0-\xFF][\x80-\xBF]*$/', '', substr($v, 0, WPRACK_CELL)) . '... (' . strlen($v) . ' bytes in all)';
}

function wprack_query($in) {
    $sql = trim((string) $in['sql']);
    if (!preg_match('/^(?:\s|\(|--[^\n]*\n|#[^\n]*\n|\/\*.*?\*\/)*(select|show|describe|desc|explain|with)\b/is', $sql)) {
        throw new Exception('Only reading is allowed: SELECT, SHOW, DESCRIBE, EXPLAIN or WITH.');
    }
    $c = wprack_reader($in['port'], $in['db']);
    $c->query('SET SESSION max_execution_time = ' . (WPRACK_SECONDS * 1000));
    $r = $c->query($sql, MYSQLI_USE_RESULT);   // one statement only; rows are fetched as they're needed
    if (!$r instanceof mysqli_result) {
        throw new Exception('That statement returns no rows.');
    }
    $cols = array_map(function ($f) { return $f->name; }, $r->fetch_fields());
    $rows = array();
    $size = 0;
    $more = false;
    while ($row = $r->fetch_row()) {
        if (count($rows) >= (int) $in['limit'] || $size > WPRACK_TOTAL) {
            $more = true;
            break;
        }
        $row = array_map('wprack_cell', $row);
        $size += strlen((string) json_encode($row, JSON_INVALID_UTF8_SUBSTITUTE));
        $rows[] = $row;
    }
    wprack_out(array('database' => $in['db'], 'columns' => $cols, 'rows' => $rows, 'rowCount' => count($rows), 'moreRows' => $more));
}

// "Plugin Name: X" style lines from the top of a file.
function wprack_header($file, $keys) {
    $t = (string) @file_get_contents($file, false, null, 0, 8192);
    $o = array();
    foreach ($keys as $k => $label) {
        $o[$k] = preg_match('/^[ \t\/*#@]*' . preg_quote($label, '/') . ':(.*)$/mi', $t, $m) ? trim(preg_replace('/\s*(?:\*\/|\?>).*/', '', $m[1])) : '';
    }
    return $o;
}

function wprack_plugins($pub) {
    $dir = $pub . '/wp-content/plugins';
    $list = array();
    foreach (array_merge(glob($dir . '/*.php') ?: array(), glob($dir . '/*/*.php') ?: array()) as $f) {
        $h = wprack_header($f, array('name' => 'Plugin Name', 'version' => 'Version'));
        if ($h['name'] !== '') {
            $list[str_replace('\\', '/', substr($f, strlen($dir) + 1))] = $h;
        }
    }
    return $list;
}

function wprack_info($in) {
    $pub = rtrim(str_replace('\\', '/', $in['pub']), '/');
    $plugins = wprack_plugins($pub);
    $out = array('php' => PHP_VERSION, 'theme' => null, 'activePlugins' => null, 'otherPlugins' => null);
    if (empty($in['mysql'])) {
        $out['otherPlugins'] = array_values(array_map(function ($p) { return trim($p['name'] . ' ' . $p['version']); }, $plugins));
        $out['note'] = 'MySQL is stopped, so which theme and plugins are active is unknown.';
        wprack_out($out);
    }
    $p = preg_match('/^[A-Za-z0-9_]+$/', $in['prefix']) ? $in['prefix'] : 'wp_';
    $c = wprack_connect('root', $in['port'], $in['db']);
    $opt = array();
    $r = $c->query("SELECT option_name, option_value FROM `{$p}options` WHERE option_name IN ('siteurl','blogname','template','stylesheet','active_plugins','permalink_structure')");
    while ($row = $r->fetch_row()) {
        $opt[$row[0]] = $row[1];
    }
    $active = @unserialize($opt['active_plugins'] ?? '', array('allowed_classes' => false));
    $active = is_array($active) ? array_values($active) : array();
    $has = function ($t) use ($c, $p) {
        return (bool) $c->query("SHOW TABLES LIKE '" . addcslashes($p . $t, '_%') . "'")->num_rows;
    };
    if ($has('blogs') && $has('sitemeta')) {
        $r = $c->query("SELECT blog_id, domain, path FROM `{$p}blogs` ORDER BY blog_id LIMIT 100");
        $out['networkSites'] = array();
        while ($row = $r->fetch_assoc()) {
            $out['networkSites'][] = array('id' => (int) $row['blog_id'], 'url' => 'http://' . $row['domain'] . $row['path']);
        }
        $r = $c->query("SELECT meta_value FROM `{$p}sitemeta` WHERE meta_key = 'active_sitewide_plugins' LIMIT 1")->fetch_row();
        $wide = $r ? @unserialize($r[0], array('allowed_classes' => false)) : array();
        $active = array_values(array_unique(array_merge(is_array($wide) ? array_keys($wide) : array(), $active)));
        $out['note'] = 'A multisite: the title, theme and plugins are those of its main site, with the network-wide plugins.';
    }
    $theme = function ($slug) use ($pub) {
        $h = wprack_header("$pub/wp-content/themes/$slug/style.css", array('name' => 'Theme Name', 'version' => 'Version'));
        return array('folder' => $slug, 'name' => $h['name'], 'version' => $h['version']);
    };
    $out['title'] = $opt['blogname'] ?? '';
    $out['siteurl'] = $opt['siteurl'] ?? '';
    $out['permalinks'] = $opt['permalink_structure'] ?? '';
    if (!empty($opt['stylesheet'])) {
        $out['theme'] = $theme($opt['stylesheet']);
        if (($opt['template'] ?? '') !== $opt['stylesheet']) {
            $out['theme']['parent'] = $theme($opt['template']);
        }
    }
    $out['activePlugins'] = array();
    foreach ($active as $f) {
        $h = $plugins[$f] ?? null;
        $out['activePlugins'][] = array('file' => $f, 'name' => $h['name'] ?? '(files are missing)', 'version' => $h['version'] ?? '');
        unset($plugins[$f]);
    }
    $out['otherPlugins'] = array_values(array_map(function ($p) { return trim($p['name'] . ' ' . $p['version']); }, $plugins));
    $out['published'] = array();
    $r = $c->query("SELECT post_type, COUNT(*) FROM `{$p}posts` WHERE post_status = 'publish' GROUP BY post_type ORDER BY COUNT(*) DESC LIMIT 30");
    while ($row = $r->fetch_row()) {
        $out['published'][$row[0]] = (int) $row[1];
    }
    $out['published'] = (object) $out['published'];
    wprack_out($out);
}

try {
    $in = json_decode(preg_replace('/^\xEF\xBB\xBF/', '', (string) stream_get_contents(STDIN)), true)   /* .NET may send a BOM first */;
    if (!is_array($in)) {
        throw new Exception('bad input');
    }
    $in['mode'] === 'query' ? wprack_query($in) : wprack_info($in);
} catch (Throwable $e) {
    $m = $e->getMessage();
    if ($e instanceof mysqli_sql_exception && $e->getCode() === 3024) {
        $m = 'The query took longer than ' . WPRACK_SECONDS . ' seconds and was stopped.';
    }
    if ($e instanceof mysqli_sql_exception && $e->getCode() === 1146 && is_array($in) && ($in['mode'] ?? '') === 'info') {
        $m = "WordPress isn't installed in this site's database yet. Open the site to install it.";
    }
    fwrite(STDERR, $m);
    exit(1);
}
