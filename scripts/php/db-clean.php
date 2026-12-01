<?php
// localhost-wp: counts or removes WordPress's leftover data in one site's
// database, and optimizes its tables (run by scripts\cp-sites.ps1 with php.exe,
// never through a website). Used by "Clean up database" and by Clone site.
//
//   php db-clean.php <port> <database> <table prefix> count
//   php db-clean.php <port> <database> <table prefix> clean <options.json>
//
// options.json: {"items":["revisions","autodrafts","trash","spam","orphans","transients"],
//                "keep":3, "optimize":true}
//
// Only WordPress's own leftovers are touched, the same things database cleaner
// plugins remove by default:
//   revisions   post revisions beyond the latest <keep> per post, with their meta
//   autodrafts  auto-drafts WordPress saves while editing, with their meta
//   trash       posts and comments in the trash, with their meta
//   spam        comments marked as spam, with their meta
//   orphans     post, comment and term meta whose post, comment or term is gone
//   transients  expired transients (the cache entries WordPress itself would drop)
// Plugin tables, settings, users and unexpired transients are never touched.
// Each item runs in its own transaction. Optimizing rebuilds a table as a new
// copy and swaps it in only when complete, so a failure leaves the old one.
// Reports "progress <done> <of> <what>" on stderr; prints one JSON line on stdout.
if (PHP_SAPI !== 'cli') {
    return;
}
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
ini_set('memory_limit', '-1');
if ($argc < 5 || !preg_match('/^[A-Za-z0-9_]+$/', $argv[3])) {
    fwrite(STDERR, "usage: db-clean.php <port> <database> <table prefix> count|clean [options.json]\n");
    exit(2);
}
list(, $port, $db, $prefix, $mode) = $argv;
$opt = array('items' => array(), 'keep' => 3, 'optimize' => false);
if ($mode === 'clean') {
    $o = json_decode((string) @file_get_contents($argv[5] ?? ''), true);
    if (!is_array($o)) { fwrite(STDERR, "bad options\n"); exit(2); }
    $opt = array_merge($opt, $o);
}
$keep = max(0, (int) $opt['keep']);

$c = new mysqli('127.0.0.1', 'root', '', $db, (int) $port);
$c->set_charset('utf8mb4');
$c->query('SET SESSION sql_log_bin = 0');
// As mysqldump does: WordPress tables have '0000-00-00' date defaults, which MySQL 8's
// strict mode refuses when OPTIMIZE rebuilds a table ("Invalid default value").
$c->query("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'");
// information_schema otherwise answers table sizes from a cache up to a day old.
$c->query('SET SESSION information_schema_stats_expiry = 0');

$t = function ($name) use ($prefix) { return '`' . $prefix . $name . '`'; };
$has = function ($name) use ($c, $prefix) {
    $r = $c->query("SHOW TABLES LIKE '" . $c->real_escape_string(addcslashes($prefix . $name, '%_\\')) . "'");
    return $r->num_rows > 0;
};
foreach (array('posts', 'postmeta', 'comments', 'commentmeta', 'options') as $need) {
    if (!$has($need)) { fwrite(STDERR, "no {$prefix}{$need} table: not a WordPress database with prefix '$prefix'\n"); exit(3); }
}
$hasTerms = $has('terms') && $has('termmeta');
$one = function ($sql) use ($c) { $r = $c->query($sql)->fetch_row(); return (int) $r[0]; };
$ids = function ($sql) use ($c) { return array_map('intval', array_column($c->query($sql)->fetch_all(), 0)); };

// The posts / comments each item would remove.
$revisionSql = function ($keep) use ($t) {
    return "SELECT ID FROM (SELECT ID, ROW_NUMBER() OVER (PARTITION BY post_parent ORDER BY post_date DESC, ID DESC) AS n
            FROM {$t('posts')} WHERE post_type = 'revision') r WHERE n > $keep";
};
$sets = array(
    'autodrafts' => "SELECT ID FROM {$t('posts')} WHERE post_status = 'auto-draft'",
    'trashPosts' => "SELECT ID FROM {$t('posts')} WHERE post_status = 'trash'",
    'trashComments' => "SELECT comment_ID FROM {$t('comments')} WHERE comment_approved = 'trash'",
    'spam' => "SELECT comment_ID FROM {$t('comments')} WHERE comment_approved = 'spam'",
);
$orphanSql = array(
    'postmeta' => "FROM {$t('postmeta')} m LEFT JOIN {$t('posts')} p ON p.ID = m.post_id WHERE p.ID IS NULL",
    'commentmeta' => "FROM {$t('commentmeta')} m LEFT JOIN {$t('comments')} c ON c.comment_ID = m.comment_id WHERE c.comment_ID IS NULL",
);
if ($hasTerms) $orphanSql['termmeta'] = "FROM {$t('termmeta')} m LEFT JOIN {$t('terms')} x ON x.term_id = m.term_id WHERE x.term_id IS NULL";
$now = time();
$expiredSql = "SELECT option_name FROM {$t('options')} WHERE (option_name LIKE '\\_transient\\_timeout\\_%' OR option_name LIKE '\\_site\\_transient\\_timeout\\_%') AND option_value REGEXP '^[0-9]+$' AND CAST(option_value AS UNSIGNED) < $now";

// Table files: their size on disk and how much of it is data.
$tableSizes = function () use ($c, $db) {
    $st = $c->prepare("SELECT TABLE_NAME, DATA_LENGTH + INDEX_LENGTH, DATA_FREE, ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_TYPE = 'BASE TABLE'");
    $st->bind_param('s', $db);
    $st->execute();
    $out = array();
    foreach ($st->get_result()->fetch_all() as $r) $out[$r[0]] = array('used' => (int) $r[1], 'free' => (int) $r[2], 'engine' => $r[3]);
    $st->close();
    return $out;
};

if ($mode === 'count') {
    $c->query('ANALYZE TABLE ' . $t('posts') . ', ' . $t('postmeta') . ', ' . $t('comments') . ', ' . $t('options'));
    $rev = array();
    foreach (array(0, 1, 3, 5, 10) as $k) $rev[(string) $k] = $one('SELECT COUNT(*) FROM (' . $revisionSql($k) . ') x');
    $orphans = 0;
    foreach ($orphanSql as $sql) $orphans += $one("SELECT COUNT(*) $sql");
    $reclaim = 0;
    foreach ($tableSizes() as $s) $reclaim += $s['free'];
    echo json_encode(array(
        'revisions'  => $rev,
        'autodrafts' => $one("SELECT COUNT(*) FROM ({$sets['autodrafts']}) x"),
        'trash'      => $one("SELECT COUNT(*) FROM ({$sets['trashPosts']}) x") + $one("SELECT COUNT(*) FROM ({$sets['trashComments']}) x"),
        'spam'       => $one("SELECT COUNT(*) FROM ({$sets['spam']}) x"),
        'orphans'    => $orphans,
        'transients' => $one("SELECT COUNT(*) FROM ($expiredSql) x"),
        'reclaim'    => $reclaim,
    )), "\n";
    exit(0);
}

// ---- clean -------------------------------------------------------------------
$items = array_values(array_intersect(array('revisions', 'autodrafts', 'trash', 'spam', 'orphans', 'transients'), (array) $opt['items']));
$steps = count($items) + ($opt['optimize'] ? 1 : 0);
$removed = array();
$step = 0;
$c->autocommit(false);

// Deletes posts and everything hanging off them: meta, term links, comments and their meta.
$deletePosts = function (array $list) use ($c, $t, $hasTerms) {
    $n = 0;
    foreach (array_chunk($list, 500) as $chunk) {
        $in = implode(',', $chunk);
        $c->query("DELETE FROM {$t('postmeta')} WHERE post_id IN ($in)");
        $c->query("DELETE FROM {$t('term_relationships')} WHERE object_id IN ($in)");
        $c->query("DELETE cm FROM {$t('commentmeta')} cm JOIN {$t('comments')} co ON co.comment_ID = cm.comment_id WHERE co.comment_post_ID IN ($in)");
        $c->query("DELETE FROM {$t('comments')} WHERE comment_post_ID IN ($in)");
        $c->query("DELETE FROM {$t('posts')} WHERE ID IN ($in)");
        $n += $c->affected_rows;
    }
    return $n;
};
$deleteComments = function (array $list) use ($c, $t) {
    $n = 0;
    foreach (array_chunk($list, 500) as $chunk) {
        $in = implode(',', $chunk);
        $c->query("DELETE FROM {$t('commentmeta')} WHERE comment_id IN ($in)");
        $c->query("DELETE FROM {$t('comments')} WHERE comment_ID IN ($in)");
        $n += $c->affected_rows;
    }
    return $n;
};
if (!$has('term_relationships')) {
    $deletePosts = function (array $list) use ($c, $t) {
        $n = 0;
        foreach (array_chunk($list, 500) as $chunk) {
            $in = implode(',', $chunk);
            $c->query("DELETE FROM {$t('postmeta')} WHERE post_id IN ($in)");
            $c->query("DELETE FROM {$t('posts')} WHERE ID IN ($in)");
            $n += $c->affected_rows;
        }
        return $n;
    };
}

foreach ($items as $item) {
    fwrite(STDERR, 'progress ' . $step++ . ' ' . $steps . ' ' . $item . "\n");
    try {
        switch ($item) {
            case 'revisions':  $removed[$item] = $deletePosts($ids($revisionSql($keep))); break;
            case 'autodrafts': $removed[$item] = $deletePosts($ids($sets['autodrafts'])); break;
            case 'trash':      $removed[$item] = $deletePosts($ids($sets['trashPosts'])) + $deleteComments($ids($sets['trashComments'])); break;
            case 'spam':       $removed[$item] = $deleteComments($ids($sets['spam'])); break;
            case 'orphans':
                $n = 0;
                foreach ($orphanSql as $sql) { $c->query("DELETE m $sql"); $n += $c->affected_rows; }
                $removed[$item] = $n;
                break;
            case 'transients':
                $n = 0;
                $names = array_column($c->query($expiredSql)->fetch_all(), 0);
                foreach (array_chunk($names, 500) as $chunk) {
                    $list = array();
                    foreach ($chunk as $timeout) {
                        $list[] = "'" . $c->real_escape_string($timeout) . "'";
                        $list[] = "'" . $c->real_escape_string(str_replace('_transient_timeout_', '_transient_', $timeout)) . "'";
                    }
                    $c->query("DELETE FROM {$t('options')} WHERE option_name IN (" . implode(',', $list) . ')');
                    $n += $c->affected_rows;
                }
                $removed[$item] = $n;
                break;
        }
        $c->commit();
    } catch (Exception $e) {
        $c->rollback();
        fwrite(STDERR, "$item: " . $e->getMessage() . "\n");
        echo json_encode(array('removed' => $removed, 'failed' => $item, 'error' => $e->getMessage())), "\n";
        exit(4);
    }
}
$c->autocommit(true);

$freed = 0;
$optimized = 0;
$notOptimized = array();
if ($opt['optimize']) {
    fwrite(STDERR, 'progress ' . $step++ . ' ' . $steps . " optimize\n");
    $before = $tableSizes();
    foreach ($before as $name => $s) {
        // InnoDB: a rebuild into a new file, swapped in when complete. Only tables with room to gain.
        if (strtoupper((string) $s['engine']) !== 'INNODB' || $s['free'] < 1048576) continue;
        // OPTIMIZE reports a failure as a result row, not an error; the table is then left as it was.
        $msgs = $c->query('OPTIMIZE TABLE `' . str_replace('`', '``', $name) . '`')->fetch_all(MYSQLI_ASSOC);
        $err = '';
        foreach ($msgs as $msg) if (strtolower($msg['Msg_type']) === 'error') $err = $msg['Msg_text'];
        if ($err !== '') { $notOptimized[] = "$name ($err)"; continue; }
        $optimized++;
    }
    $after = $tableSizes();
    foreach ($before as $name => $s) {
        if (isset($after[$name])) $freed += max(0, ($s['used'] + $s['free']) - ($after[$name]['used'] + $after[$name]['free']));
    }
}

echo json_encode(array('removed' => $removed, 'optimized' => $optimized, 'freed' => $freed, 'notOptimized' => $notOptimized)), "\n";
