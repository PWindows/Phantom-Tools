<?php
declare(strict_types=1);
$dir = sys_get_temp_dir() . '/phantom-test-' . bin2hex(random_bytes(8));
mkdir($dir, 0700);
$src = "$dir/source.sqlite";
$dest = "$dir/copy.sqlite";
$run = static function () use ($src, $dest) {
    $cmd = [PHP_BINARY, __DIR__ . '/../provision/backup.php', $src, $dest];
    $proc = proc_open($cmd, [], $pipes);
    return proc_close($proc);
};
try {
    $db = new SQLite3($src);
    $db->exec('CREATE TABLE example (value INTEGER)');
    $db->exec('INSERT INTO example VALUES (42)');
    if ($run() !== 0) throw new RuntimeException('Backup failed.');
    $db->exec('UPDATE example SET value = 7');
    $db->close();
    if ($run() === 0) throw new RuntimeException('Existing backup was replaced.');
    $copy = new SQLite3($dest, SQLITE3_OPEN_READONLY);
    if ($copy->querySingle('SELECT value FROM example') !== 42) throw new RuntimeException('Incorrect restored value.');
    $copy->close();
    echo "Snapshot verified. Expected overwrite refusal confirmed.\n";
} finally {
    foreach ([$src, $dest] as $path) if (is_file($path)) unlink($path);
    rmdir($dir);
}
