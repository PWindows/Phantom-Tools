<?php
declare(strict_types=1);
if (PHP_SAPI !== 'cli' || $argc !== 2) exit(2);
try {
    require $argv[1] . '/vendor/autoload.php';
    $app = require $argv[1] . '/bootstrap/app.php';
    $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
    $queue = config('queue.connections.' . config('queue.default') . '.queue', 'default');
    $keys = ['Scheduler' => 'health:checks:schedule:latestHeartbeatAt',
             'Worker' => 'health:checks:queue:latestHeartbeatAt.' . $queue];
    $result = [];
    foreach ($keys as $name => $key) {
        $last = cache()->get($key);
        $result[$name] = is_numeric($last) ? (int) $last : null;
    }
    echo json_encode($result, JSON_THROW_ON_ERROR);
} catch (Throwable) { exit(1); }
