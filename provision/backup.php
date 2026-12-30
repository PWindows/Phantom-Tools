<?php
declare(strict_types=1);

if (PHP_SAPI !== 'cli' || $argc !== 3) {
    fwrite(STDERR, "Usage: php backup.php databasePath destinationPath\n");
    exit(2);
}
[$script, $sourcePath, $destinationPath] = $argv;
$created = false;
$restorePath = null;
$source = $backup = $restore = null;
try {
    if (!class_exists('SQLite3')) throw new RuntimeException('SQLite3 extension unavailable.');
    $sourcePath = realpath($sourcePath);
    if ($sourcePath === false || !is_file($sourcePath)) throw new RuntimeException('Source unavailable.');
    $parent = realpath(dirname($destinationPath));
    $name = basename($destinationPath);
    if ($parent === false || $name === '' || $name === '.' || $name === '..') throw new RuntimeException('Invalid destination.');
    $destinationPath = $parent . DIRECTORY_SEPARATOR . $name;
    // Exclusive creation prevents overwriting an existing database or following its symlink.
    $handle = @fopen($destinationPath, 'x+b');
    if ($handle === false) throw new RuntimeException('Destination already exists or cannot be created.');
    $created = true;
    fclose($handle);
    @chmod($destinationPath, 0600);
    $source = new SQLite3($sourcePath, SQLITE3_OPEN_READONLY);
    $source->enableExceptions(true);
    $source->busyTimeout(10000);
    $backup = new SQLite3($destinationPath, SQLITE3_OPEN_READWRITE);
    $backup->enableExceptions(true);
    if (!$source->backup($backup)) throw new RuntimeException('Backup failed.');
    if ($backup->querySingle('PRAGMA integrity_check') !== 'ok') throw new RuntimeException('Backup integrity check failed.');
    // Restore into a separate disposable database, and validate the restored copy.
    $restorePath = tempnam($parent, '.phantom-restore-');
    if ($restorePath === false) throw new RuntimeException('Cannot create restore validation file.');
    @chmod($restorePath, 0600);
    $restore = new SQLite3($restorePath, SQLITE3_OPEN_READWRITE);
    $restore->enableExceptions(true);
    if (!$backup->backup($restore) || $restore->querySingle('PRAGMA integrity_check') !== 'ok') throw new RuntimeException('Restore validation failed.');
    $restore->close(); $restore = null;
    if (!unlink($restorePath)) throw new RuntimeException('Cannot remove restore validation file.');
    $restorePath = null;
    $backup->close(); $backup = null;
    $source->close(); $source = null;
    fwrite(STDOUT, "SQLite backup and restore validation succeeded.\n");
} catch (Throwable $e) {
    if ($restore instanceof SQLite3) $restore->close();
    if ($backup instanceof SQLite3) $backup->close();
    if ($source instanceof SQLite3) $source->close();
    if ($restorePath !== null && is_file($restorePath)) @unlink($restorePath);
    if ($created && is_file($destinationPath)) @unlink($destinationPath);
    fwrite(STDERR, "SQLite backup or restore validation failed; check paths, permissions and database integrity.\n");
    exit(1);
}
