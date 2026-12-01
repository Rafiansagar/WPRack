<?php
// localhost-wp: replaces the old site's addresses and folder path in a cloned
// site's database (run by Clone site in scripts\cp-sites.ps1 with php.exe,
// never through a website).
//
//   php clone-replace.php <port> <database> <pairs.json>
//
// pairs.json is [["from", "to"], ...]. Every text column of every table that
// has a primary key is searched. Serialized values (widgets, theme mods,
// plugin settings) are rewritten string by string with their lengths fixed, so
// they keep working; nothing is unserialized, so no plugin code ever runs.
// Prints one JSON line: {"tables":n,"rows":n,"skipped":[...]}.
if (PHP_SAPI !== 'cli') {
    return;
}
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);

if ($argc < 4) {
    fwrite(STDERR, "usage: clone-replace.php <port> <database> <pairs.json>\n");
    exit(2);
}
list(, $port, $db, $pairsFile) = $argv;
$pairs = json_decode(file_get_contents($pairsFile), true);
if (!is_array($pairs) || !$pairs) {
    fwrite(STDERR, "no pairs\n");
    exit(2);
}
$from = array_map(function ($p) { return (string) $p[0]; }, $pairs);
$to   = array_map(function ($p) { return (string) $p[1]; }, $pairs);

function lwp_connect($port, $db)
{
    $c = new mysqli('127.0.0.1', 'root', '', $db, (int) $port);
    $c->set_charset('utf8mb4');
    return $c;
}

// Replaces in a serialized string: walks the format, rewrites every s:N:"..."
// with its new length (recursing when a string holds serialized data itself).
// Returns null when the text isn't well-formed serialized data.
function lwp_serialized_replace($s, $from, $to)
{
    $out = '';
    $i = 0;
    $n = strlen($s);
    while ($i < $n) {
        $t = $s[$i];
        if ($t === 's' || $t === 'S') {
            if (!preg_match('/\G[sS]:(\d+):"/', $s, $m, 0, $i)) return null;
            $len = (int) $m[1];
            $start = $i + strlen($m[0]);
            if ($start + $len + 2 > $n || substr($s, $start + $len, 2) !== '";') return null;
            $val = substr($s, $start, $len);
            $new = lwp_value_replace($val, $from, $to);
            $out .= 's:' . strlen($new) . ':"' . $new . '";';
            $i = $start + $len + 2;
        } elseif ($t === 'O' || $t === 'C' || $t === 'E') {
            // Class or enum name keeps its length; C's payload is opaque and copied as is.
            if (!preg_match('/\G[OCE]:(\d+):"/', $s, $m, 0, $i)) return null;
            $nameEnd = $i + strlen($m[0]) + (int) $m[1];
            if (substr($s, $nameEnd, 1) !== '"') return null;
            if ($t === 'E') {
                $out .= substr($s, $i, $nameEnd + 2 - $i);
                $i = $nameEnd + 2;
            } elseif ($t === 'C') {
                if (!preg_match('/\G":(\d+):\{/', $s, $c, 0, $nameEnd)) return null;
                $end = $nameEnd + strlen($c[0]) + (int) $c[1] + 1;
                $out .= substr($s, $i, $end - $i);
                $i = $end;
            } else {
                if (!preg_match('/\G":(\d+):\{/', $s, $c, 0, $nameEnd)) return null;
                $out .= substr($s, $i, $nameEnd + strlen($c[0]) - $i);
                $i = $nameEnd + strlen($c[0]);
            }
        } elseif ($t === 'a') {
            if (!preg_match('/\Ga:\d+:\{/', $s, $m, 0, $i)) return null;
            $out .= $m[0];
            $i += strlen($m[0]);
        } elseif ($t === '}') {
            $out .= '}';
            $i++;
        } elseif (strpos('Nbidr', $t) !== false || $t === 'R') {
            $semi = strpos($s, ';', $i);
            if ($semi === false) return null;
            $out .= substr($s, $i, $semi + 1 - $i);
            $i = $semi + 1;
        } else {
            return null;
        }
    }
    return $out;
}

function lwp_is_serialized($v)
{
    $v = trim($v);
    if ($v === 'N;') return true;
    if (strlen($v) < 4 || $v[1] !== ':') return false;
    if (strpos('aOsbidCE', $v[0]) === false) return false;
    $last = substr($v, -1);
    return $last === ';' || $last === '}';
}

function lwp_value_replace($v, $from, $to)
{
    $hit = false;
    foreach ($from as $f) {
        if ($f !== '' && strpos($v, $f) !== false) { $hit = true; break; }
    }
    if (!$hit) return $v;
    if (lwp_is_serialized($v)) {
        $r = lwp_serialized_replace($v, $from, $to);
        if ($r !== null) return $r;
    }
    return str_replace($from, $to, $v);
}

// One connection, reading each table in key order a page at a time with no
// filter in SQL; values are checked in PHP with a byte search. Asking MySQL for
// matching rows meant ~20 LIKE '%...%' per text column, each a case-insensitive
// Unicode comparison (utf8mb4_unicode_ci), which was far slower than strpos().
$c = lwp_connect($port, $db);
// A fresh copy needs no binary log, and a commit per chunk instead of per row
// saves a disk flush for every changed row.
$c->query('SET SESSION sql_log_bin = 0');
$c->autocommit(false);
ini_set('memory_limit', '-1');
$chunk = 1000;
$textTypes = array('char', 'varchar', 'tinytext', 'text', 'mediumtext', 'longtext', 'json');
$tables = 0;
$rows = 0;
$skipped = array();
$qt = function ($x) { return '`' . str_replace('`', '``', $x) . '`'; };

$res = $c->query("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE'");
$names = array();
while ($r = $res->fetch_row()) $names[] = $r[0];
$res->free();

// Writes the changed columns of one row; returns true when something changed.
$update = function ($table, $pk, $cols, $row) use ($c, $qt, $from, $to) {
    $set = array();
    $vals = array();
    foreach ($cols as $col) {
        if ($row[$col] === null) continue;
        $new = lwp_value_replace($row[$col], $from, $to);
        if ($new !== $row[$col]) { $set[] = $qt($col) . ' = ?'; $vals[] = $new; }
    }
    if (!$set) return false;
    $where = array();
    foreach ($pk as $p) { $where[] = $qt($p) . ' = ?'; $vals[] = $row[$p]; }
    $u = $c->prepare('UPDATE ' . $qt($table) . ' SET ' . implode(', ', $set) . ' WHERE ' . implode(' AND ', $where));
    $u->bind_param(str_repeat('s', count($vals)), ...$vals);
    $u->execute();
    $u->close();
    return true;
};

foreach ($names as $i => $table) {
    // Progress for the dashboard: "progress <done> <of> <table>" on stderr.
    fwrite(STDERR, 'progress ' . $i . ' ' . count($names) . ' ' . $table . "\n");
    $cols = array();
    $pk = array();
    $q = $c->prepare('SELECT COLUMN_NAME, DATA_TYPE, COLUMN_KEY FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION');
    $q->bind_param('s', $table);
    $q->execute();
    $cr = $q->get_result();
    while ($col = $cr->fetch_assoc()) {
        if ($col['COLUMN_KEY'] === 'PRI') $pk[] = $col['COLUMN_NAME'];
        if (in_array(strtolower($col['DATA_TYPE']), $textTypes, true)) $cols[] = $col['COLUMN_NAME'];
    }
    $q->close();
    if (!$cols) continue;
    if (!$pk) { $skipped[] = $table; continue; }
    $tables++;

    $select = 'SELECT ' . implode(',', array_map($qt, array_merge($pk, $cols))) . ' FROM ' . $qt($table);

    if (count($pk) === 1) {
        // Key order, $chunk rows at a time: one pass over the table in all.
        $key = $pk[0];
        $after = null;
        do {
            $sql = $select . ($after === null ? '' : ' WHERE ' . $qt($key) . ' > ?') . ' ORDER BY ' . $qt($key) . ' LIMIT ' . $chunk;
            $st = $c->prepare($sql);
            if ($after !== null) $st->bind_param('s', $after);
            $st->execute();
            $batch = $st->get_result()->fetch_all(MYSQLI_ASSOC);
            $st->close();
            foreach ($batch as $row) {
                if ($update($table, $pk, $cols, $row)) $rows++;
                $after = $row[$key];
            }
            $c->commit();
        } while (count($batch) === $chunk);
    } else {
        // Composite keys (rare in WordPress, and such tables are small): all rows at once.
        $batch = $c->query($select)->fetch_all(MYSQLI_ASSOC);
        foreach ($batch as $row) if ($update($table, $pk, $cols, $row)) $rows++;
        $c->commit();
    }
}

echo json_encode(array('tables' => $tables, 'rows' => $rows, 'skipped' => $skipped)), "\n";
