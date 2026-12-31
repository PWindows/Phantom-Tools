<?php
declare(strict_types=1);

// The caller must independently verify the stock Paper YAML before invoking this helper.
if (PHP_SAPI !== 'cli' || !in_array($argc, [5, 6], true) || !in_array($argv[5] ?? '6144', ['2048', '6144'], true)) {
    fwrite(STDERR, "Usage: php allocations.php panelRoot nodeUuid guestIp verifiedEggFilePath [gameMiB]\n");
    exit(2);
}
[$script, $root, $uuid, $ip, $eggPath] = $argv;
$budget = (int) ($argv[5] ?? 6144);
$paperUuid = '5da37ef6-58da-4169-90a6-e683e1721247';
try {
    if (!preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iD', $uuid)
        || !filter_var($ip, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4)) {
        throw new RuntimeException('Invalid node UUID or guest IPv4 address.');
    }
    // Explicitly restrict provisioning to private RFC1918 guest addresses.
    if (!preg_match('/^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/', $ip)) {
        throw new RuntimeException('Guest address must be private RFC1918 IPv4.');
    }
    $root = realpath($root);
    if ($root === false || !is_file($root . '/vendor/autoload.php') || !is_file($root . '/bootstrap/app.php')) {
        throw new RuntimeException('Panel root is invalid.');
    }
    if (!is_file($eggPath) || filesize($eggPath) > 5 * 1024 * 1024) {
        throw new RuntimeException('Verified egg file is missing, unreadable, or too large.');
    }
    $content = file_get_contents($eggPath);
    if ($content === false) throw new RuntimeException('Cannot read verified egg file.');
    require $root . '/vendor/autoload.php';
    $app = require $root . '/bootstrap/app.php';
    $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
    $importer = $app->make(App\Services\Eggs\Sharing\EggImporterService::class);
    $parsed = $importer->parse($content, App\Enums\EggFormat::YAML);
    if (($parsed['uuid'] ?? null) !== $paperUuid) throw new RuntimeException('Paper egg UUID does not match.');
    $connection = $app->make(Illuminate\Database\ConnectionInterface::class);
    $connection->transaction(function () use ($app, $importer, $content, $uuid, $ip, $paperUuid, $budget) {
        $nodes = App\Models\Node::query()->where('uuid', $uuid)->get();
        if ($nodes->count() !== 1) throw new RuntimeException('Node UUID must identify exactly one node.');
        $node = $nodes->first();
        if ($node->public || $node->scheme !== 'http' || $node->daemon_connect !== 8080 || $node->daemon_listen !== 8080 || $node->daemon_sftp !== 2022 || $node->fqdn !== $ip) throw new RuntimeException('Node address does not match guest IP.');
        if ($node->memory !== $budget) {
            if ($node->memory !== 6144 || $budget !== 2048 || $node->memory_overallocate !== 0
                || $node->servers()->sum('memory') > $budget) {
                throw new RuntimeException('Incompatible Panel capacity or existing server requests.');
            }
            $node->memory = $budget;
            $node->saveOrFail();
        }
        $missing = [];
        foreach ([25565, 25566] as $port) {
            $matches = App\Models\Allocation::query()->where('ip', $ip)->where('port', $port)->get();
            if ($matches->count() > 1 || ($matches->count() === 1 && $matches->first()->node_id !== $node->id)) {
                throw new RuntimeException('Allocation conflicts with another node or duplicate.');
            }
            if ($matches->isEmpty()) $missing[] = (string) $port;
        }
        $eggs = App\Models\Egg::query()->where('uuid', $paperUuid)->get();
        if ($eggs->count() > 1) throw new RuntimeException('Duplicate Paper egg UUID.');
        if ($missing) $app->make(App\Services\Allocations\AssignmentService::class)->handle($node, ['allocation_ip' => $ip, 'allocation_ports' => $missing]);
        if ($eggs->isEmpty()) $importer->fromContent($content, App\Enums\EggFormat::YAML);
    });
    fwrite(STDOUT, "Allocation and Paper egg reconciliation completed.\n");
} catch (Throwable $e) {
    // Avoid printing framework exceptions, which can contain configuration or SQL values.
    fwrite(STDERR, "Provisioning failed; check inputs and Panel logs.\n");
    exit(1);
}
