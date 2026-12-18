<?php
// Smallest useful MaxMind DB reader: the country of one IP address.
// The server has GeoIP2-Country.mmdb but no maxminddb extension, so this reads
// the file directly (format: https://maxmind.github.io/MaxMind-DB/).
// It reads only the bytes it needs; a lookup touches a few hundred bytes.

final class MieruMmdb {
    private $f;
    private int $nodes = 0;
    private int $recordSize = 0;
    private int $nodeBytes = 0;
    private int $ipVersion = 0;
    private int $dataStart = 0;
    private int $base = 0;

    public function __construct(string $path) {
        $f = @fopen($path, 'rb');
        if (!$f) throw new RuntimeException('cannot open');
        $this->f = $f;
        $size = fstat($f)['size'];
        $tail = min($size, 131072);
        $buf = $this->read($size - $tail, $tail);
        $at = strrpos($buf, "\xAB\xCD\xEFMaxMind.com");
        if ($at === false) throw new RuntimeException('no metadata');
        $metaStart = $size - $tail + $at + 14;
        $this->base = $metaStart;
        [$meta] = $this->decode($metaStart);
        $this->nodes = (int)$meta['node_count'];
        $this->recordSize = (int)$meta['record_size'];
        $this->ipVersion = (int)$meta['ip_version'];
        $this->nodeBytes = intdiv($this->recordSize * 2, 8);
        $this->dataStart = $this->nodes * $this->nodeBytes + 16;
    }

    public function __destruct() { if ($this->f) fclose($this->f); }

    /** ISO 3166 code such as "ID", or null when unknown. */
    public function country(string $ip): ?string {
        $packed = @inet_pton($ip);
        if ($packed === false) return null;
        $node = 0;
        if ($this->ipVersion === 6 && strlen($packed) === 4) {
            // IPv4 lives under ::/96 in an IPv6 tree.
            for ($i = 0; $i < 96 && $node < $this->nodes; $i++) $node = $this->child($node, 0);
        }
        $bits = strlen($packed) * 8;
        for ($i = 0; $i < $bits && $node < $this->nodes; $i++) {
            $bit = (ord($packed[$i >> 3]) >> (7 - ($i & 7))) & 1;
            $node = $this->child($node, $bit);
        }
        if ($node <= $this->nodes) return null;              // == nodes: not in the database
        $this->base = $this->dataStart;
        [$rec] = $this->decode($this->dataStart + $node - $this->nodes - 16);
        $code = $rec['country']['iso_code'] ?? $rec['registered_country']['iso_code'] ?? null;
        return is_string($code) ? strtoupper($code) : null;
    }

    private function child(int $node, int $bit): int {
        $b = $this->read($node * $this->nodeBytes, $this->nodeBytes);
        switch ($this->recordSize) {
            case 24: return $this->int(substr($b, $bit ? 3 : 0, 3));
            case 28:
                $mid = ord($b[3]);
                return $bit ? ((($mid & 0x0F) << 24) | $this->int(substr($b, 4, 3)))
                            : ((($mid & 0xF0) << 20) | $this->int(substr($b, 0, 3)));
            case 32: return $this->int(substr($b, $bit ? 4 : 0, 4));
        }
        throw new RuntimeException('record size');
    }

    private function read(int $off, int $n): string {
        fseek($this->f, $off);
        $s = fread($this->f, $n);
        if ($s === false || strlen($s) !== $n) throw new RuntimeException('short read');
        return $s;
    }

    private function int(string $s): int {
        $v = 0;
        for ($i = 0, $l = strlen($s); $i < $l; $i++) $v = ($v << 8) | ord($s[$i]);
        return $v;
    }

    /** @return array{0: mixed, 1: int} the value and the offset after it */
    private function decode(int $off): array {
        $ctrl = ord($this->read($off++, 1));
        $type = $ctrl >> 5;
        if ($type === 1) {                                   // pointer
            $ss = ($ctrl >> 3) & 3; $v = $ctrl & 7;
            $b = $this->read($off, $ss + 1); $off += $ss + 1;
            $p = match ($ss) {
                0 => ($v << 8) | $this->int($b),
                1 => (($v << 16) | $this->int($b)) + 2048,
                2 => (($v << 24) | $this->int($b)) + 526336,
                3 => $this->int($b),
            };
            [$val] = $this->decode($this->base + $p);
            return [$val, $off];
        }
        if ($type === 0) $type = 7 + ord($this->read($off++, 1));
        $size = $ctrl & 0x1F;
        if ($size >= 29) {
            $n = $size - 28;
            $extra = $this->int($this->read($off, $n)); $off += $n;
            $size = [29 => 29 + $extra, 30 => 285 + $extra, 31 => 65821 + $extra][$size];
        }
        switch ($type) {
            case 2: return [$size ? $this->read($off, $size) : '', $off + $size];        // utf8
            case 4: return [$size ? $this->read($off, $size) : '', $off + $size];        // bytes
            case 3: return [unpack('E', $this->read($off, 8))[1], $off + 8];             // double
            case 15: return [unpack('G', $this->read($off, 4))[1], $off + 4];            // float
            case 5: case 6: case 8: case 9: case 10:                                     // integers
                return [$size ? $this->int($this->read($off, $size)) : 0, $off + $size];
            case 14: return [$size !== 0, $off];                                         // boolean
            case 7:                                                                      // map
                $map = [];
                for ($i = 0; $i < $size; $i++) {
                    [$k, $off] = $this->decode($off);
                    [$v, $off] = $this->decode($off);
                    $map[$k] = $v;
                }
                return [$map, $off];
            case 11:                                                                     // array
                $arr = [];
                for ($i = 0; $i < $size; $i++) { [$v, $off] = $this->decode($off); $arr[] = $v; }
                return [$arr, $off];
        }
        throw new RuntimeException('type ' . $type);
    }
}

/** Country of the visitor, or null. Never throws. */
function mieru_visitor_country(): ?string {
    $ip = $_SERVER['HTTP_X_REAL_IP'] ?? $_SERVER['REMOTE_ADDR'] ?? '';
    foreach (['/usr/share/GeoIP/GeoIP2-Country.mmdb', '/usr/share/GeoIP/GeoIP2-City.mmdb'] as $db) {
        if (!is_readable($db)) continue;
        try { return (new MieruMmdb($db))->country(trim($ip)); } catch (Throwable $e) { continue; }
    }
    return null;
}
