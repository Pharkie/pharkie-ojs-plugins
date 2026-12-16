<?php

namespace PKP\security;

/**
 * Stand-in for OJS's PKP\security\Role so the access-policy tests run without
 * the OJS framework. The values are OJS's own role ids.
 */
class Role
{
    public const ROLE_ID_SITE_ADMIN = 0x00000001;
    public const ROLE_ID_MANAGER = 0x00000010;
    public const ROLE_ID_SUB_EDITOR = 0x00000011;
    public const ROLE_ID_ASSISTANT = 0x00001001;
    public const ROLE_ID_REVIEWER = 0x00001000;
    public const ROLE_ID_AUTHOR = 0x00010000;
    public const ROLE_ID_READER = 0x00100000;
    public const ROLE_ID_SUBSCRIPTION_MANAGER = 0x00200000;
}
