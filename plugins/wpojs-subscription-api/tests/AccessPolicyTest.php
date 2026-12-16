<?php

namespace APP\plugins\generic\wpojsSubscriptionApi\Tests;

use APP\plugins\generic\wpojsSubscriptionApi\WpojsAccessPolicy as Policy;
use PHPUnit\Framework\TestCase;
use PKP\security\Role;

/**
 * Tests for WpojsAccessPolicy: the real-client address behind a proxy, the
 * allowlist match, and the staff-account refusal.
 */
class AccessPolicyTest extends TestCase
{
    // ---------------------------------------------------------------
    // Client address
    // ---------------------------------------------------------------

    public function testNoTrustedProxiesKeepsTheTcpPeer(): void
    {
        // Old behaviour: the header is ignored when trusted_proxies is unset.
        $this->assertSame('172.18.0.2', Policy::resolveClientIp('172.18.0.2', '203.0.113.9', ''));
    }

    public function testTrustedPeerTakesTheForwardedClient(): void
    {
        $this->assertSame('203.0.113.9', Policy::resolveClientIp('172.18.0.2', '203.0.113.9', 'private'));
    }

    public function testSpoofedHeaderFromUntrustedPeerIsIgnored(): void
    {
        $this->assertSame(
            '198.51.100.7',
            Policy::resolveClientIp('198.51.100.7', '203.0.113.9', '172.18.0.0/16')
        );
        $this->assertSame(
            '198.51.100.7',
            Policy::resolveClientIp('198.51.100.7', '203.0.113.9', 'private')
        );
    }

    public function testLastUntrustedHopIsTakenNotTheFirst(): void
    {
        // The client wrote "203.0.113.9" itself; the proxy appended the real
        // address after it.
        $this->assertSame(
            '198.51.100.7',
            Policy::resolveClientIp('172.18.0.2', '203.0.113.9, 198.51.100.7', 'private')
        );
    }

    public function testChainOfTrustedProxiesIsSkipped(): void
    {
        $this->assertSame(
            '198.51.100.7',
            Policy::resolveClientIp('172.18.0.2', '198.51.100.7, 10.0.0.5, 172.18.0.3', 'private')
        );
    }

    public function testGarbageInTheHeaderFallsBackToThePeer(): void
    {
        $this->assertSame('172.18.0.2', Policy::resolveClientIp('172.18.0.2', 'not-an-ip', 'private'));
        $this->assertSame('172.18.0.2', Policy::resolveClientIp('172.18.0.2', '', 'private'));
        $this->assertSame('172.18.0.2', Policy::resolveClientIp('172.18.0.2', null, 'private'));
    }

    public function testAllTrustedChainKeepsThePeer(): void
    {
        $this->assertSame('172.18.0.2', Policy::resolveClientIp('172.18.0.2', '10.1.1.1', 'private'));
    }

    public function testTrustedProxiesAcceptsExactAndCidrEntries(): void
    {
        $this->assertSame('203.0.113.9', Policy::resolveClientIp('172.18.0.2', '203.0.113.9', '172.18.0.2'));
        $this->assertSame('203.0.113.9', Policy::resolveClientIp('172.18.0.2', '203.0.113.9', '172.18.0.0/16'));
        $this->assertSame('172.18.0.2', Policy::resolveClientIp('172.18.0.2', '203.0.113.9', '192.168.0.0/16'));
    }

    public function testExactAllowlistEntryAfterProxyResolution(): void
    {
        $client = Policy::resolveClientIp('172.18.0.2', '203.0.113.9', 'private');
        $this->assertTrue(Policy::ipAllowed($client, '203.0.113.9'));
        // The proxy's own address no longer passes an exact entry.
        $this->assertFalse(Policy::ipAllowed('172.18.0.2', '203.0.113.9'));
        // A spoofed address from an untrusted peer is judged as the peer.
        $spoof = Policy::resolveClientIp('198.51.100.7', '203.0.113.9', 'private');
        $this->assertFalse(Policy::ipAllowed($spoof, '203.0.113.9'));
    }

    // ---------------------------------------------------------------
    // Allowlist match (same cases as the previous algorithm, plus IPv6 CIDR)
    // ---------------------------------------------------------------

    public function testAllowlistMatching(): void
    {
        $this->assertTrue(Policy::ipAllowed('192.168.1.1', '192.168.1.1'));
        $this->assertFalse(Policy::ipAllowed('192.168.1.1', '192.168.1.2'));
        $this->assertTrue(Policy::ipAllowed('192.168.1.100', '192.168.1.0/24'));
        $this->assertFalse(Policy::ipAllowed('192.168.2.1', '192.168.1.0/24'));
        $this->assertTrue(Policy::ipAllowed('172.18.5.3', '172.0.0.0/8'));
        $this->assertTrue(Policy::ipAllowed('10.0.0.1', '10.0.0.1/32'));
        $this->assertTrue(Policy::ipAllowed('10.0.0.5', '192.168.1.0/24, 10.0.0.0/8, 172.16.0.1'));
        $this->assertFalse(Policy::ipAllowed('8.8.8.8', '192.168.1.0/24, 10.0.0.0/8, 172.16.0.1'));
        $this->assertTrue(Policy::ipAllowed('::1', '::1'));
        $this->assertFalse(Policy::ipAllowed('::1', '::2'));
        $this->assertTrue(Policy::ipAllowed('2001:db8::5', '2001:db8::/32'));
        $this->assertFalse(Policy::ipAllowed('2001:dc8::5', '2001:db8::/32'));
    }

    public function testEmptyAndInvalidEntriesDenyAll(): void
    {
        $this->assertFalse(Policy::ipAllowed('192.168.1.1', ''));
        $this->assertFalse(Policy::ipAllowed('192.168.1.1', '192.168.1.0/33'));
        $this->assertFalse(Policy::ipAllowed('192.168.1.1', '192.168.1.0/-1'));
        $this->assertFalse(Policy::ipAllowed('192.168.1.1', 'garbage'));
        $this->assertFalse(Policy::ipAllowed('garbage', '192.168.1.1'));
    }

    // ---------------------------------------------------------------
    // Staff accounts
    // ---------------------------------------------------------------

    /**
     * Mirrors the controller's order: look the account up, refuse a staff
     * account before touching it, else store the new hash.
     *
     * @param array<int,array{roles:int[],hash:string}> $users
     * @return array{0:int,1:string} status, and the stored hash afterwards
     */
    private function putPassword(array &$users, int $id, string $newHash): array
    {
        if (!isset($users[$id])) {
            return [404, ''];
        }
        if (Policy::protectedAccountReason($users[$id]['roles']) !== null) {
            return [403, $users[$id]['hash']];
        }
        $users[$id]['hash'] = $newHash;
        return [200, $users[$id]['hash']];
    }

    public function testStaffPasswordPutIs403AndHashUnchanged(): void
    {
        $users = [
            2 => ['roles' => [Role::ROLE_ID_SITE_ADMIN], 'hash' => 'old-admin'],
            3 => ['roles' => [Role::ROLE_ID_MANAGER], 'hash' => 'old-mgr'],
            4 => ['roles' => [Role::ROLE_ID_READER, Role::ROLE_ID_SUB_EDITOR], 'hash' => 'old-ed'],
            5 => ['roles' => [Role::ROLE_ID_ASSISTANT], 'hash' => 'old-asst'],
            6 => ['roles' => [Role::ROLE_ID_READER, 0x00ABCDEF], 'hash' => 'old-unknown'], // unknown role fails closed
        ];
        foreach ([2, 3, 4, 5, 6] as $id) {
            $before = $users[$id]['hash'];
            [$status, $hash] = $this->putPassword($users, $id, 'attacker-hash');
            $this->assertSame(403, $status, "user $id");
            $this->assertSame($before, $hash, "user $id hash");
        }
    }

    public function testReaderAuthorReviewerPasswordPutStillWorks(): void
    {
        foreach ([[Role::ROLE_ID_READER], [Role::ROLE_ID_AUTHOR], [Role::ROLE_ID_REVIEWER], []] as $roles) {
            $users = [9 => ['roles' => $roles, 'hash' => 'old']];
            [$status, $hash] = $this->putPassword($users, 9, 'new-hash');
            $this->assertSame(200, $status);
            $this->assertSame('new-hash', $hash);
        }
    }

    public function testRefusalNamesTheReason(): void
    {
        $this->assertStringContainsString(
            'other than reader',
            (string) Policy::protectedAccountReason([Role::ROLE_ID_MANAGER])
        );
    }

    public function testRoleIdsAreStringsFromTheDatabaseToo(): void
    {
        $this->assertNotNull(Policy::protectedAccountReason(['16']));
        $this->assertNotNull(Policy::protectedAccountReason(['1048576', '16']));
        $this->assertNull(Policy::protectedAccountReason(['1048576']));
    }
}
