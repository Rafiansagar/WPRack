<?php
// localhost-wp: copies a site's database for Clone site (run by
// scripts\cp-sites.ps1 with php.exe, never through a website).
//
//   php clone-db.php <port> <source db> <new db>
//
// The new database must exist and be empty. Each table is copied as a file
// (MySQL's transportable tablespaces): the source table is frozen for writes
// for the moment its .ibd file is copied, then the copy is attached to the new
// table. On a hard disk this is many times faster than inserting the rows again,
// which makes InnoDB write every row three times. A table that can't be copied
// that way (partitioned, or MyISAM) is copied with INSERT ... SELECT instead.
// Reports "progress <done> <of> <table>" on stderr; prints {"tables":n,"files":n} on stdout.
if (PHP_SAPI !== 'cli') {
    return;
}
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
if ($argc < 4) {
    fwrite(STDERR, "usage: clone-db.php <port> <source db> <new db>\n");
    exit(2);
}
list(, $port, $src, $dst) = $argv;

$c = new mysqli('127.0.0.1', 'root', '', '', (int) $port);
$c->set_charset('utf8mb4');
// As mysqldump does: WordPress tables have '0000-00-00' date defaults that strict mode refuses.
$c->query("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'");
$c->query('SET SESSION sql_log_bin = 0');
$c->query('SET SESSION foreign_key_checks = 0');

$q = function ($x) { return '`' . str_replace('`', '``', $x) . '`'; };
// MySQL's file name for a database or table: anything but letters, digits and _ becomes @xxxx.
$fname = function ($x) {
    return preg_replace_callback('/[^A-Za-z0-9_]/u', function ($m) {
        return sprintf('@%04x', mb_ord($m[0], 'UTF-8'));
    }, $x);
};
$r = $c->query('SELECT @@datadir');
$datadir = rtrim(str_replace('\\', '/', $r->fetch_row()[0]), '/') . '/';
$srcDir = $datadir . $fname($src) . '/';
$dstDir = $datadir . $fname($dst) . '/';

$st = $c->prepare("SELECT TABLE_NAME, ENGINE, CREATE_OPTIONS FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_TYPE = 'BASE TABLE' ORDER BY TABLE_NAME");
$st->bind_param('s', $src);
$st->execute();
$tables = $st->get_result()->fetch_all(MYSQLI_ASSOC);
$st->close();

$byFile = 0;
foreach ($tables as $i => $t) {
    $name = $t['TABLE_NAME'];
    fwrite(STDERR, 'progress ' . $i . ' ' . count($tables) . ' ' . $name . "\n");
    $s = $q($src) . '.' . $q($name);
    $d = $q($dst) . '.' . $q($name);
    $c->query("CREATE TABLE $d LIKE $s");

    $ibd = $srcDir . $fname($name) . '.ibd';
    $asFile = strtoupper((string) $t['ENGINE']) === 'INNODB'
        && stripos((string) $t['CREATE_OPTIONS'], 'partitioned') === false
        && is_file($ibd);
    if ($asFile) {
        $locked = false;
        try {
            $c->query("ALTER TABLE $d DISCARD TABLESPACE");
            $c->query("FLUSH TABLES $s FOR EXPORT");
            $locked = true;
            $base = $fname($name);
            if (!copy($srcDir . $base . '.ibd', $dstDir . $base . '.ibd')) throw new Exception('copy failed');
            if (is_file($srcDir . $base . '.cfg')) copy($srcDir . $base . '.cfg', $dstDir . $base . '.cfg');
            $c->query('UNLOCK TABLES');
            $locked = false;
            $c->query("ALTER TABLE $d IMPORT TABLESPACE");
            @unlink($dstDir . $base . '.cfg');
            $byFile++;
            continue;
        } catch (Exception $e) {
            if ($locked) $c->query('UNLOCK TABLES');
            // Start that table again the slow way.
            $c->query("DROP TABLE IF EXISTS $d");
            @unlink($dstDir . $fname($name) . '.ibd');
            @unlink($dstDir . $fname($name) . '.cfg');
            $c->query("CREATE TABLE $d LIKE $s");
        }
    }
    $c->query('SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED');
    $c->query("INSERT INTO $d SELECT * FROM $s");
}

echo json_encode(array('tables' => count($tables), 'files' => $byFile)), "\n";
