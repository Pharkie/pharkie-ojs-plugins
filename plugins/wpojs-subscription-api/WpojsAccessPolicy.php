<?php

namespace APP\plugins\generic\wpojsSubscriptionApi;

/**
 * Pure access-policy helpers for the sync API: no OJS framework needed, so
 * they are unit-tested directly (tests/AccessPolicyTest.php).
 *
 * 1. Client address: work out who is really calling, behind a reverse proxy.
 * 2. Allowlist matching: exact addresses and CIDR ranges, IPv4 and IPv6.
 * 3. Protected accounts: roles whose accounts the sync may never change.
 */
class WpojsAccessPolicy
{
    /** Ranges the keyword "private" expands to in trusted_proxies. */
    private const PRIVATE_RANGES = [
        '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '127.0.0.0/8',
        '169.254.0.0/16', '::1/128', 'fc00::/7', 'fe80::/10',
    ];

    /**
     * Decide the address to judge.
     *
     * With no trusted_proxies configured, this is the TCP peer, exactly as
     * before. With it configured, a forwarding header is believed only when
     * the TCP peer is itself a trusted proxy, and then the client is the
     * LAST hop that is not a trusted proxy (read right to left). Entries a
     * client wrote itself sit to the left of that hop, so they are never
     * reached.
     *
     * @param string      $peer           REMOTE_ADDR
     * @param string|null $forwardedFor   X-Forwarded-For header value
     * @param string      $trustedProxies comma-separated IPs/CIDRs, or "private"; '' = off
     */
    public static function resolveClientIp(string $peer, ?string $forwardedFor, string $trustedProxies): string
    {
        $trusted = self::parseList($trustedProxies);
        if ($trusted === [] || !self::matchesList($peer, $trusted)) {
            return $peer;
        }
        if ($forwardedFor === null || trim($forwardedFor) === '') {
            return $peer;
        }

        $hops = array_map('trim', explode(',', $forwardedFor));
        for ($i = count($hops) - 1; $i >= 0; $i--) {
            $hop = $hops[$i];
            if (@inet_pton($hop) === false) {
                // Not an address: stop believing the header.
                return $peer;
            }
            if (!self::matchesList($hop, $trusted)) {
                return $hop;
            }
        }
        // Every hop is a trusted proxy: nothing outside, keep the peer.
        return $peer;
    }

    /** Whether $ip is in a comma-separated allowlist of IPs/CIDRs. */
    public static function ipAllowed(string $ip, string $allowedIps): bool
    {
        return self::matchesList($ip, self::parseList($allowedIps));
    }

    /** @return string[] */
    private static function parseList(string $list): array
    {
        $out = [];
        foreach (explode(',', $list) as $entry) {
            $entry = trim($entry);
            if ($entry === '') {
                continue;
            }
            if (strtolower($entry) === 'private') {
                array_push($out, ...self::PRIVATE_RANGES);
            } else {
                $out[] = $entry;
            }
        }
        return $out;
    }

    /** @param string[] $entries */
    private static function matchesList(string $ip, array $entries): bool
    {
        $ipBin = @inet_pton($ip);
        if ($ipBin === false) {
            return false;
        }
        foreach ($entries as $entry) {
            if (str_contains($entry, '/')) {
                [$subnet, $bits] = explode('/', $entry, 2);
                $subnetBin = @inet_pton($subnet);
                if ($subnetBin === false || !ctype_digit($bits) || strlen($subnetBin) !== strlen($ipBin)) {
                    continue; // invalid entry, or other address family
                }
                $bits = (int) $bits;
                if ($bits > strlen($ipBin) * 8) {
                    continue;
                }
                if (self::prefixEqual($ipBin, $subnetBin, $bits)) {
                    return true;
                }
            } else {
                $entryBin = @inet_pton($entry);
                if ($entryBin !== false && $entryBin === $ipBin) {
                    return true;
                }
            }
        }
        return false;
    }

    private static function prefixEqual(string $a, string $b, int $bits): bool
    {
        $bytes = intdiv($bits, 8);
        if ($bytes > 0 && substr($a, 0, $bytes) !== substr($b, 0, $bytes)) {
            return false;
        }
        $rem = $bits % 8;
        if ($rem === 0) {
            return true;
        }
        $mask = (0xFF << (8 - $rem)) & 0xFF;
        return (ord($a[$bytes]) & $mask) === (ord($b[$bytes]) & $mask);
    }

    /**
     * Role ids whose accounts the sync API may never change: site admin,
     * manager, sub-editor, assistant, and subscription manager (who can edit
     * every subscription). Readers, authors and reviewers are what the
     * WordPress sync creates and updates, so they stay allowed.
     *
     * @return int[]
     */
    public static function protectedRoleIds(): array
    {
        $role = '\\PKP\\security\\Role';
        // The four core staff roles must exist (a missing one is an error, so
        // the request fails closed). Subscription manager is added if this
        // OJS version defines it.
        $ids = [
            constant($role . '::ROLE_ID_SITE_ADMIN'),
            constant($role . '::ROLE_ID_MANAGER'),
            constant($role . '::ROLE_ID_SUB_EDITOR'),
            constant($role . '::ROLE_ID_ASSISTANT'),
        ];
        if (defined($role . '::ROLE_ID_SUBSCRIPTION_MANAGER')) {
            $ids[] = constant($role . '::ROLE_ID_SUBSCRIPTION_MANAGER');
        }
        return $ids;
    }

    /**
     * The refusal reason for a user holding these role ids (in any
     * context), or null when the account may be changed.
     *
     * @param int[] $roleIds
     */
    public static function protectedAccountReason(array $roleIds): ?string
    {
        if (array_intersect(array_map('intval', $roleIds), self::protectedRoleIds()) !== []) {
            return 'Refused: this account holds a staff or administrator role, and the sync API never changes those accounts';
        }
        return null;
    }
}
